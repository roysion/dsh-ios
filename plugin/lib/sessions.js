/**
 * In-process session tokens: the short-lived credential a paired app presents as
 * `Authorization: Bearer <sessionToken>` on proxied requests. Sessions are not
 * persisted; restarting the host ends them, and the device token renews them.
 */

import { randomToken } from './util.js'

/** Session token table with an absolute lifetime and a named bound. */
export class SessionRegistry {
  /**
   * @param {object} options - registry options.
   * @param {number} options.ttlMs - session lifetime.
   * @param {number} options.maxSessions - named bound; the oldest session is evicted beyond it.
   * @param {() => number} [options.now] - clock, for tests.
   */
  constructor({ ttlMs, maxSessions, now = Date.now }) {
    this.ttlMs = ttlMs
    this.maxSessions = maxSessions
    this.now = now
    /** @type {Map<string, {deviceId: string, expiresAt: number}>} */
    this.sessions = new Map()
  }

  /**
   * Issue a session for one device.
   * @param {string} deviceId - device id.
   * @returns {{token: string, expiresAt: number}} the plaintext token and its expiry.
   */
  issue(deviceId) {
    // One live session per device. Renewing used to append a new entry every time, so
    // a client that renewed on every reconnect filled the table and pushed *other*
    // devices' sessions out — those then reconnected in a loop, renewing more.
    this.endDevice(deviceId)
    if (this.sessions.size >= this.maxSessions) {
      const oldest = this.sessions.keys().next()
      if (!oldest.done) this.sessions.delete(oldest.value)
    }
    const token = randomToken(32)
    const expiresAt = this.now() + this.ttlMs
    this.sessions.set(token, { deviceId, expiresAt })
    return { token, expiresAt }
  }

  /**
   * Resolve a presented session token.
   * @param {unknown} token - presented token.
   * @returns {{deviceId: string, expiresAt: number}|undefined} the session while live.
   */
  get(token) {
    if (typeof token !== 'string' || token === '') return undefined
    const session = this.sessions.get(token)
    if (session === undefined) return undefined
    if (session.expiresAt <= this.now()) {
      this.sessions.delete(token)
      return undefined
    }
    return session
  }

  /**
   * End one session.
   * @param {string} token - session token.
   * @returns {boolean} whether a session was removed.
   */
  end(token) {
    return this.sessions.delete(token)
  }

  /**
   * End every session of one device.
   * @param {string} deviceId - device id.
   * @returns {number} how many sessions were removed.
   */
  endDevice(deviceId) {
    let removed = 0
    for (const [token, session] of this.sessions) {
      if (session.deviceId !== deviceId) continue
      this.sessions.delete(token)
      removed += 1
    }
    return removed
  }

  /**
   * End every session.
   * @returns {number} how many sessions were removed.
   */
  endAll() {
    const removed = this.sessions.size
    this.sessions.clear()
    return removed
  }

  /** @returns {number} how many sessions are live or expired-but-present. */
  get size() {
    return this.sessions.size
  }

  /** Drop expired sessions. */
  sweep() {
    const now = this.now()
    for (const [token, session] of this.sessions) {
      if (session.expiresAt <= now) this.sessions.delete(token)
    }
  }
}
