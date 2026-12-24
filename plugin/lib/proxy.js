/**
 * The plugin's own listener: authenticated reverse proxy in front of the DSH
 * this plugin runs inside.
 *
 * Every non-`/ios/*` request needs `Authorization: Bearer <sessionToken>` and a
 * matching `X-Device-Id`. Those two headers are removed before forwarding; the
 * plugin's own owner Cookie is injected instead, so the app never holds DSH
 * credentials. Only `/api/remote.mux` may be upgraded, and its WebSocket frames
 * are relayed as raw bytes: no decode, no re-encode.
 */

import { createServer as createHttpServer } from 'node:http'
import { createServer as createHttpsServer } from 'node:https'
import { readFileSync } from 'node:fs'

import { MANAGEMENT_PREFIX, handleClientRoute } from './routes.js'
import { DeviceStore } from './devices.js'
import { AccessError, bearerToken, sendError } from './util.js'

/** The one upgrade path a paired app may open. */
export const UPGRADE_PATH = '/api/remote.mux'

/**
 * Where a listener keeps the raw sockets it accepted.
 *
 * `server.close()` waits for connections that never finished a TLS handshake, and
 * `closeAllConnections()` only reaches sockets Node already handed to an HTTP
 * parser — so a client that opened TCP and stopped froze `network/select` forever.
 * The rebinding code needs the raw set to destroy them.
 */
export const RAW_SOCKETS = Symbol('dsh-ios-access.rawSockets')

/** Connection-scoped headers never forwarded in either direction. */
const HOP_BY_HOP = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding', 'upgrade',
])

/** Request headers the proxy owns: never copied from the app to DSH. */
const OWNED_REQUEST_HEADERS = new Set(['authorization', 'x-device-id', 'cookie', 'host'])

/** Largest request body buffered so the one authorised retry can replay it. */
const REPLAY_BODY_MAX = 16 * 1024 * 1024


/**
 * Whether an upgrade request targets the single allowed path.
 * @param {string} pathname - request pathname.
 * @returns {boolean} true for `/api/remote.mux` only.
 */
export function isAllowedUpgrade(pathname) {
  return pathname === UPGRADE_PATH
}

/**
 * Build the upstream request headers for one proxied HTTP call.
 * @param {import('node:http').IncomingHttpHeaders} headers - app request headers.
 * @param {string} cookie - the plugin's owner Cookie header value.
 * @returns {Record<string, string|string[]>} end-to-end headers with app credentials removed.
 */
export function filterRequestHeaders(headers, cookie) {
  /** @type {Record<string, string|string[]>} */
  const result = {}
  for (const [name, value] of Object.entries(headers)) {
    if (value === undefined) continue
    const lower = name.toLowerCase()
    if (HOP_BY_HOP.has(lower) || OWNED_REQUEST_HEADERS.has(lower)) continue
    result[name] = value
  }
  result.cookie = cookie
  return result
}

/**
 * Build the response headers forwarded back to the app.
 * @param {import('node:http').IncomingHttpHeaders} headers - upstream response headers.
 * @returns {Record<string, string|string[]>} end-to-end headers.
 */
export function filterResponseHeaders(headers) {
  /** @type {Record<string, string|string[]>} */
  const result = {}
  for (const [name, value] of Object.entries(headers)) {
    if (value === undefined) continue
    if (HOP_BY_HOP.has(name.toLowerCase())) continue
    result[name] = value
  }
  return result
}

/**
 * Resolve the session and device behind one request.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingHttpHeaders} headers - request headers.
 * @returns {{deviceId: string, record: Record<string, any>, sessionToken: string}} the authenticated caller.
 * @throws {AccessError} `401 UNAUTHENTICATED` for a missing, unknown, revoked or expired credential.
 */
export function authenticate(app, headers) {
  const sessionToken = bearerToken(headers)
  const claimed = headers['x-device-id']
  const deviceId = typeof claimed === 'string' ? claimed : undefined
  if (sessionToken === undefined || deviceId === undefined) {
    throw new AccessError(401, 'UNAUTHENTICATED', 'a Bearer session token and X-Device-Id are required')
  }
  const session = app.sessions.get(sessionToken)
  if (session === undefined || session.deviceId !== deviceId) {
    throw new AccessError(401, 'UNAUTHENTICATED', 'the session token is unknown or belongs to another device')
  }
  const record = app.store.get(deviceId)
  if (record === undefined || !DeviceStore.usable(record)) {
    throw new AccessError(401, 'UNAUTHENTICATED', 'the device is revoked or expired')
  }
  return { deviceId, record, sessionToken }
}

