// SPDX-FileCopyrightText: 2026 CikeSeven
// SPDX-License-Identifier: AGPL-3.0-or-later
//
// Session tokens are the one credential the app renews on its own, so the table's
// eviction policy decides whether one busy phone can push another device out.

import assert from 'node:assert/strict'
import { test } from 'node:test'

import { SessionRegistry } from '../lib/sessions.js'

test('a renewing client cannot evict another device', () => {
  const registry = new SessionRegistry({ ttlMs: 60_000, maxSessions: 4 })
  const phone = registry.issue('device-a')
  const tablet = registry.issue('device-b')

  // Renewing used to append a new entry every time. Fifty reconnects from one phone
  // therefore filled the table and evicted the oldest session — the tablet's — which
  // then reconnected and renewed in a loop of its own.
  for (let index = 0; index < 50; index += 1) registry.issue('device-a')

  assert.equal(registry.sessions.size, 2, 'one live session per device')
  assert.equal(registry.get(phone.token), undefined, 'the renewing device keeps only its newest session')
  assert.ok(registry.get(tablet.token), 'the other device still holds its session')
})

test('an expired session is refused and forgotten', () => {
  let now = 1_000
  const registry = new SessionRegistry({ ttlMs: 1_000, maxSessions: 8, now: () => now })
  const issued = registry.issue('device-a')

  assert.ok(registry.get(issued.token))
  now += 1_001
  assert.equal(registry.get(issued.token), undefined)
  assert.equal(registry.sessions.size, 0)
})
