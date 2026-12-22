/**
 * One-shot pairing window.
 *
 * The plaintext pairing token is returned to the management caller once and is
 * never stored: memory holds only its SHA-256 digest and the expiry. Opening a
 * window replaces any previous window; the first successful `take` closes it,
 * so a captured token cannot be replayed.
 */

import { PAIRING_TTL_MAX_MS, PAIRING_TTL_MIN_MS } from './config.js'
import { equalDigest, randomToken, sha256Hex } from './util.js'

/** One pairing window with at most one successful claim. */
export class PairingWindow {
  /**
   * @param {object} options - window options.
   * @param {number} options.ttlMs - default lifetime of a window.
   * @param {() => number} [options.now] - clock, for tests.
   */
  constructor({ ttlMs, now = Date.now }) {
    this.defaultTtlMs = ttlMs
    this.now = now
    /** @type {{digest: string, expiresAt: number}|undefined} */
    this.active = undefined
  }

  /**
   * Open a new window, replacing any window still open.
   * @param {number} [ttlMs] - requested lifetime, clamped to the contract's 10 s – 600 s range.
   * @returns {{token: string, expiresAt: number}} the plaintext token and its expiry.
   */
  open(ttlMs) {
    const requested = ttlMs === undefined ? this.defaultTtlMs : ttlMs
    if (typeof requested !== 'number' || !Number.isFinite(requested)) {
      throw new Error('ttlMs must be a finite number')
    }
    const lifetime = Math.min(Math.max(Math.round(requested), PAIRING_TTL_MIN_MS), PAIRING_TTL_MAX_MS)
    const token = randomToken(32)
    const expiresAt = this.now() + lifetime
    this.active = { digest: sha256Hex(token), expiresAt }
    return { token, expiresAt }
  }

  /**
   * Claim the open window. A successful claim closes it.
   * @param {unknown} token - presented plaintext token.
   * @returns {'ok'|'closed'|'invalid'} the outcome the caller maps to `PAIRING_*` codes.
   */
  take(token) {
    const window = this.active
    if (window === undefined || window.expiresAt <= this.now()) {
      this.active = undefined
      return 'closed'
    }
    if (typeof token !== 'string' || token === '' || !equalDigest(window.digest, sha256Hex(token))) {
      return 'invalid'
    }
    this.active = undefined
    return 'ok'
  }

  /**
   * @returns {{open: boolean, expiresAt?: number}} the current window state, without the digest.
   */
  state() {
    const window = this.active
    if (window === undefined || window.expiresAt <= this.now()) {
      this.active = undefined
      return { open: false }
    }
    return { open: true, expiresAt: window.expiresAt }
  }

  /** Close the window, if one is open. */
  close() {
    this.active = undefined
  }
}
