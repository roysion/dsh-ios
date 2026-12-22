import assert from 'node:assert/strict'
import { createHash } from 'node:crypto'
import { test } from 'node:test'

import { Config, DEFAULTS, resolveConfig } from '../lib/config.js'

/** Every value `cordis.patch.yml` writes, kept here so a drift fails the suite. */
const PATCH = {
  listenHost: '127.0.0.1',
  listenPort: 3445,
  lanMode: false,
  trustedAuthorities: [],
  tls: { mode: 'disabled' },
  pairingTtlMs: 120_000,
  deviceTtlMs: 7_776_000_000,
  sessionTtlMs: 28_800_000,
  maxDevices: null,
  maxSessions: 256,
  maxConnections: 256,
  maxBodyBytes: 167_772_160,
  requestTimeoutMs: 120_000,
  rateLimitWindowMs: 60_000,
  maxPairingAttempts: 8,
  maxRateLimitKeys: 512,
}

const base = () => ({ stateDir: '/var/lib/dsh/ios-access' })

test('the loader defaults equal the values in cordis.patch.yml', () => {
  const resolved = resolveConfig({ ...base(), ...PATCH })
  for (const [key, value] of Object.entries(PATCH)) {
    if (key === 'tls') continue
    assert.deepEqual(resolved[key], value, key)
  }
  assert.deepEqual(DEFAULTS, PATCH)
})

test('derived paths and instanceId follow the contract', () => {
  const resolved = resolveConfig(base())
  assert.equal(resolved.devicesDir, '/var/lib/dsh/ios-access/devices')
  assert.equal(resolved.pairingFile, '/var/lib/dsh/ios-access/pairing.json')
  assert.equal(resolved.settingsFile, '/var/lib/dsh/ios-access/settings.json')
  assert.equal(resolved.instanceId, createHash('sha256').update(resolved.stateDir).digest('hex').slice(0, 16))
  assert.match(resolved.instanceId, /^[0-9a-f]{16}$/u)
})

test('maxDevices: null means unlimited and is preserved as null', () => {
  assert.equal(resolveConfig(base()).maxDevices, null)
  assert.equal(resolveConfig({ ...base(), maxDevices: null }).maxDevices, null)
  assert.equal(resolveConfig({ ...base(), maxDevices: 7 }).maxDevices, 7)
  assert.throws(() => resolveConfig({ ...base(), maxDevices: 0 }), /maxDevices/u)
  assert.throws(() => resolveConfig({ ...base(), maxDevices: 1.5 }), /maxDevices/u)
  assert.throws(() => resolveConfig({ ...base(), maxDevices: -1 }), /maxDevices/u)
})

test('a non-loopback listener requires lanMode and a named authority', () => {
  assert.throws(() => resolveConfig({ ...base(), listenHost: '192.168.1.9' }), /lanMode/u)
  assert.throws(
    () => resolveConfig({ ...base(), listenHost: '192.168.1.9', lanMode: true, tls: { mode: 'provided', certFile: '/c', keyFile: '/k' } }),
    /trustedAuthorities/u,
  )
  const resolved = resolveConfig({
    ...base(),
    listenHost: '192.168.1.9',
    lanMode: true,
    trustedAuthorities: ['192.168.1.9:3445'],
    tls: { mode: 'provided', certFile: '/c', keyFile: '/k' },
  })
  assert.equal(resolved.lanMode, true)
  assert.deepEqual(resolved.trustedAuthorities, ['192.168.1.9:3445'])
})

test('the wildcard address is always rejected', () => {
  assert.throws(() => resolveConfig({ ...base(), listenHost: '0.0.0.0' }), /one interface/u)
  assert.throws(() => resolveConfig({ ...base(), listenHost: '::' }), /one interface/u)
})

test('plaintext is allowed on a private listenHost and still refused on a public one', () => {
  assert.equal(resolveConfig(base()).tls.mode, 'disabled')
  // A home NAS has no certificate; a private address may listen in plaintext,
  // which is what the iOS client's NSAllowsLocalNetworking covers.
  const privatePlaintext = resolveConfig({
    ...base(), listenHost: '192.168.1.9', lanMode: true,
    trustedAuthorities: ['192.168.1.9:3445'], tls: { mode: 'disabled' },
  })
  assert.equal(privatePlaintext.tls.mode, 'disabled')
  assert.equal(privatePlaintext.profile.origin, 'http://192.168.1.9:3445')
  // A public address still needs TLS.
  assert.throws(
    () => resolveConfig({
      ...base(), listenHost: '8.8.8.8', lanMode: true,
      trustedAuthorities: ['8.8.8.8:3445'], tls: { mode: 'disabled' },
    }),
    /loopback or private LAN listenHost/u,
  )
  assert.throws(
    () => resolveConfig({ ...base(), tls: { mode: 'provided' } }),
    /certFile/u,
  )
})

test('session lifetime may not outlive the device', () => {
  assert.throws(() => resolveConfig({ ...base(), deviceTtlMs: 60_000, sessionTtlMs: 120_000 }), /sessionTtlMs/u)
  const resolved = resolveConfig({ ...base(), deviceTtlMs: 120_000, sessionTtlMs: 60_000 })
  assert.equal(resolved.sessionTtlMs, 60_000)
})

test('pairing TTL stays inside the contract range', () => {
  assert.throws(() => resolveConfig({ ...base(), pairingTtlMs: 9_999 }), /pairingTtlMs/u)
  assert.throws(() => resolveConfig({ ...base(), pairingTtlMs: 600_001 }), /pairingTtlMs/u)
  assert.equal(resolveConfig({ ...base(), pairingTtlMs: 600_000 }).pairingTtlMs, 600_000)
})

test('stateDir is required and the config is frozen', () => {
  assert.throws(() => resolveConfig({}), /stateDir/u)
  const resolved = resolveConfig(base())
  assert.equal(Object.isFrozen(resolved), true)
})

test('the exported Config validates through the Standard Schema contract', () => {
  const ok = Config['~standard'].validate(base())
  assert.equal(ok.value.instanceId.length, 16)
  const bad = Config['~standard'].validate({})
  assert.match(bad.issues[0].message, /stateDir/u)
  assert.equal(Config['~standard'].version, 1)
})
