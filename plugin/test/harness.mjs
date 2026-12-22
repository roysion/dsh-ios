/**
 * Test harness: a fake DSH upstream, a plugin runtime built by the same factory
 * `apply` uses, and small request/response doubles for the management handlers.
 */

import { createServer } from 'node:http'
import { mkdtemp, rm } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'

import { createRuntime } from '../index.mjs'
import { resolveConfig } from '../lib/config.js'
import { createListener } from '../lib/proxy.js'

/** Launch token the fake DSH accepts on `/connect`. */
export const LAUNCH_TOKEN = 'test-launch-token'
/** Cookie the fake DSH mints and later requires. */
export const OWNER_COOKIE = 'dsh-auth-test=cookie-value'

/** Logger that keeps routine output out of the report but surfaces warnings.
 * A failing request logs through `warn`, and CI needs that line to diagnose a
 * platform-specific failure, so warnings and errors go to stderr. */
export const quietLogger = {
  info: () => {},
  warn: (...args) => { console.error('[plugin warn]', ...args) },
  error: (...args) => { console.error('[plugin error]', ...args) },
}

/**
 * Start a fake DSH: the `/connect` exchange, one cookie-guarded route, one echo
 * route, and a raw WebSocket upgrade that echoes bytes.
 * @returns {Promise<{origin: string, requests: {path: string, headers: any}[], close: () => Promise<void>}>} the fake upstream.
 */
export async function startFakeDsh() {
  const requests = []
  const upgraded = new Set()
  const server = createServer((req, res) => {
    requests.push({ path: req.url ?? '/', headers: req.headers })
    const url = new URL(req.url ?? '/', 'http://upstream.invalid')
    if (url.pathname === '/connect') {
      const token = url.searchParams.get('token')
      if (token !== LAUNCH_TOKEN) {
        res.writeHead(401, { 'content-type': 'text/plain' })
        res.end('unauthorized')
        return
      }
      res.writeHead(302, {
        'cache-control': 'no-store',
        location: './api/remote.mux',
        'set-cookie': `${OWNER_COOKIE}; Path=/; HttpOnly; SameSite=Lax`,
      })
      res.end()
      return
    }
    const authorized = req.headers.cookie === OWNER_COOKIE
    if (url.pathname === '/api/ping') {
      if (!authorized) {
        res.writeHead(401, { 'content-type': 'text/plain' })
        res.end('unauthorized')
        return
      }
      res.writeHead(200, { 'content-type': 'application/json' })
      res.end(JSON.stringify({ ok: true, method: req.method, cookie: req.headers.cookie }))
      return
    }
    if (url.pathname === '/api/echo') {
      const chunks = []
      req.on('data', chunk => chunks.push(chunk))
      req.on('end', () => {
        res.writeHead(200, { 'content-type': 'application/json', 'x-upstream': 'echo' })
        res.end(JSON.stringify({
          bytes: Buffer.concat(chunks).length,
          authorization: req.headers.authorization ?? null,
          deviceId: req.headers['x-device-id'] ?? null,
        }))
      })
      return
    }
    res.writeHead(404, { 'content-type': 'text/plain' })
    res.end('not found')
  })
  server.on('upgrade', (req, socket) => {
    requests.push({ path: req.url ?? '/', headers: req.headers })
    upgraded.add(socket)
    socket.once('close', () => { upgraded.delete(socket) })
    if (req.headers.cookie !== OWNER_COOKIE) {
      socket.end('HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n')
      return
    }
    socket.write('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: fake-accept\r\n\r\n')
    socket.on('data', chunk => socket.write(chunk))
  })
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve) })
  const address = server.address()
  const origin = `http://127.0.0.1:${String(address.port)}`
  return {
    origin,
    requests,
    close: () => new Promise((resolve) => {
      // Node does not reach upgraded sockets from closeAllConnections(), so the
      // fake upstream tears them down explicitly, exactly as DSH's webserver does.
      for (const socket of upgraded) socket.destroy()
      server.close(() => { resolve(undefined) })
      server.closeAllConnections()
    }),
  }
}

/**
 * Start the plugin's listener against a fake DSH.
 * @param {object} [overrides] - configuration overrides.
 * @param {object} [options] - harness options.
 * @param {boolean} [options.publishToken] - whether the fake host publishes a launch token.
 * @param {object} [options.network] - network-controller overrides (`interfaces`, `detect`,
 *   `publisherFactory`), so reachability tests never touch the real interfaces.
 * @param {(profile: object) => Promise<{host: string, port: number}>} [options.rebind] - stand-in for the
 *   listener rebind, for address ranges that cannot be bound on the test machine.
 * @returns {Promise<object>} the running harness.
 */
