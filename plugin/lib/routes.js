/**
 * HTTP endpoints of CONTRACT.md §1 (management, on the DSH webserver under
 * `/api/ios-access`) and §2 (client-facing, on the plugin's own listener under
 * `/ios`). Anything else on the listener is the proxy's business.
 */

import { qrSvg } from './qr.js'
import {
  AccessError, PROTOCOL, VERSION, bearerToken, encodeBase64Url, isLoopbackAddress,
  readJsonBody, sendError, sendJson,
} from './util.js'

/** Management prefix registered on the DSH webserver. */
export const MANAGEMENT_PREFIX = '/api/ios-access'

/**
 * Answer one management request. Only a loopback owner may call it: a remote
 * browser session that reached a LAN-bound DSH still gets `NOT_LOOPBACK`.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingMessage} req - request.
 * @param {import('node:http').ServerResponse} res - response.
 * @param {any} peer - admitted Peer, when the route required one.
 */
export async function handleManagement(app, req, res, peer) {
  try {
    if (!isLoopbackAddress(req.socket?.remoteAddress) || peer?.principal?.kind !== 'owner') {
      sendError(res, 403, 'NOT_LOOPBACK', 'management requests are accepted from the loopback owner only')
      return
    }
    const url = new URL(req.url ?? '/', 'http://dsh.invalid')
    const path = url.pathname.slice(MANAGEMENT_PREFIX.length) || '/'
    const method = req.method ?? 'GET'

    if (method === 'POST' && path === '/pairing/open') {
      const body = await readJsonBody(req, app.config.maxBodyBytes)
      const ttlMs = body.ttlMs
      if (ttlMs !== undefined && typeof ttlMs !== 'number') throw new AccessError(400, 'BAD_REQUEST', 'ttlMs must be a number')
      if (body.address !== undefined && (typeof body.address !== 'string' || body.address === '')) {
        throw new AccessError(400, 'BAD_REQUEST', 'address must be a non-empty address literal')
      }
      const { token, expiresAt } = app.pairing.open(ttlMs)
      // §8: the QR carries the origin of one selected listener — the chosen LAN
      // or overlay address, or the operator's public https origin for a reverse
      // proxy. Several addresses may be bound at once, so the caller may name
      // which one the phone will dial; the default is the primary.
      const bound = typeof app.network.listeners === 'function' ? app.network.listeners() : []
      const primary = bound.find((entry) => !entry.loopback) ?? bound[0]
      const address = typeof body.address === 'string' && body.address !== ''
        ? body.address
        : primary?.bindAddress
      const origin = typeof app.network.originFor === 'function'
        ? app.network.originFor(address)
        : app.network.pairOrigin()
      const pairUrl = `dshios://pair?o=${encodeBase64Url(origin)}&i=${app.config.instanceId}&k=dsh1.${app.config.instanceId}.${token}`
      sendJson(res, 200, {
        instanceId: app.config.instanceId,
        token,
        expiresAt,
        pairUrl,
        qrSvg: qrSvg(pairUrl, { ec: 'M', margin: 4, title: 'dsh-ios pairing' }),
        origin,
        address,
        // Every origin the phone could dial, so the page can offer a choice
        // instead of guessing which network the phone is on.
        origins: bound.map((entry) => ({
          address: entry.bindAddress,
          origin: typeof app.network.originFor === 'function'
            ? app.network.originFor(entry.bindAddress)
            : origin,
        })),
      })
      return
    }
    if (method === 'GET' && path === '/network') {
      sendJson(res, 200, app.network.state())
      return
    }
    if (method === 'POST' && path === '/network/select') {
      const body = await readJsonBody(req, app.config.maxBodyBytes)
      try {
        const state = await app.network.select(body)
        sendJson(res, 200, { ok: true, ...state })
      } catch (error) {
        if (error instanceof AccessError) throw error
        if (/** @type {any} */ (error).code === 'REBIND_FAILED') {
          throw new AccessError(409, 'REBIND_FAILED', error instanceof Error ? error.message : String(error))
        }
        if (/** @type {any} */ (error).code === undefined || /** @type {any} */ (error).code === 'BAD_REQUEST') {
          // Validation from `resolveProfile`: every message names its field.
          throw new AccessError(400, 'BAD_REQUEST', error instanceof Error ? error.message : String(error))
        }
        throw error
      }
      return
    }
    if (method === 'GET' && path === '/devices') {
      const devices = app.store.list()
      // `count` is the real number of stored devices; nothing truncates it.
      sendJson(res, 200, { count: devices.length, devices })
      return
    }
    if (method === 'POST' && path === '/devices/revoke') {
      const body = await readJsonBody(req, app.config.maxBodyBytes)
      if (typeof body.deviceId !== 'string' || body.deviceId === '') throw new AccessError(400, 'BAD_REQUEST', 'deviceId must be a non-empty string')
      const removed = await app.store.revoke(body.deviceId)
      app.sessions.endDevice(body.deviceId)
      if (!removed) throw new AccessError(404, 'NOT_FOUND', 'no such device')
      sendJson(res, 200, { ok: true })
      return
    }
    if (method === 'POST' && path === '/devices/reset') {
      const body = await readJsonBody(req, app.config.maxBodyBytes)
      if (body.confirm !== true) throw new AccessError(400, 'BAD_REQUEST', 'confirm must be true')
      const removed = await app.store.reset()
      app.sessions.endAll()
      sendJson(res, 200, { ok: true, removed })
      return
    }
    if (method === 'GET' && path === '/health') {
      sendJson(res, 200, {
        ok: true,
        version: VERSION,
        protocol: PROTOCOL,
        instanceId: app.config.instanceId,
        devices: app.store.count,
        sessions: app.sessions.size,
        listen: {
          host: app.listen.host,
          port: app.listen.port,
          mode: app.network.profile.mode,
          bindAddress: app.network.profile.bindAddress,
          publicOrigin: app.network.profile.publicOrigin,
          lanMode: app.network.profile.mode === 'lan' && !app.network.profile.loopback,
          origin: app.network.origin(),
          pairOrigin: app.network.pairOrigin(),
          tls: app.config.tls.mode,
          mdns: app.config.mdns.enabled,
          trustedAuthorities: app.config.trustedAuthorities,
        },
      })
      return
    }
    sendError(res, 404, 'NOT_FOUND', `no management route ${method} ${path}`)
  } catch (error) {
    if (res.headersSent) {
      res.destroy()
      return
    }
    if (error instanceof AccessError) sendError(res, error.status, error.code, error.message)
    else {
      app.logger.warn('ios-access: management request failed', error)
      sendError(res, 500, 'INTERNAL', 'the request failed')
    }
  }
}

