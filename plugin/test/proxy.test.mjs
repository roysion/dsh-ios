import assert from 'node:assert/strict'
import { connect } from 'node:net'
import { test } from 'node:test'

import {
  UPGRADE_PATH, authenticate, filterRequestHeaders, filterResponseHeaders, isAllowedUpgrade,
} from '../lib/proxy.js'
import { startAccess } from './harness.mjs'

test('the upgrade allowlist contains exactly one path', () => {
  assert.equal(UPGRADE_PATH, '/api/remote.mux')
  assert.equal(isAllowedUpgrade('/api/remote.mux'), true)
  assert.equal(isAllowedUpgrade('/api/remote.mux/'), false)
  assert.equal(isAllowedUpgrade('/api/other.mux'), false)
  assert.equal(isAllowedUpgrade('/dsh-go/socket'), false)
  assert.equal(isAllowedUpgrade('/api/mobile-access'), false)
})

test('app credentials are stripped and the owner cookie injected', () => {
  const headers = filterRequestHeaders({
    authorization: 'Bearer device-session',
    'x-device-id': 'abc',
    cookie: 'some-browser-cookie=1',
    host: '127.0.0.1:3445',
    connection: 'keep-alive',
    upgrade: 'h2c',
    'content-type': 'application/json',
    accept: 'application/json',
    range: 'bytes=0-10',
    'x-custom': 'kept',
  }, 'dsh-auth-x=owner')
  assert.equal(headers.authorization, undefined)
  assert.equal(headers['x-device-id'], undefined)
  assert.equal(headers.cookie, 'dsh-auth-x=owner')
  assert.equal(headers.host, undefined)
  assert.equal(headers.connection, undefined)
  assert.equal(headers.upgrade, undefined)
  assert.equal(headers['content-type'], 'application/json')
  assert.equal(headers.accept, 'application/json')
  assert.equal(headers.range, 'bytes=0-10')
  assert.equal(headers['x-custom'], 'kept')
})

test('response headers keep end-to-end fields and drop connection ones', () => {
  const headers = filterResponseHeaders({
    'content-type': 'application/json',
    'content-length': '12',
    'content-range': 'bytes 0-11/12',
    connection: 'keep-alive',
    'transfer-encoding': 'chunked',
    'keep-alive': 'timeout=5',
    'x-upstream': 'echo',
  })
  assert.deepEqual(headers, {
    'content-type': 'application/json',
    'content-length': '12',
    'content-range': 'bytes 0-11/12',
    'x-upstream': 'echo',
  })
})

test('authenticate requires both headers, a live session and a usable device', async () => {
  const harness = await startAccess()
  try {
    const app = harness.app
    assert.throws(() => authenticate(app, {}), error => error.status === 401 && error.code === 'UNAUTHENTICATED')
    assert.throws(
      () => authenticate(app, { authorization: 'Bearer token-only' }),
      error => error.code === 'UNAUTHENTICATED',
    )

    const paired = await harness.pairDevice()
    const headers = {
      authorization: `Bearer ${paired.body.sessionToken}`,
      'x-device-id': paired.body.deviceId,
    }
    assert.equal(authenticate(app, headers).deviceId, paired.body.deviceId)

    assert.throws(
      () => authenticate(app, { ...headers, 'x-device-id': 'f'.repeat(32) }),
      error => error.code === 'UNAUTHENTICATED',
    )
    assert.throws(
      () => authenticate(app, { ...headers, authorization: 'Bearer unknown-session' }),
      error => error.code === 'UNAUTHENTICATED',
    )
    app.sessions.endDevice(paired.body.deviceId)
    assert.throws(() => authenticate(app, headers), error => error.code === 'UNAUTHENTICATED')
  } finally {
    await harness.close()
  }
})

test('a request without app credentials is refused before it reaches DSH', async () => {
  const harness = await startAccess()
  try {
    const response = await fetch(`${harness.base}/api/ping`)
    assert.equal(response.status, 401)
    assert.equal((await response.json()).error, 'UNAUTHENTICATED')
    assert.equal(harness.fake.requests.length, 0, 'nothing was forwarded')
  } finally {
    await harness.close()
  }
})

test('an authenticated request is proxied with the owner cookie and no app headers', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    const response = await fetch(`${harness.base}/api/ping`, {
      headers: {
        authorization: `Bearer ${paired.body.sessionToken}`,
        'x-device-id': paired.body.deviceId,
      },
    })
    assert.equal(response.status, 200)
    const body = await response.json()
    assert.equal(body.cookie, 'dsh-auth-test=cookie-value')
    const forwarded = harness.fake.requests.find(entry => entry.path === '/api/ping')
    assert.equal(forwarded.headers.authorization, undefined)
    assert.equal(forwarded.headers['x-device-id'], undefined)
    assert.equal(forwarded.headers.cookie, 'dsh-auth-test=cookie-value')
    assert.equal(harness.app.store.get(paired.body.deviceId).lastSeenAt > 0, true)
  } finally {
    await harness.close()
  }
})

