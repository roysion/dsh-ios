// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// `writeFileAtomic` is the one write every durable record goes through (device
// registry, network settings). Its Windows behaviour is the difference between
// "pairing works" and "every pairing returns 500" — see issue #1 — so it gets a
// dedicated test.

import assert from 'node:assert/strict'
import { mkdtemp, readFile, readdir, rm, stat } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'

import { writeFileAtomic } from '../lib/util.js'

/** A temporary directory that is removed when the test ends. */
async function workspace(t) {
  const directory = await mkdtemp(join(tmpdir(), 'dsh-util-'))
  t.after(() => rm(directory, { recursive: true, force: true }))
  return directory
}

test('writeFileAtomic replaces the destination and leaves no temporary file', async (t) => {
  const directory = await workspace(t)
  const file = join(directory, 'device.json')

  await writeFileAtomic(file, '{"a":1}\n')
  await writeFileAtomic(file, '{"a":2}\n')

  assert.equal(await readFile(file, 'utf8'), '{"a":2}\n')
  assert.deepEqual(await readdir(directory), ['device.json'])
})

test('writeFileAtomic survives a platform that cannot fsync a directory', async (t) => {
  // Windows answers `EPERM: operation not permitted, fsync` for a directory
  // handle. That error used to escape *after* the rename, which turned every
  // pairing on Windows into a 500 INTERNAL with a written device record and no
  // token handed to the phone.
  const directory = await workspace(t)
  const file = join(directory, 'device.json')

  await writeFileAtomic(file, '{"b":1}\n', {
    syncDirectory: async () => {
      const error = new Error('EPERM: operation not permitted, fsync')
      error.code = 'EPERM'
      throw error
    },
  })

  assert.equal(await readFile(file, 'utf8'), '{"b":1}\n')
  assert.deepEqual(await readdir(directory), ['device.json'])
})

test('writeFileAtomic creates a 0700 directory and a 0600 file', { skip: process.platform === 'win32' }, async (t) => {
  const directory = await workspace(t)
  const nested = join(directory, 'ios-access', 'devices')
  const file = join(nested, 'device.json')

  await writeFileAtomic(file, '{}\n')

  assert.equal((await stat(nested)).mode & 0o777, 0o700)
  assert.equal((await stat(file)).mode & 0o777, 0o600)
})
