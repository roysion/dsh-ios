import assert from 'node:assert/strict'
import { test } from 'node:test'

import { FixedWindowLimiter } from '../lib/ratelimit.js'

test('eight attempts per source per window, the ninth is refused', () => {
  let now = 0
  const limiter = new FixedWindowLimiter({ limit: 8, windowMs: 60_000, maxKeys: 512, now: () => now })
  for (let attempt = 1; attempt <= 8; attempt += 1) {
    assert.equal(limiter.hit('192.168.1.20').allowed, true, `attempt ${String(attempt)}`)
  }
  const refused = limiter.hit('192.168.1.20')
  assert.equal(refused.allowed, false)
  assert.equal(refused.reason, 'limited')
  assert.ok(refused.retryAfterMs > 0 && refused.retryAfterMs <= 60_000)
  assert.equal(limiter.hit('192.168.1.21').allowed, true, 'another source is unaffected')
})

test('the window resets after its length', () => {
  let now = 0
  const limiter = new FixedWindowLimiter({ limit: 1, windowMs: 1_000, maxKeys: 8, now: () => now })
  assert.equal(limiter.hit('a').allowed, true)
  assert.equal(limiter.hit('a').allowed, false)
  now = 1_000
  assert.equal(limiter.hit('a').allowed, true)
})

test('a full key table fails closed for an unseen source', () => {
  const limiter = new FixedWindowLimiter({ limit: 8, windowMs: 60_000, maxKeys: 2 })
  assert.equal(limiter.hit('a').allowed, true)
  assert.equal(limiter.hit('b').allowed, true)
  const refused = limiter.hit('c')
  assert.equal(refused.allowed, false)
  assert.equal(refused.reason, 'table_full')
  assert.equal(limiter.size, 2, 'the table never grows past maxKeys')
  assert.equal(limiter.hit('a').allowed, true, 'a known source keeps its window')
})

test('sweep frees keys whose window already reset', () => {
  let now = 0
  const limiter = new FixedWindowLimiter({ limit: 1, windowMs: 1_000, maxKeys: 2, now: () => now })
  limiter.hit('a')
  limiter.hit('b')
  assert.equal(limiter.hit('c').allowed, false)
  now = 1_001
  limiter.sweep()
  assert.equal(limiter.size, 0)
  assert.equal(limiter.hit('c').allowed, true)
})