/**
 * Answer one `/ios/*` request on the plugin's own listener.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingMessage} req - request.
 * @param {import('node:http').ServerResponse} res - response.
 * @param {URL} url - parsed request target.
 */
export async function handleClientRoute(app, req, res, url) {
  try {
    const method = req.method ?? 'GET'
    if (method === 'GET' && url.pathname === '/ios/health') {
      // The only unauthenticated endpoint: it lets an app recognise a host
      // before it holds a credential, and it discloses nothing but identity.
      sendJson(res, 200, {
        ok: true,
        protocol: PROTOCOL,
        instanceId: app.config.instanceId,
        name: app.name,
        version: VERSION,
      })
      return
    }
    if (method === 'POST' && url.pathname === '/ios/auth/pair') {
      await pair(app, req, res)
      return
    }
    if (method === 'POST' && url.pathname === '/ios/auth/renew') {
      meterAuthRequest(app, req)
      const body = await readJsonBody(req, app.config.maxBodyBytes)
      const record = requireDevice(app, body)
      const session = app.sessions.issue(record.id)
      sendJson(res, 200, { sessionToken: session.token, sessionExpiresAt: session.expiresAt, deviceExpiresAt: record.expiresAt })
      return
    }
    if (method === 'POST' && url.pathname === '/ios/auth/probe') {
      meterAuthRequest(app, req)
      const body = await readJsonBody(req, app.config.maxBodyBytes)
      const record = requireDevice(app, body)
      sendJson(res, 200, { ok: true, instanceId: app.config.instanceId, deviceId: record.id, deviceExpiresAt: record.expiresAt })
      return
    }
    if (method === 'POST' && url.pathname === '/ios/auth/logout') {
      const token = bearerToken(req.headers)
      const session = app.sessions.get(token)
      if (session === undefined) throw new AccessError(401, 'UNAUTHENTICATED', 'a live Bearer session token is required')
      await app.store.revoke(session.deviceId)
      app.sessions.endDevice(session.deviceId)
      sendJson(res, 200, { ok: true })
      return
    }
    throw new AccessError(404, 'NOT_FOUND', `no client route ${method} ${url.pathname}`)
  } catch (error) {
    if (res.headersSent) {
      res.destroy()
      return
    }
    if (error instanceof AccessError) {
      if (error.status === 429) res.setHeader('retry-after', String(Math.ceil((error.retryAfterMs ?? 1000) / 1000)))
      sendError(res, error.status, error.code, error.message)
      return
    }
    app.logger.warn('ios-access: client request failed', error)
    sendError(res, 500, 'INTERNAL', 'the request failed')
  }
}

