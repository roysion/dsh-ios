import assert from 'node:assert/strict'
import { test } from 'node:test'

import { handleManagement } from '../lib/routes.js'
import { fakeRequest, fakeResponse, startAccess } from './harness.mjs'

const OWNER = { principal: { kind: 'owner' } }

/**
 * Call one management route against a running harness.
 * @param {object} harness - running harness.
 * @param {object} options - request facts.
 * @returns {Promise<any>} the recorded response.
 */
async function management(harness, options) {
  const response = fakeResponse()
  const peer = 'peer' in options ? options.peer : OWNER
  await handleManagement(harness.app, fakeRequest(options), response, peer)
  return response
}

test('management routes refuse a non-loopback peer', async () => {
  const harness = await startAccess()
  try {
    const remote = await management(harness, { url: '/api/ios-access/health', remoteAddress: '192.168.1.30' })
    assert.equal(remote.status, 403)
    assert.equal(remote.json().error, 'NOT_LOOPBACK')
    const anonymous = await management(harness, { url: '/api/ios-access/health', peer: undefined })
    assert.equal(anonymous.status, 403)
    assert.equal(anonymous.json().error, 'NOT_LOOPBACK')
  } finally {
    await harness.close()
  }
})

test('pairing/open returns a one-shot token, the pair URL and a QR image', async () => {
  const harness = await startAccess()
  try {
    const response = await management(harness, {
      method: 'POST',
      url: '/api/ios-access/pairing/open',
      headers: { 'content-type': 'application/json' },
      body: { ttlMs: 30_000 },
    })
    assert.equal(response.status, 200)
    const body = response.json()
    assert.equal(body.instanceId, harness.app.config.instanceId)
    assert.equal(body.token.length, 43)
    assert.ok(body.expiresAt > Date.now() && body.expiresAt <= Date.now() + 30_000)
    assert.equal(body.origin, harness.base)
    const decoded = decodeURIComponent(new URLSearchParams(body.pairUrl.split('?')[1]).get('o'))
    assert.equal(Buffer.from(decoded, 'base64url').toString('utf8'), body.origin)
    assert.equal(
      body.pairUrl,
      `dshios://pair?o=${Buffer.from(body.origin, 'utf8').toString('base64url')}&i=${body.instanceId}&k=dsh1.${body.instanceId}.${body.token}`,
    )
    assert.match(body.qrSvg, /^<svg /u)
  } finally {
    await harness.close()
  }
})

test('device listing, revocation, reset and health answer the contract shape', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    assert.equal(paired.status, 200)
    const deviceId = paired.body.deviceId

    const listed = await management(harness, { url: '/api/ios-access/devices' })
    assert.equal(listed.status, 200)
    const listing = listed.json()
    assert.equal(listing.count, 1)
    assert.deepEqual(Object.keys(listing.devices[0]).sort(), [
      'clientVersion', 'createdAt', 'expiresAt', 'id', 'label', 'lastSeenAt', 'platform',
    ])
    assert.equal(listing.devices[0].tokenHash, undefined, 'the digest is never exposed')

    const revoked = await management(harness, {
      method: 'POST',
      url: '/api/ios-access/devices/revoke',
      headers: { 'content-type': 'application/json' },
      body: { deviceId },
    })
    assert.equal(revoked.status, 200)
    assert.equal(revoked.json().ok, true)

    await harness.pairDevice()
    const reset = await management(harness, {
      method: 'POST',
      url: '/api/ios-access/devices/reset',
      headers: { 'content-type': 'application/json' },
      body: { confirm: true },
    })
    assert.equal(reset.status, 200)
    assert.deepEqual(reset.json(), { ok: true, removed: 1 })
    assert.equal((await management(harness, { url: '/api/ios-access/devices' })).json().count, 0)

    const health = (await management(harness, { url: '/api/ios-access/health' })).json()
    assert.equal(health.ok, true)
    assert.equal(health.protocol, '1')
    assert.equal(health.instanceId, harness.app.config.instanceId)
    assert.equal(health.devices, 0)
    assert.equal(typeof health.sessions, 'number')
    assert.equal(health.listen.host, '127.0.0.1')
    assert.equal(health.listen.lanMode, false)
  } finally {
    await harness.close()
  }
})

test('reset requires an explicit confirmation', async () => {
  const harness = await startAccess()
  try {
    const response = await management(harness, {
      method: 'POST',
      url: '/api/ios-access/devices/reset',
      headers: { 'content-type': 'application/json' },
      body: { confirm: 'yes' },
    })
    assert.equal(response.status, 400)
    assert.equal(response.json().error, 'BAD_REQUEST')
  } finally {
    await harness.close()
  }
})