/**
 * Answer one HTTP request received on the plugin's listener.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingMessage} req - request.
 * @param {import('node:http').ServerResponse} res - response.
 * @param {URL} url - parsed request target.
 */
async function dispatch(app, req, res, url) {
  if (url.pathname === '/ios' || url.pathname.startsWith('/ios/')) {
    await handleClientRoute(app, req, res, url)
    return
  }
  // The management API never belongs on this listener. Forwarding it put the
  // plugin's own owner Cookie on the request, so the Host's loopback+owner gate
  // answered it: a paired phone could open a pairing token, list or revoke every
  // device, or rebind the listener to an origin it controls. Answering 404 keeps
  // the surface where it belongs — the Host webserver, for a loopback owner.
  if (url.pathname === MANAGEMENT_PREFIX || url.pathname.startsWith(`${MANAGEMENT_PREFIX}/`)) {
    app.logger.warn(`ios-access: refused ${req.method ?? 'GET'} ${url.pathname} from a paired device`)
    sendError(res, 404, 'NOT_FOUND', 'unknown route')
    return
  }
  const caller = authenticate(app, req.headers)
  void app.store.touch(caller.deviceId, req.socket.remoteAddress).catch((error) => {
    app.logger.warn('ios-access: cannot refresh device lastSeenAt', error)
  })
  await proxyHttp(app, req, res, url)
}

/**
 * Forward one HTTP request to the upstream and stream the answer back.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingMessage} req - request.
 * @param {import('node:http').ServerResponse} res - response.
 * @param {URL} url - parsed request target.
 */
async function proxyHttp(app, req, res, url) {
  const path = `${url.pathname}${url.search}`
  const hasBody = req.headers['content-length'] !== undefined || req.headers['transfer-encoding'] !== undefined
  // A body small enough to hold in memory is buffered so the single authorised
  // retry below can replay it: another client's `/connect` exchange can revoke
  // this plugin's owner Cookie at any moment, and the next request then meets a
  // 401 that must be retried rather than surfaced to the app.
  const replayable = hasBody && Number(req.headers['content-length'] ?? 0) <= REPLAY_BODY_MAX
  let body
  if (replayable) {
    try {
      body = await readBoundedBody(req, app.config.maxBodyBytes)
    } catch (error) {
      respondFailure(app, res, error)
      return
    }
  }
  let cookie = await app.upstream.ensureCookie()
  let headers = filterRequestHeaders(req.headers, cookie)
  if (body !== undefined) headers['content-length'] = String(body.length)
  let retried = false
  let settled = false
  /** The upstream request currently in flight, so the deadline can cancel it. */
  let inFlight
  const finish = () => {
    settled = true
    clearTimeout(timer)
  }
  const timer = setTimeout(() => {
    if (settled) return
    settled = true
    // Answer first, destroy second. `req.destroy()` alone left the response
    // unwritable, so the app saw a connection reset instead of the 504 the contract
    // documents — and the upstream request was never cancelled at all.
    sendError(res, 504, 'UPSTREAM_TIMEOUT', `the upstream did not answer within ${String(app.config.requestTimeoutMs)} ms`)
    inFlight?.destroy()
    req.destroy()
  }, app.config.requestTimeoutMs)
  timer.unref?.()

  const attempt = () => {
    const upstream = app.upstream.createRequest({ method: req.method ?? 'GET', path, headers })
    inFlight = upstream
    let received = 0
    upstream.once('response', (response) => {
      if (settled) {
        response.resume()
        return
      }
      const rejected = response.statusCode === 401 || response.statusCode === 403
      // Retry at most once, and only when the request can be replayed exactly:
      // a buffered body, or no body at all. A request already streaming a large
      // body is answered as-is so the app can retry with the renewed Cookie.
      if (rejected && !retried && (body !== undefined || !hasBody)) {
        retried = true
        app.upstream.invalidate()
        response.resume()
        void app.upstream.ensureCookie()
          .then((fresh) => {
            cookie = fresh
            headers = { ...headers, cookie: fresh }
            if (settled) return
            attempt()
          })
          .catch((error) => {
            finish()
            respondFailure(app, res, error)
          })
        return
      }
      finish()
      if (rejected) app.upstream.invalidate()
      res.writeHead(response.statusCode ?? 502, filterResponseHeaders(response.headers))
      response.pipe(res)
      response.once('error', () => { res.destroy() })
    })
    upstream.once('error', (error) => {
      if (settled) return
      finish()
      respondFailure(app, res, error)
    })
    res.once('close', () => {
      if (!settled) {
        finish()
        upstream.destroy()
      }
    })
    if (body !== undefined) {
      upstream.end(body)
      return
    }
    if (!hasBody) {
      upstream.end()
      return
    }
    req.on('data', (chunk) => {
      received += chunk.length
      if (received > app.config.maxBodyBytes) {
        finish()
        upstream.destroy()
        req.destroy()
        sendError(res, 413, 'BODY_TOO_LARGE', `request body exceeds ${String(app.config.maxBodyBytes)} bytes`)
        return
      }
      if (!upstream.write(chunk)) req.pause()
    })
    upstream.on('drain', () => { req.resume() })
    req.on('end', () => { upstream.end() })
    req.on('error', () => { upstream.destroy() })
  }
  attempt()
}

