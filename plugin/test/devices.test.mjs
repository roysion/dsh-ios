import assert from 'node:assert/strict'
import { mkdtemp, readFile, readdir, stat, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'

import { DeviceStore } from '../lib/devices.js'

const quiet = { warn: () => {} }

/**
 * @param {object} [options] - store options.
 * @returns {Promise<{store: DeviceStore, dir: string}>} an opened store in a fresh directory.
 */
async function storeWith({ maxDevices = null, deviceTtlMs = 60_000 } = {}) {
  const dir = join(await mkdtemp(join(tmpdir(), 'ios-devices-')), 'devices')
  const store = new DeviceStore({ dir, maxDevices, deviceTtlMs, logger: quiet })
  await store.open()
  return { store, dir }
}

test('an unlimited registry stores every device and reloads all of them', async () => {
  const { store, dir } = await storeWith({ maxDevices: null })
  for (let index = 0; index < 250; index += 1) {
    await store.create({ label: `iPhone ${String(index)}`, platform: 'ios', clientVersion: '1.0' })
  }
  assert.equal(store.count, 250)
  assert.equal((await readdir(dir)).filter(name => name.endsWith('.json')).length, 250)

  const reopened = new DeviceStore({ dir, maxDevices: null, deviceTtlMs: 60_000, logger: quiet })
  await reopened.open()
  assert.equal(reopened.count, 250, 'no count validation on boot')
})

test('an operator-named cap answers DEVICE_CAPACITY, never DEVICE_LIMIT', async () => {
  const { store } = await storeWith({ maxDevices: 2 })
  await store.create({ label: 'a', platform: 'ios', clientVersion: '1' })
  await store.create({ label: 'b', platform: 'ios', clientVersion: '1' })
  await assert.rejects(
    store.create({ label: 'c', platform: 'ios', clientVersion: '1' }),
    (error) => error.status === 409 && error.code === 'DEVICE_CAPACITY',
  )
})

test('a device file is written atomically with mode 0600 and no temporary left behind', async () => {
  const { store, dir } = await storeWith()
  const { record } = await store.create({ label: 'iPhone', platform: 'ios', clientVersion: '1.0' })
  const file = join(dir, `${record.id}.json`)
  const mode = (await stat(file)).mode & 0o777
  assert.equal(mode, 0o600)
  const parsed = JSON.parse(await readFile(file, 'utf8'))
  assert.equal(parsed.id, record.id)
  assert.deepEqual(Object.keys(parsed).sort(), [
    'clientVersion', 'createdAt', 'expiresAt', 'id', 'label', 'lastSeenAt', 'platform', 'tokenHash',
  ])
  assert.equal((await readdir(dir)).filter(name => name.startsWith('.') && name.includes('.tmp-')).length, 0)
})

test('only the digest of the device token is stored', async () => {
  const { store, dir } = await storeWith()
  const { record, token } = await store.create({ label: 'iPhone', platform: 'ios', clientVersion: '1.0' })
  const text = await readFile(join(dir, `${record.id}.json`), 'utf8')
  assert.equal(text.includes(token), false, 'plaintext token never reaches the disk')
  assert.match(record.tokenHash, /^[0-9a-f]{64}$/u)
  assert.equal(record.id.length, 32)
  assert.equal(token.length, 43)
})

test('a corrupt device file is quarantined and skipped', async () => {
  const { store, dir } = await storeWith()
  await store.create({ label: 'good', platform: 'ios', clientVersion: '1.0' })
  await writeFile(join(dir, 'broken.json'), '{ not json', { mode: 0o600 })
  await writeFile(join(dir, 'wrongshape.json'), JSON.stringify({ id: 'nope' }), { mode: 0o600 })

  const reopened = new DeviceStore({ dir, maxDevices: null, deviceTtlMs: 60_000, logger: quiet })
  await reopened.open()
  assert.equal(reopened.count, 1)
  const names = await readdir(dir)
  assert.equal(names.filter(name => name.includes('.corrupt-')).length, 2)
  assert.equal(names.includes('broken.json'), false)
})

test('verify, findByToken, revoke and expiry follow the stored record', async () => {
  const { store } = await storeWith({ deviceTtlMs: 60_000 })
  const { record, token } = await store.create({ label: 'iPhone', platform: 'ios', clientVersion: '1.0' })
  assert.equal(store.verify(record.id, token)?.id, record.id)
  assert.equal(store.verify(record.id, `${token}x`), undefined)
  assert.equal(store.verify('0'.repeat(32), token), undefined)
  assert.equal(store.findByToken(token)?.id, record.id)
  assert.equal(store.findByToken('nope'), undefined)

  assert.equal(await store.revoke(record.id), true)
  assert.equal(store.count, 0)
  assert.equal(await store.revoke(record.id), false)
})

test('an expired device is not usable', async () => {
  const { store } = await storeWith({ deviceTtlMs: 1_000 })
  const { record, token } = await store.create({ label: 'iPhone', platform: 'ios', clientVersion: '1.0' })
  record.expiresAt = Date.now() - 1
  assert.equal(store.verify(record.id, token), undefined)
  assert.equal(store.findByToken(token), undefined)
  assert.equal(store.list()[0].id, record.id, 'the row is still listed for the operator')
})

test('lastSeenAt is refreshed in memory and persisted at most every 10 s', async () => {
  const { store, dir } = await storeWith()
  const { record } = await store.create({ label: 'iPhone', platform: 'ios', clientVersion: '1.0' })
  const file = join(dir, `${record.id}.json`)
  const before = JSON.parse(await readFile(file, 'utf8')).lastSeenAt
  await new Promise(resolve => setTimeout(resolve, 5))
  await store.touch(record.id, '192.168.1.20')
  assert.ok(store.get(record.id).lastSeenAt >= before)
  const persisted = JSON.parse(await readFile(file, 'utf8'))
  assert.equal(persisted.lastSeenAt, before, 'inside the throttle window nothing is written')
  assert.equal(store.get(record.id).address, '192.168.1.20')
})

test('reset removes every device file and reports the count', async () => {
  const { store, dir } = await storeWith()
  await store.create({ label: 'a', platform: 'ios', clientVersion: '1' })
  await store.create({ label: 'b', platform: 'ios', clientVersion: '1' })
  assert.equal(await store.reset(), 2)
  assert.equal(store.count, 0)
  assert.deepEqual((await readdir(dir)).filter(name => name.endsWith('.json')), [])
})
