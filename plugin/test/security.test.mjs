/**
 * Regression tests for the two ways the access layer handed out more than it
 * should: the management API reachable by a paired device, and a revoked device
 * that came back after a restart.
 */

import assert from 'node:assert/strict'
import { mkdtemp } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'

import { DeviceStore } from '../lib/devices.js'
import { startAccess } from './harness.mjs'

const quiet = { warn: () => {} }

test('a paired device cannot reach the management API through the listener', async () => {
  const access = await startAccess()
  try {
    const paired = await access.pairDevice()
    assert.equal(paired.status, 200)
    const headers = {
      authorization: `Bearer ${paired.body.sessionToken}`,
      'x-device-id': paired.body.deviceId,
    }
    const devicesBefore = access.app.store.count
    // The management API is gated on "loopback peer + owner principal", and the proxy
    // puts the plugin's owner Cookie on whatever it forwards — so a forwarded
    // management request passed both gates. A phone could open a pairing token, list
    // or revoke every device, or rebind the listener.
    for (const [method, path] of [
      ['GET', '/api/ios-access/devices'],
      ['POST', '/api/ios-access/devices/reset'],
      ['POST', '/api/ios-access/pairing/open'],
      ['POST', '/api/ios-access/network/select'],
    ]) {
      const response = await fetch(`${access.base}${path}`, {
        method,
        headers,
        ...(method === 'POST' ? { body: '{}' } : {}),
      })
      const body = await response.json()
      assert.equal(response.status, 404, `${method} ${path} must not be proxied`)
      assert.equal(body.error, 'NOT_FOUND')
    }
    assert.equal(access.app.store.count, devicesBefore, 'no management action ran')
  } finally {
    await access.close()
  }
})

test('a revoked device is not resurrected by a later touch', async () => {
  const dir = join(await mkdtemp(join(tmpdir(), 'ios-devices-')), 'devices')
  const store = new DeviceStore({ dir, maxDevices: null, deviceTtlMs: 60_000, logger: quiet })
  await store.open()
  const { record } = await store.create({ label: 'phone', platform: 'ios', clientVersion: '1.0' })
  assert.equal(await store.revoke(record.id), true)
  // A `touch` from a request that was already in flight used to rename its file back
  // into place after the unlink, so the device was usable again on the next start.
  await store.touch(record.id, '192.0.2.7')
  const reopened = new DeviceStore({ dir, maxDevices: null, deviceTtlMs: 60_000, logger: quiet })
  await reopened.open()
  assert.equal(reopened.count, 0, 'a revoked device must stay revoked across a restart')
})
