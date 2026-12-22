import assert from 'node:assert/strict'
import { test } from 'node:test'

import { PairingWindow } from '../lib/pairing.js'

test('a pairing token is 32 random bytes as base64url and only its digest is kept', () => {
  const window = new PairingWindow({ ttlMs: 120_000 })
  const { token, expiresAt } = window.open()
  assert.equal(token.length, 43)
  assert.match(token, /^[A-Za-z0-9_-]{43}$/u)
  assert.equal(window.active.digest.length, 64)
  assert.equal(window.active.digest.includes(token), false)
  assert.ok(expiresAt > Date.now())
})

test('the window is one-shot: the first claim closes it', () => {
  const window = new PairingWindow({ ttlMs: 120_000 })
  const { token } = window.open()
  assert.equal(window.take(token), 'ok')
  assert.equal(window.take(token), 'closed')
  assert.equal(window.state().open, false)
})

test('a wrong token does not consume the window', () => {
  const window = new PairingWindow({ ttlMs: 120_000 })
  const { token } = window.open()
  assert.equal(window.take('wrong'), 'invalid')
  assert.equal(window.state().open, true)
  assert.equal(window.take(token), 'ok')
})

test('the window expires after its TTL', () => {
  let now = 1_000_000
  const window = new PairingWindow({ ttlMs: 120_000, now: () => now })
  const { token, expiresAt } = window.open()
  assert.equal(expiresAt, now + 120_000)
  now += 120_000
  assert.equal(window.take(token), 'closed')
})

test('opening again replaces the previous window', () => {
  const window = new PairingWindow({ ttlMs: 120_000 })
  const first = window.open()
  const second = window.open()
  assert.equal(window.take(first.token), 'invalid')
  assert.equal(window.take(second.token), 'ok')
})

test('a requested TTL is clamped to the contract range', () => {
  const window = new PairingWindow({ ttlMs: 120_000 })
  const short = window.open(1_000)
  assert.ok(short.expiresAt - Date.now() >= 9_000)
  const long = window.open(9_000_000)
  assert.ok(long.expiresAt - Date.now() <= 600_000)
})

test('a non-numeric TTL is rejected', () => {
  const window = new PairingWindow({ ttlMs: 120_000 })
  assert.throws(() => window.open(Number.NaN), /ttlMs/u)
  assert.throws(() => window.open(/** @type {any} */ ('120000')), /ttlMs/u)
})