test('a request body is forwarded unchanged', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    const response = await fetch(`${harness.base}/api/echo`, {
      method: 'POST',
      headers: {
        authorization: `Bearer ${paired.body.sessionToken}`,
        'x-device-id': paired.body.deviceId,
        'content-type': 'application/json',
      },
      body: JSON.stringify({ hello: 'world' }),
    })
    assert.equal(response.status, 200)
    const body = await response.json()
    assert.equal(body.bytes, Buffer.byteLength(JSON.stringify({ hello: 'world' })))
    assert.equal(body.authorization, null)
    assert.equal(body.deviceId, null)
  } finally {
    await harness.close()
  }
})

test('the owner cookie is exchanged once and renewed after invalidation', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    const headers = {
      authorization: `Bearer ${paired.body.sessionToken}`,
      'x-device-id': paired.body.deviceId,
    }
    await fetch(`${harness.base}/api/ping`, { headers })
    await fetch(`${harness.base}/api/ping`, { headers })
    const connects = () => harness.fake.requests.filter(entry => entry.path.startsWith('/connect')).length
    assert.equal(connects(), 1, 'the cookie is cached')

    harness.app.upstream.invalidate()
    await fetch(`${harness.base}/api/ping`, { headers })
    assert.equal(connects(), 2, 'a rejected cookie is exchanged again')
  } finally {
    await harness.close()
  }
})

test('without a published launch token the proxy fails closed with UNAUTHENTICATED', async () => {
  const harness = await startAccess({}, { publishToken: false })
  try {
    const paired = await harness.pairDevice()
    const response = await fetch(`${harness.base}/api/ping`, {
      headers: {
        authorization: `Bearer ${paired.body.sessionToken}`,
        'x-device-id': paired.body.deviceId,
      },
    })
    assert.equal(response.status, 503)
    assert.equal((await response.json()).error, 'UNAUTHENTICATED')
  } finally {
    await harness.close()
  }
})

/**
 * Send one raw upgrade request and read the response head.
 * @param {string} base - listener origin.
 * @param {object} options - request facts.
 * @returns {Promise<{status: number, socket: import('node:net').Socket, head: string, rest: Buffer}>} the response head and the socket.
 */
function upgrade(base, { path, headers = {} }) {
  const { hostname, port } = new URL(base)
  return new Promise((resolve, reject) => {
    const socket = connect(Number(port), hostname, () => {
      const lines = [
        `GET ${path} HTTP/1.1`,
        `Host: ${hostname}:${String(port)}`,
        'Upgrade: websocket',
        'Connection: Upgrade',
        'Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==',
        'Sec-WebSocket-Version: 13',
        ...Object.entries(headers).map(([name, value]) => `${name}: ${value}`),
        '',
        '',
      ]
      socket.write(lines.join('\r\n'))
    })
    let buffer = Buffer.alloc(0)
    const onData = (chunk) => {
      buffer = Buffer.concat([buffer, chunk])
      const end = buffer.indexOf('\r\n\r\n')
      if (end === -1) return
      socket.off('data', onData)
      resolve({
        status: Number(buffer.subarray(0, end).toString().split(' ')[1]),
        socket,
        head: buffer.subarray(0, end).toString('utf8'),
        rest: buffer.subarray(end + 4),
      })
    }
    socket.on('data', onData)
    socket.once('error', reject)
  })
}

test('only /api/remote.mux may be upgraded; other upgrade paths answer 403', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    const headers = {
      Authorization: `Bearer ${paired.body.sessionToken}`,
      'X-Device-Id': paired.body.deviceId,
    }
    const refused = await upgrade(harness.base, { path: '/api/other.mux', headers })
    assert.equal(refused.status, 403)
    refused.socket.destroy()

    const unauthenticated = await upgrade(harness.base, { path: '/api/remote.mux' })
    assert.equal(unauthenticated.status, 401)
    unauthenticated.socket.destroy()
  } finally {
    await harness.close()
  }
})

test('an allowed upgrade is relayed as raw bytes', async () => {
  const harness = await startAccess()
  try {
    const paired = await harness.pairDevice()
    const { status, socket, head, rest } = await upgrade(harness.base, {
      path: '/api/remote.mux',
      headers: {
        Authorization: `Bearer ${paired.body.sessionToken}`,
        'X-Device-Id': paired.body.deviceId,
      },
    })
    assert.equal(status, 101)
    assert.match(head, /Sec-WebSocket-Accept: fake-accept/u)
    assert.equal(rest.length, 0)
    // The fake upstream echoes every byte: a frame pass-through, no re-encode.
    const echoed = new Promise((resolve, reject) => {
      socket.once('data', chunk => resolve(chunk))
      socket.once('error', reject)
    })
    socket.write('raw-frame-bytes')
    assert.equal((await echoed).toString('utf8'), 'raw-frame-bytes')
    socket.destroy()
  } finally {
    await harness.close()
  }
})
