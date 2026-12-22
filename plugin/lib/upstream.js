/**
 * The plugin's own identity towards the DSH it runs inside.
 *
 * DSH's `authentication-token` provider mints a signed API Cookie for any caller
 * that can present the process launch token on `GET /connect`. The plugin does
 * exactly what a browser tab would do — one loopback GET, one `Set-Cookie` — and
 * then speaks for the local owner on every proxied request.
 *
 * Where the launch token comes from: `authentication-token` keeps it in a
 * module-private WeakMap keyed by the root context and exposes it only through
 * the public `webserver/entry-url` event (`authenticatedUrl(baseUrl)`), which is
 * the same mechanism the shipped provider uses to print the `dsh web` URL. If a
 * host version publishes no token-bearing entry, the exchange cannot happen and
 * the plugin answers `UNAUTHENTICATED` instead of proxying unauthenticated:
 * there is no second, weaker fallback here.
 */

import { request as httpRequest } from 'node:http'
import { request as httpsRequest } from 'node:https'

import { AccessError } from './util.js'

/** Loopback host names a token may be replayed to when the upstream is itself loopback. */
const LOOPBACK_HOSTNAMES = new Set(['127.0.0.1', 'localhost', '[::1]', '::1'])

/** Owns the upstream Cookie and the launch-token lookup. */
export class UpstreamClient {
  /**
   * @param {object} options - client options.
   * @param {any} options.ctx - plugin context, used for the `webserver/entry-url` emit.
   * @param {URL|(() => URL)} options.origin - upstream DSH origin, for example
   *   `http://127.0.0.1:3080`, or a resolver read on first use. The resolver form
   *   keeps activation independent of the webserver's listen state.
   * @param {{warn: (message: string, detail?: unknown) => void}} [options.logger] - diagnostics sink.
   */
  constructor({ ctx, origin, logger }) {
    this.ctx = ctx
    this.resolveOrigin = typeof origin === 'function' ? origin : () => origin
    /** @type {URL|undefined} */
    this.resolvedOrigin = undefined
    this.logger = logger ?? { warn: () => {} }
    /** @type {string|undefined} `name=value` of the signed API Cookie. */
    this.cookie = undefined
    /** @type {Promise<string>|undefined} in-flight exchange. */
    this.pending = undefined
    /** @type {string|undefined} cached process launch token. */
    this.token = undefined
  }

  /** @returns {URL} the upstream DSH origin, resolved once. */
  get origin() {
    this.resolvedOrigin ??= this.resolveOrigin()
    return this.resolvedOrigin
  }

  /** @returns {string} the upstream `host:port` authority a `Host` header must carry. */
  get authority() {
    return this.origin.host
  }

  /**
   * Resolve the process launch token from the public entry-URL event.
   * @returns {string|undefined} the token, or undefined when no provider publishes one.
   */
  launchToken() {
    if (this.token !== undefined) return this.token
    const entries = []
    try {
      this.ctx.emit(this.ctx.webServer, 'webserver/entry-url', this.origin.origin, entries)
    } catch (error) {
      this.logger.warn('ios-access: cannot collect DSH entry URLs for the upstream exchange', error)
      return undefined
    }
    let loopbackToken
    for (const entry of entries) {
      if (typeof entry?.url !== 'string') continue
      let url
      try {
        url = new URL(entry.url)
      } catch {
        continue
      }
      const token = url.searchParams.get('token')
      if (token === null || token === '') continue
      if (url.origin === this.origin.origin) {
        this.token = token
        return token
      }
      // A remote or LAN entry advertises a different origin while the listener
      // this plugin dials is still loopback. Reuse such a token only for a
      // loopback upstream: it never leaves this machine either way.
      if (loopbackToken === undefined && LOOPBACK_HOSTNAMES.has(this.origin.hostname)) loopbackToken = token
    }
    this.token = loopbackToken
    return this.token
  }

  /**
   * Exchange the launch token for the owner Cookie, caching it.
   * @param {boolean} [force] - discard the cached Cookie and exchange again.
   * @returns {Promise<string>} the `Cookie` header value.
   * @throws {AccessError} `503 UNAUTHENTICATED` when no token or no Cookie is available.
   */
  async ensureCookie(force = false) {
    if (!force && this.cookie !== undefined) return this.cookie
    if (force) this.cookie = undefined
    this.pending ??= this.#exchange().finally(() => { this.pending = undefined })
    return this.pending
  }

  /**
   * Drop the cached Cookie after the upstream rejected it.
   */
  invalidate() {
    this.cookie = undefined
  }

  /**
   * @returns {Promise<string>} the exchanged Cookie header value.
   */
  async #exchange() {
    const token = this.launchToken()
    if (token === undefined) {
      throw new AccessError(503, 'UNAUTHENTICATED', 'the running DSH publishes no launch token, so the plugin cannot mint an owner session')
    }
    const url = new URL('/connect', this.origin)
    url.searchParams.set('token', token)
    url.searchParams.set('interactions', 'answer')
    const response = await new Promise((resolve, reject) => {
      const request = this.createRequest({ method: 'GET', path: `${url.pathname}${url.search}`, headers: { accept: '*/*' } })
      request.once('response', resolve)
      request.once('error', reject)
      request.end()
    })
    // Drain the redirect body so the socket is reusable.
    response.resume()
    if (response.statusCode !== 302) {
      throw new AccessError(503, 'UNAUTHENTICATED', `upstream /connect answered ${String(response.statusCode)} instead of a redirect`)
    }
    const setCookie = response.headers['set-cookie']
    const first = Array.isArray(setCookie) ? setCookie[0] : setCookie
    if (typeof first !== 'string' || first === '') {
      throw new AccessError(503, 'UNAUTHENTICATED', 'upstream /connect answered without a session cookie')
    }
    this.cookie = first.split(';')[0]
    return this.cookie
  }

  /**
   * Create a client request to the upstream. The caller owns the response and
   * must set `Host` itself only when it deliberately overrides the authority.
   * @param {object} options - request options.
   * @param {string} options.method - HTTP method.
   * @param {string} options.path - path plus query, as received.
   * @param {Record<string, string|string[]>} options.headers - end-to-end headers.
   * @returns {import('node:http').ClientRequest} an unsent request.
   */
  createRequest({ method, path, headers }) {
    const secure = this.origin.protocol === 'https:'
    const request = (secure ? httpsRequest : httpRequest)({
      protocol: this.origin.protocol,
      host: this.origin.hostname.replace(/^\[|\]$/gu, ''),
      port: this.origin.port === '' ? (secure ? 443 : 80) : Number(this.origin.port),
      method,
      path,
      headers,
      // The upstream is this machine's own listener. A self-signed certificate
      // there is the administrator's own material and the hop never leaves the
      // host, so verification is skipped rather than made a configuration knob.
      ...(secure ? { rejectUnauthorized: false } : {}),
    })
    request.setNoDelay?.(true)
    return request
  }
}
