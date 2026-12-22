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

import { handleClientRoute } from './routes.js'
import { DeviceStore } from './devices.js'
import { AccessError, bearerToken, sendError } from './util.js'

/** The one upgrade path a paired app may open. */
export const UPGRADE_PATH = '/api/remote.mux'

/** Connection-scoped headers never forwarded in either direction. */
const HOP_BY_HOP = new Set([
  'connection', 'keep-alive', 'proxy-authenticate', 'proxy-authorization',
  'te', 'trailer', 'transfer-encoding', 'upgrade',
])

/** Request headers the proxy owns: never copied from the app to DSH. */
const OWNED_REQUEST_HEADERS = new Set(['authorization', 'x-device-id', 'cookie', 'host'])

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
  const cached = app.upstream.cookie !== undefined
  const cookie = await app.upstream.ensureCookie()
  const path = `${url.pathname}${url.search}`
  const headers = filterRequestHeaders(req.headers, cookie)
  const hasBody = req.headers['content-length'] !== undefined || req.headers['transfer-encoding'] !== undefined
  let retried = false
  let settled = false
  const finish = () => {
    settled = true
    clearTimeout(timer)
  }
  const timer = setTimeout(() => {
    if (settled) return
    settled = true
    req.destroy()
    sendError(res, 504, 'UPSTREAM_TIMEOUT', `the upstream did not answer within ${String(app.config.requestTimeoutMs)} ms`)
  }, app.config.requestTimeoutMs)
  timer.unref?.()

  const attempt = () => {
    const upstream = app.upstream.createRequest({ method: req.method ?? 'GET', path, headers })
    let received = 0
    upstream.once('response', (response) => {
      if (settled) {
        response.resume()
        return
      }
      // A rejected Cookie is refreshed once for a body-less request; a request
      // that carried a body is answered as-is so the app can retry with the
      // Cookie the proxy has just renewed.
      if ((response.statusCode === 401 || response.statusCode === 403) && cached && !hasBody && !retried) {
        retried = true
        app.upstream.invalidate()
        response.resume()
        void app.upstream.ensureCookie()
          .then((fresh) => {
            headers.cookie = fresh
            attempt()
          })
          .catch((error) => {
            finish()
            respondFailure(app, res, error)
          })
        return
      }
      finish()
      if (response.statusCode === 401 || response.statusCode === 403) app.upstream.invalidate()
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
  if (!isAllowedUpgrade(url.pathname)) {
    socket.end('HTTP/1.1 403 Forbidden\r\nConnection: close\r\nContent-Length: 0\r\n\r\n')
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

  const cookie = await app.upstream.ensureCookie()
  const headers = filterRequestHeaders(req.headers, cookie)
  // Forward the app's own key so the upstream's `Sec-WebSocket-Accept` matches
  // what the app expects; the 101 headers are then relayed verbatim.
  headers.connection = 'Upgrade'
  headers.upgrade = 'websocket'
  const upstream = app.upstream.createRequest({ method: 'GET', path: `${url.pathname}${url.search}`, headers })
  app.connections.add(socket)
  socket.once('close', () => { app.connections.delete(socket) })
  upstream.once('upgrade', (response, upstreamSocket, upstreamHead) => {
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
    upstreamSocket.once('close', () => { socket.destroy() })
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
  return server
}