/**
 * The device a `renew`/`probe` body names, or a 401 that says *why* it is unusable.
 *
 * `renew` used to answer one `UNAUTHENTICATED` for "unknown", "revoked" and
 * "expired" alike, so the phone could not tell a Host that merely restarted (its
 * session table is in memory) from a device the user really has to pair again —
 * and every "please pair" prompt after a relaunch came out of that ambiguity.
 * @param {object} app - plugin runtime state.
 * @param {any} body - parsed request body.
 * @returns {Record<string, any>} the usable device record.
 */
function requireDevice(app, body) {
  const { record, reason } = app.store.inspectToken(body.deviceToken)
  if (reason === 'revoked') throw new AccessError(401, 'DEVICE_REVOKED', 'this device was revoked on the Host; pair again')
  if (reason === 'expired') throw new AccessError(401, 'DEVICE_EXPIRED', 'the device registration expired; pair again')
  if (record === undefined || reason !== 'ok') {
    throw new AccessError(401, 'DEVICE_UNKNOWN', 'the device token is not registered on this Host')
  }
  return record
}

/**
 * Meter one unauthenticated auth request by source.
 *
 * `renew` and `probe` carry only a device token, so they were the one unprotected
 * path: a client stuck in a reconnect loop could arrive as fast as the network
 * allowed. The budget is generous (a healthy client renews a few times an hour) and
 * the table is bounded, so a flood cannot grow it.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingMessage} req - request.
 */
function meterAuthRequest(app, req) {
  if (app.authLimiter === undefined) return
  const source = req.socket?.remoteAddress ?? 'unknown'
  const decision = app.authLimiter.hit(source)
  if (decision.allowed) return
  throw Object.assign(
    new AccessError(429, 'RATE_LIMITED', `too many auth requests; retry in ${String(Math.ceil(decision.retryAfterMs / 1000))} s`),
    { retryAfterMs: decision.retryAfterMs },
  )
}

/**
 * Complete one pairing: rate-limit the source, claim the window, register the device.
 * @param {object} app - plugin runtime state.
 * @param {import('node:http').IncomingMessage} req - request.
 * @param {import('node:http').ServerResponse} res - response.
 */
async function pair(app, req, res) {
  const source = req.socket.remoteAddress ?? 'unknown'
  const decision = app.limiter.hit(source)
  if (!decision.allowed) {
    throw Object.assign(
      new AccessError(429, 'RATE_LIMITED', `too many pairing attempts; retry in ${String(Math.ceil(decision.retryAfterMs / 1000))} s`),
      { retryAfterMs: decision.retryAfterMs },
    )
  }
  const body = await readJsonBody(req, app.config.maxBodyBytes)
  const outcome = app.pairing.take(body.token)
  if (outcome === 'closed') throw new AccessError(403, 'PAIRING_CLOSED', 'no pairing window is open; open one from the DSH settings')
  if (outcome === 'invalid') throw new AccessError(403, 'PAIRING_INVALID', 'the pairing token is not the open window token')
  const label = typeof body.label === 'string' && body.label.trim() !== '' ? body.label.trim().slice(0, 120) : 'iOS device'
  const platform = typeof body.platform === 'string' && body.platform !== '' ? body.platform : 'ios'
  const clientVersion = typeof body.clientVersion === 'string' ? body.clientVersion.slice(0, 64) : 'unknown'
  const nativeInstanceId = typeof body.nativeInstanceId === 'string' ? body.nativeInstanceId.slice(0, 128) : undefined
  const { record, token } = await app.store.create({ label, platform, clientVersion, nativeInstanceId })
  const session = app.sessions.issue(record.id)
  sendJson(res, 200, {
    protocol: PROTOCOL,
    instanceId: app.config.instanceId,
    deviceId: record.id,
    deviceToken: token,
    deviceExpiresAt: record.expiresAt,
    sessionToken: session.token,
    sessionExpiresAt: session.expiresAt,
  })
}