/**
 * Read a request body into one buffer, refusing more than `limit` bytes.
 * @param {import('node:http').IncomingMessage} req - request to drain.
 * @param {number} limit - maximum accepted size.
 * @returns {Promise<Buffer>} the complete body.
 */
async function readBoundedBody(req, limit) {
  const chunks = []
  let total = 0
  for await (const chunk of req) {
    total += chunk.length
    if (total > limit) throw new AccessError(413, 'BODY_TOO_LARGE', `request body exceeds ${String(limit)} bytes`)
    chunks.push(chunk)
  }
  return Buffer.concat(chunks)
}

/**
 * Answer a failed upstream exchange.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').ServerResponse} res - response to own.
 * @param {unknown} error - the failure.
 */
function respondFailure(app, res, error) {
  if (res.headersSent) {
    res.destroy()
    return
  }
  if (error instanceof AccessError) {
    sendError(res, error.status, error.code, error.message)
    return
  }
  app.logger.warn('ios-access: upstream request failed', error)
  sendError(res, 502, 'UPSTREAM_UNAVAILABLE', 'the DSH upstream did not answer')
}

/**
 * Relay one WebSocket upgrade to the upstream `/api/remote.mux`, byte for byte.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingMessage} req - upgrade request.
 * @param {import('node:stream').Duplex} socket - app-side transport.
 * @param {Buffer} head - bytes already read from the app.
 */