export async function startAccess(overrides = {}, { publishToken = true, network, rebind } = {}) {
  const stateDir = await mkdtemp(join(tmpdir(), 'ios-access-test-'))
  const fake = await startFakeDsh()
  const config = resolveConfig({
    stateDir,
    listenHost: '127.0.0.1',
    listenPort: 0,
    ...overrides,
  })
  const ctx = {
    logger: quietLogger,
    webServer: { getOrigin: () => fake.origin },
    emit: (_subject, event, _baseUrl, entries) => {
      if (event !== 'webserver/entry-url' || !publishToken) return
      entries.push({ label: 'dsh web', url: `${fake.origin}/?token=${LAUNCH_TOKEN}`, open: true })
    },
  }
  const app = await createRuntime({
    ctx,
    config,
    logger: quietLogger,
    upstreamOrigin: () => new URL(fake.origin),
    network,
  })
  if (rebind !== undefined) {
    // The controller now rebinds a *set* of listeners; a stub written for one
    // address keeps working and the set is reported back in the new shape.
    app.hooks.rebind = async (profiles) => {
      const list = Array.isArray(profiles) ? profiles : [profiles]
      const bound = []
      let host = '127.0.0.1'
      let port = app.listen.port
      for (const profile of list) {
        const result = await rebind(profile)
        bound.push(profile)
        host = result.host
        port = result.port
      }
      return { bound, failures: [], host, port }
    }
  }
  const server = createListener(app)
  app.server = server
  await new Promise((resolve) => { server.listen(0, '127.0.0.1', resolve) })
  const address = server.address()
  app.listen.port = address.port
  const base = `http://127.0.0.1:${String(address.port)}`

  /**
   * Pair one device through the client-facing endpoint.
   * @param {object} [facts] - pairing facts.
   * @returns {Promise<any>} the `/ios/auth/pair` response.
   */
  const pairDevice = async (facts = {}) => {
    const { token } = app.pairing.open()
    const response = await fetch(`${base}/ios/auth/pair`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ token, label: 'iPhone', platform: 'ios', clientVersion: '1.0', ...facts }),
    })
    return { status: response.status, body: await response.json() }
  }

  return {
    app,
    base,
    fake,
    stateDir,
    pairDevice,
    close: async () => {
      // Upgraded sockets are not reached by closeAllConnections(); the plugin
      // tracks them, and the harness tears them down the same way `apply` does.
      for (const socket of app.connections) socket.destroy()
      await new Promise((resolve) => {
        server.close(() => { resolve(undefined) })
        server.closeAllConnections()
      })
      await fake.close()
      await rm(stateDir, { recursive: true, force: true })
    },
  }
}

/**
 * A minimal request double for the management handlers.
 * @param {object} options - request facts.
 * @param {string} [options.method] - HTTP method.
 * @param {string} [options.url] - request target.
 * @param {object} [options.headers] - request headers.
 * @param {unknown} [options.body] - JSON body.
 * @param {string} [options.remoteAddress] - peer address.
 * @returns {any} a request-shaped object with an async body iterator.
 */
export function fakeRequest({ method = 'GET', url = '/', headers = {}, body, remoteAddress = '127.0.0.1' }) {
  const payload = body === undefined ? [] : [Buffer.from(JSON.stringify(body), 'utf8')]
  return {
    method,
    url,
    headers,
    socket: { remoteAddress },
    async* [Symbol.asyncIterator]() {
      for (const chunk of payload) yield chunk
    },
  }
}

/**
 * A response double that records status, headers and body.
 * @returns {any} a response-shaped recorder.
 */
export function fakeResponse() {
  const chunks = []
  const response = {
    status: undefined,
    headers: undefined,
    destroyed: false,
    get headersSent() { return response.status !== undefined },
    writeHead(status, headers) {
      response.status = status
      response.headers = headers
      return response
    },
    setHeader(name, value) {
      response.headers = { ...(response.headers ?? {}), [name]: value }
    },
    end(chunk) {
      if (chunk !== undefined) chunks.push(Buffer.from(chunk))
      response.finished = true
    },
    destroy() { response.destroyed = true },
    json() {
      return JSON.parse(Buffer.concat(chunks).toString('utf8'))
    },
    text() {
      return Buffer.concat(chunks).toString('utf8')
    },
  }
  return response
}