test('/ios/health needs no credential and discloses only identity', async () => {
  const harness = await startAccess()
  try {
    const response = await fetch(`${harness.base}/ios/health`)
    assert.equal(response.status, 200)
    const body = await response.json()
    assert.deepEqual(Object.keys(body).sort(), ['instanceId', 'name', 'ok', 'protocol', 'version'])
    assert.equal(body.ok, true)
    assert.equal(body.protocol, '1')
    assert.equal(body.instanceId, harness.app.config.instanceId)
  } finally {
    await harness.close()
  }
})

test('pair, renew, probe and logout complete a device lifetime', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    assert.equal(paired.status, 200)
    assert.equal(paired.body.protocol, '1')
    assert.equal(paired.body.instanceId, harness.app.config.instanceId)
    assert.equal(paired.body.deviceId.length, 32)
    assert.equal(paired.body.deviceToken.length, 43)
    assert.equal(paired.body.sessionToken.length, 43)
    assert.ok(paired.body.sessionExpiresAt > Date.now())
    assert.ok(paired.body.deviceExpiresAt > paired.body.sessionExpiresAt)

    const renew = await fetch(`${harness.base}/ios/auth/renew`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ deviceToken: paired.body.deviceToken }),
    })
    assert.equal(renew.status, 200)
    const renewed = await renew.json()
    assert.equal(renewed.sessionToken.length, 43)
    assert.notEqual(renewed.sessionToken, paired.body.sessionToken)

    const probe = await fetch(`${harness.base}/ios/auth/probe`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ deviceToken: paired.body.deviceToken }),
    })
    assert.equal(probe.status, 200)
    assert.deepEqual((await probe.json()).deviceId, paired.body.deviceId)

    const logout = await fetch(`${harness.base}/ios/auth/logout`, {
      method: 'POST',
      headers: { authorization: `Bearer ${renewed.sessionToken}` },
    })
    assert.equal(logout.status, 200)
    assert.equal(harness.app.store.count, 0, 'logout revokes the device')
    const afterLogout = await fetch(`${harness.base}/ios/auth/probe`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ deviceToken: paired.body.deviceToken }),
    })
    assert.equal(afterLogout.status, 401)
  } finally {
    await harness.close()
  }
})

test('renew says why a device is unusable, not just 401', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    const renew = token => fetch(`${harness.base}/ios/auth/renew`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ deviceToken: token }),
    })

    // An unknown token: this Host never registered it.
    const unknown = await renew('not-a-token')
    assert.equal(unknown.status, 401)
    assert.equal((await unknown.json()).error, 'DEVICE_UNKNOWN')

    // Revoked: the record is still on disk, it was taken away.
    const record = harness.app.store.devices.get(paired.body.deviceId)
    record.revokedAt = Date.now()
    const revoked = await renew(paired.body.deviceToken)
    assert.equal(revoked.status, 401)
    assert.equal(
      (await revoked.json()).error,
      'DEVICE_REVOKED',
      'a revoked device must not look like an unknown one: the phone pairs again either way, but the reason differs')

    // Expired: past the device TTL.
    delete record.revokedAt
    record.expiresAt = Date.now() - 1
    const expired = await renew(paired.body.deviceToken)
    assert.equal(expired.status, 401)
    assert.equal((await expired.json()).error, 'DEVICE_EXPIRED')
  } finally {
    await harness.close()
  }
})

test('pairing failures use the contract codes and never DEVICE_LIMIT', async () => {
  const harness = await startAccess()
  try {
    const closed = await fetch(`${harness.base}/ios/auth/pair`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ token: 'anything', label: 'iPhone' }),
    })
    assert.equal(closed.status, 403)
    assert.equal((await closed.json()).error, 'PAIRING_CLOSED')

    const { token } = harness.app.pairing.open()
    const invalid = await fetch(`${harness.base}/ios/auth/pair`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ token: `${token}-wrong`, label: 'iPhone' }),
    })
    assert.equal(invalid.status, 403)
    assert.equal((await invalid.json()).error, 'PAIRING_INVALID')

    const ok = await fetch(`${harness.base}/ios/auth/pair`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ token, label: 'iPhone', platform: 'ios', clientVersion: '1.0' }),
    })
    assert.equal(ok.status, 200)
    const body = await ok.json()
    assert.equal(JSON.stringify(body).includes('DEVICE_LIMIT'), false)
  } finally {
    await harness.close()
  }
})

test('pairing attempts are rate limited per source with 429 RATE_LIMITED', async () => {
  const harness = await startAccess({ maxPairingAttempts: 2 })
  try {
    const attempt = () => fetch(`${harness.base}/ios/auth/pair`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ token: 'wrong', label: 'iPhone' }),
    })
    assert.equal((await attempt()).status, 403)
    assert.equal((await attempt()).status, 403)
    const limited = await attempt()
    assert.equal(limited.status, 429)
    assert.equal((await limited.json()).error, 'RATE_LIMITED')
    assert.ok(Number(limited.headers.get('retry-after')) > 0)
  } finally {
    await harness.close()
  }
})