async function dispatchUpgrade(app, req, socket, head) {
  const url = new URL(req.url ?? '/', 'http://ios.invalid')
  // Attach the error handler before anything can `await`: an app that resets the
  // connection while the upstream cookie is being fetched used to emit on a socket
  // with no 'error' listener, and Node turns that into an uncaught exception — the
  // Host's boot layer treats an uncaught exception as fatal and exits the whole
  // process (a phone losing Wi-Fi killed DSH).
  socket.on('error', () => { socket.destroy() })
  if (!isAllowedUpgrade(url.pathname)) {
    // A reason in the body: the client cannot see why an upgrade was refused
    // otherwise, and "UPGRADE_NOT_ALLOWED" is the one refusal a retry cannot fix.
    const body = 'UPGRADE_NOT_ALLOWED'
    socket.end(`HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: ${String(Buffer.byteLength(body))}\r\n\r\n${body}`)
    return
  }
  let caller
  try {
    caller = authenticate(app, req.headers)
  } catch (error) {
    const status = error instanceof AccessError ? error.status : 401
    const body = error instanceof AccessError ? error.code : 'UNAUTHENTICATED'
    socket.end(`HTTP/1.1 ${String(status)} Unauthorized\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: ${String(Buffer.byteLength(body))}\r\n\r\n${body}`)
    return
  }
  if (app.connections.size >= app.config.maxConnections) {
    socket.end('HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
    return
  }
  void app.store.touch(caller.deviceId, req.socket?.remoteAddress).catch((error) => {
    app.logger.warn('ios-access: cannot refresh device lastSeenAt', error)
  })

  let cookie
  try {
    cookie = await app.upstream.ensureCookie()
  } catch (error) {
    // Without a cookie the relay would fail inside the upgrade path, where an
    // exception becomes a bare socket destroy: the client then sees only a reset.
    app.logger.warn('ios-access: cannot establish the upstream cookie for an upgrade', error)
    const body = 'UPSTREAM_UNAVAILABLE'
    socket.end(`HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: ${String(Buffer.byteLength(body))}\r\n\r\n${body}`)
    return
  }
  // Tracked from here, not after the upstream request: a socket that closed during
  // `ensureCookie()` missed its own 'close' event and stayed in the set forever,
  // and once enough of them piled up the size check above answered 503 to every
  // real upgrade.
  if (socket.destroyed) return
  app.connections.add(socket)
  socket.once('close', () => { app.connections.delete(socket) })
  const headers = filterRequestHeaders(req.headers, cookie)
  // Forward the app's own key so the upstream's `Sec-WebSocket-Accept` matches
  // what the app expects; the 101 headers are then relayed verbatim.
  headers.connection = 'Upgrade'
  headers.upgrade = 'websocket'
  const upstream = app.upstream.createRequest({ method: 'GET', path: `${url.pathname}${url.search}`, headers })
  // Whether the 101 already went out: once it has, the socket is a byte relay and
  // only a destroy is possible; before it, the app can still be told *why*.
  const relay = { upgraded: false }
  upstream.once('upgrade', (response, upstreamSocket, upstreamHead) => {
    relay.upgraded = true
    const lines = [`HTTP/1.1 ${String(response.statusCode)} ${response.statusMessage ?? 'Switching Protocols'}`]
    for (let i = 0; i < response.rawHeaders.length; i += 2) {
      lines.push(`${response.rawHeaders[i]}: ${response.rawHeaders[i + 1]}`)
    }
    socket.write(`${lines.join('\r\n')}\r\n\r\n`)
    if (head.length > 0) upstreamSocket.write(head)
    if (upstreamHead.length > 0) socket.write(upstreamHead)
    upstreamSocket.pipe(socket)
    socket.pipe(upstreamSocket)
    const destroy = () => {
      upstreamSocket.destroy()
      socket.destroy()
    }
    upstreamSocket.once('error', destroy)
    socket.once('error', destroy)
    upstreamSocket.once('close', () => {
      // Worth a line of its own: this is the mux dying under a live app, and the
      // only place it is visible is the Host's own log.
      app.logger.warn(`ios-access: upstream mux closed (${url.pathname})`)
      socket.destroy()
    })
    socket.once('close', () => { upstreamSocket.destroy() })
  })
  upstream.once('response', (response) => {
    // The upstream refused the upgrade; relay its status so the app can react.
    if (response.statusCode === 401 || response.statusCode === 403) app.upstream.invalidate()
    socket.end([
      `HTTP/1.1 ${String(response.statusCode)} ${response.statusMessage ?? ''}`,
      `Content-Type: ${String(response.headers['content-type'] ?? 'application/json')}`,
      'Connection: close',
      '',
      '',
    ].join('\r\n'))
    response.resume()
    app.connections.delete(socket)
  })
  upstream.once('error', (error) => {
    app.logger.warn('ios-access: upstream upgrade failed', error)
    app.connections.delete(socket)
    if (!relay.upgraded && !socket.destroyed) {
      // A bare destroy left the app with a reset and nothing to report: it retried
      // blind, once every second and a half, for as long as the failure lasted.
      const body = 'UPSTREAM_UNAVAILABLE'
      socket.end(`HTTP/1.1 502 Bad Gateway\r\nConnection: close\r\nContent-Type: text/plain\r\nContent-Length: ${String(Buffer.byteLength(body))}\r\n\r\n${body}`)
      return
    }
    socket.destroy()
  })
  upstream.end()
}

/**
 * Create the plugin's own listener.
 * @param {object} app - plugin runtime state.
 * @returns {import('node:http').Server} an unlistened server.
 */
export function createListener(app) {
  const handler = (req, res) => {
    let url
    try {
      url = new URL(req.url ?? '/', 'http://ios.invalid')
    } catch {
      sendError(res, 400, 'BAD_REQUEST', 'malformed request target')
      return
    }
    void dispatch(app, req, res, url).catch((error) => {
      if (res.headersSent) {
        res.destroy()
        return
      }
      respondFailure(app, res, error)
    })
  }
  const tls = app.config.tls
  const server = tls.mode === 'provided'
    ? createHttpsServer({ cert: readFileSync(tls.certFile), key: readFileSync(tls.keyFile) }, handler)
    : createHttpServer(handler)
  server.on('upgrade', (req, socket, head) => {
    void dispatchUpgrade(app, req, socket, head).catch((error) => {
      app.logger.warn('ios-access: upgrade dispatch failed', error)
      socket.destroy()
    })
  })
  server.on('clientError', (_error, socket) => { socket.destroy() })
  const rawSockets = new Set()
  server[RAW_SOCKETS] = rawSockets
  server.on('connection', (socket) => {
    rawSockets.add(socket)
    socket.once('close', () => { rawSockets.delete(socket) })
  })
  return server
}
