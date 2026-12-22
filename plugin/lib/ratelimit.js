/**
 * Fixed-window rate limiter with a bounded key table that fails closed.
 *
 * When the table already holds `maxKeys` sources, an unseen source is refused
 * rather than admitted: a flood of distinct sources cannot grow memory, and it
 * cannot buy unlimited pairing attempts either.
 */

/** Per-source fixed-window counter table. */
export class FixedWindowLimiter {
  /**
   * @param {object} options - limiter options.
   * @param {number} options.limit - attempts allowed per window and source.
   * @param {number} options.windowMs - window length.
   * @param {number} options.maxKeys - table size; a full table refuses new sources.
   * @param {() => number} [options.now] - clock, for tests.
   */
  constructor({ limit, windowMs, maxKeys, now = Date.now }) {
    this.limit = limit
    this.windowMs = windowMs
    this.maxKeys = maxKeys
    this.now = now
    /** @type {Map<string, {count: number, resetAt: number}>} */
    this.windows = new Map()
  }

  /**
   * Record one attempt from a source.
   * @param {string} key - source identity, usually the socket address.
   * @returns {{allowed: boolean, retryAfterMs: number, reason?: 'limited'|'table_full'}} the decision.
   */
  hit(key) {
    const now = this.now()
    const existing = this.windows.get(key)
    if (existing === undefined) {
      if (this.windows.size >= this.maxKeys) {
        // Fail closed: the table is full of active sources, so this one is refused.
        return { allowed: false, retryAfterMs: this.windowMs, reason: 'table_full' }
      }
      this.windows.set(key, { count: 1, resetAt: now + this.windowMs })
      return { allowed: true, retryAfterMs: 0 }
    }
    if (existing.resetAt <= now) {
      existing.count = 1
      existing.resetAt = now + this.windowMs
      return { allowed: true, retryAfterMs: 0 }
    }
    existing.count += 1
    if (existing.count > this.limit) {
      return { allowed: false, retryAfterMs: existing.resetAt - now, reason: 'limited' }
    }
    return { allowed: true, retryAfterMs: 0 }
  }

  /** Drop windows that already reset, keeping the table available for new sources. */
  sweep() {
    const now = this.now()
    for (const [key, window] of this.windows) {
      if (window.resetAt <= now) this.windows.delete(key)
    }
  }

  /** @returns {number} how many sources the table currently holds. */
  get size() {
    return this.windows.size
  }
}
