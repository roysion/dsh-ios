#!/usr/bin/env node
/**
 * End-to-end probe for the dsh-ios-access plugin against a REAL DSH instance.
 *
 * It exercises exactly the path the SwiftUI client uses:
 *
 *   1. `GET /connect?token=…&interactions=answer` on DSH      → owner API Cookie
 *   2. `POST /api/ios-access/pairing/open`                    → one-shot token + QR
 *   3. `POST /ios/auth/pair` on the plugin listener           → device + session token
 *   4. `POST /api/<ns>/<method>` through the plugin proxy     → envelope round trip
 *   5. `WS /api/remote.mux` through the plugin proxy          → `$events` ready frame
 *
 * It also pairs several devices in a row to prove the ledger has no cap, and it
 * prints the concrete frame shapes so the Swift decoders can be checked against
 * what the host really sends.
 *
 * Usage:
 *   node tools/probe-client.mjs --url 'http://127.0.0.1:3080/?token=…' [--listener 3445] [--devices 8]
 *
 * Exit code 0 means every step held.
 */
import http from 'node:http'
import { randomUUID, randomBytes } from 'node:crypto'

const args = new Map()
for (let i = 2; i < process.argv.length; i += 2) {
  const key = process.argv[i]?.replace(/^--/, '')
  if (key) args.set(key, process.argv[i + 1])
}
const entryUrl = args.get('url')
if (!entryUrl) {
  console.error("usage: node tools/probe-client.mjs --url 'http://host:port/?token=…'")
  process.exit(2)
}
const entry = new URL(entryUrl)
const launchToken = entry.searchParams.get('token')
const listenerPort = Number(args.get('listener') ?? 3445)
const deviceCount = Number(args.get('devices') ?? 8)
const failures = []
const notes = []

function check(condition, label, detail) {
  if (condition) console.log(`  ok    ${label}`)
  else {
    console.log(`  FAIL  ${label}${detail === undefined ? '' : ` — ${detail}`}`)
    failures.push(label)
  }
}

function request(url, { method = 'GET', headers = {}, body } = {}) {
  return new Promise((resolve, reject) => {
    const target = new URL(url)
    const payload = body === undefined ? undefined : Buffer.from(JSON.stringify(body))
    const requestHeaders = { ...headers }
    if (payload) {
      requestHeaders['content-type'] = 'application/json'
      requestHeaders['content-length'] = String(payload.length)
    }
    const call = http.request({
      hostname: target.hostname,
      port: target.port,
      path: `${target.pathname}${target.search}`,
      method,
      headers: requestHeaders,
    }, (response) => {
      const chunks = []
      response.on('data', (chunk) => chunks.push(chunk))
      response.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8')
        let json
        try { json = JSON.parse(text) } catch { json = undefined }
        resolve({ status: response.statusCode, headers: response.headers, text, json })
      })
    })
    call.on('error', reject)
    if (payload) call.write(payload)
    call.end()
  })
}

/** Minimal RFC 6455 client: text frames only, client-side masking, ping answered. */
function connectWebSocket(url, headers = {}) {
  return new Promise((resolve, reject) => {
    const target = new URL(url)
    const key = randomBytes(16).toString('base64')
    const call = http.request({
      hostname: target.hostname,
      port: target.port,
      path: `${target.pathname}${target.search}`,
      method: 'GET',
      headers: {
        ...headers,
        Connection: 'Upgrade',
        Upgrade: 'websocket',
        'Sec-WebSocket-Key': key,
        'Sec-WebSocket-Version': '13',
      },
    })
    const handlers = new Set()
    const pending = []
    let socket
    const emit = (value) => {
      if (handlers.size === 0) { pending.push(value); return }
      for (const handler of handlers) handler(value)
    }
    call.on('upgrade', (response, upgraded) => {
      socket = upgraded
      let buffer = Buffer.alloc(0)
      socket.on('data', (chunk) => {
        buffer = Buffer.concat([buffer, chunk])
        for (;;) {
          if (buffer.length < 2) return
          const first = buffer[0]
          const second = buffer[1]
          const opcode = first & 0x0f
          const masked = (second & 0x80) !== 0
          let length = second & 0x7f
          let offset = 2
          if (length === 126) {
            if (buffer.length < 4) return
            length = buffer.readUInt16BE(2)
            offset = 4
          } else if (length === 127) {
            if (buffer.length < 10) return
            length = Number(buffer.readBigUInt64BE(2))
            offset = 10
          }
          const maskOffset = offset
          if (masked) offset += 4
          if (buffer.length < offset + length) return
          let data = buffer.subarray(offset, offset + length)
          if (masked) {
            const mask = buffer.subarray(maskOffset, maskOffset + 4)
            data = Buffer.from(data.map((byte, index) => byte ^ mask[index % 4]))
          }
          buffer = buffer.subarray(offset + length)
          if (opcode === 0x1) {
            const text = data.toString('utf8')
            let value
            try { value = JSON.parse(text) } catch { value = text }
            emit(value)
          } else if (opcode === 0x8) {
            socket.end()
          } else if (opcode === 0x9) {
            sendFrame(socket, 0xa, data)
          }
        }
      })
      socket.on('error', (error) => reject(error))
      resolve({
        send(value) { sendFrame(socket, 0x1, Buffer.from(JSON.stringify(value))) },
        onMessage(handler) {
          handlers.add(handler)
          while (pending.length) handler(pending.shift())
          return () => handlers.delete(handler)
        },
        close() { try { socket?.destroy() } catch { /* already gone */ } },
      })
    })
    call.on('response', (response) => reject(new Error(`upgrade refused: HTTP ${response.statusCode}`)))
    call.on('error', reject)
    call.end()
  })
}

function sendFrame(socket, opcode, payload) {
  const mask = randomBytes(4)
  const masked = Buffer.from(payload.map((byte, index) => byte ^ mask[index % 4]))
  let header
  if (masked.length < 126) {
    header = Buffer.from([0x80 | opcode, 0x80 | masked.length])
  } else if (masked.length < 65536) {
    header = Buffer.alloc(4)
    header[0] = 0x80 | opcode
    header[1] = 0x80 | 126
    header.writeUInt16BE(masked.length, 2)
  } else {
    header = Buffer.alloc(10)
    header[0] = 0x80 | opcode
    header[1] = 0x80 | 127
    header.writeBigUInt64BE(BigInt(masked.length), 2)
  }
  socket.write(Buffer.concat([header, mask, masked]))
}

async function ownerCookie() {
  const connectUrl = `${entry.origin}/connect?token=${encodeURIComponent(launchToken)}&interactions=answer`
  const response = await request(connectUrl, { headers: { accept: 'text/html' } })
  const raw = response.headers['set-cookie'] ?? []
  const cookie = raw.map((line) => line.split(';')[0]).join('; ')
  check(response.status === 302 || response.status === 200, 'GET /connect exchanges the launch token',
    `HTTP ${response.status}`)
  check(cookie.length > 0, 'the exchange sets an owner Cookie', cookie.length === 0 ? 'no Set-Cookie' : undefined)
  return cookie
}

async function main() {
  console.log(`probe against ${entry.origin} (plugin listener :${listenerPort})`)
  const cookie = await ownerCookie()

  // 2. pairing window
  const opened = await request(`${entry.origin}/api/ios-access/pairing/open`, {
    method: 'POST',
    headers: { cookie, 'content-type': 'application/json' },
    body: { ttlMs: 300000 },
  })
  const pairing = opened.json
  check(opened.status === 200 && typeof pairing?.token === 'string', 'pairing/open returns a one-shot token',
    `HTTP ${opened.status}`)
  check(typeof pairing?.qrSvg === 'string' && pairing.qrSvg.startsWith('<svg'), 'pairing/open returns inline QR SVG')
  check(typeof pairing?.pairUrl === 'string' && pairing.pairUrl.startsWith('dshios://pair?'),
    'pairUrl carries the dshios scheme', pairing?.pairUrl)
  notes.push(`pairUrl length ${pairing?.pairUrl?.length ?? 0}`)

  // 3. pair several devices through the listener to prove the ledger has no cap.
  // Start from an empty ledger so the counts below are exact.
  const reset = await request(`${entry.origin}/api/ios-access/devices/reset`, {
    method: 'POST',
    headers: { cookie, 'content-type': 'application/json' },
    body: { confirm: true },
  })
  check(reset.status === 200, 'management reset clears the ledger', `HTTP ${reset.status}`)

  const listener = `http://127.0.0.1:${listenerPort}`
  const health = await request(`${listener}/ios/health`)
  check(health.status === 200 && health.json?.protocol === '1', 'listener /ios/health answers',
    `HTTP ${health.status}`)

  const credentials = []
  const pairOnce = async (token, index) => {
    let response = await request(`${listener}/ios/auth/pair`, {
      method: 'POST',
      body: { token, label: `probe-${index + 1}`, platform: 'ios', clientVersion: 'probe' },
    })
    // The listener limits pairing to eight attempts per minute per source; a
    // probe that pairs more devices waits out the window instead of failing.
    if (response.status === 429) {
      const seconds = Number(/(\d+)\s*s/u.exec(response.text)?.[1] ?? 15)
      console.log(`  wait  pairing rate limited, sleeping ${seconds + 1}s`)
      await new Promise((resolve) => setTimeout(resolve, (seconds + 1) * 1000))
      response = await request(`${listener}/ios/auth/pair`, {
        method: 'POST',
        body: { token, label: `probe-${index + 1}`, platform: 'ios', clientVersion: 'probe' },
      })
    }
    return response
  }
  for (let index = 0; index < deviceCount; index += 1) {
    const paired = await pairOnce(pairing.token, index)
    if (paired.status !== 200 || typeof paired.json?.sessionToken !== 'string') {
      check(false, `pair device ${index + 1}`, `HTTP ${paired.status} ${paired.text.slice(0, 160)}`)
      break
    }
    credentials.push(paired.json)
    // one-shot token: reopen the window for every device after the first
    if (index === 0 && deviceCount > 1) {
      pairing.token = (await request(`${entry.origin}/api/ios-access/pairing/open`, {
        method: 'POST', headers: { cookie, 'content-type': 'application/json' }, body: { ttlMs: 300000 },
      })).json.token
    }
    if (index > 0 && index < deviceCount - 1) {
      pairing.token = (await request(`${entry.origin}/api/ios-access/pairing/open`, {
        method: 'POST', headers: { cookie, 'content-type': 'application/json' }, body: { ttlMs: 300000 },
      })).json.token
    }
  }
  check(credentials.length === deviceCount, `paired ${deviceCount} devices without a cap`,
    `paired ${credentials.length}`)

  const listing = await request(`${entry.origin}/api/ios-access/devices`, { headers: { cookie } })
  check(listing.json?.count === deviceCount, 'management listing reports every device',
    `count=${listing.json?.count}`)
  check(listing.json?.devices?.every((device) => device.tokenHash === undefined),
    'the listing never exposes token digests')

  const auth = credentials[0]
  if (auth === undefined) {
    check(false, 'at least one device paired, so the proxy can be exercised')
    process.exitCode = 1
    return
  }
  const bearer = { authorization: `Bearer ${auth.sessionToken}`, 'x-device-id': auth.deviceId }

  // 4. unary call through the reverse proxy
  const rpcId = randomUUID()
  const call = await request(`${listener}/api/session/list`, {
    method: 'POST',
    headers: bearer,
    body: { type: 'client-request', rpcId, method: 'session/list', payload: { args: { _request: {} } } },
  })
  check(call.status === 200, 'proxy forwards POST /api/session/list', `HTTP ${call.status} ${call.text.slice(0, 160)}`)
  const envelope = call.json
  check(envelope?.type === 'server-response' && envelope?.rpcId === rpcId,
    'the response is a server-response for the same rpcId', JSON.stringify(envelope)?.slice(0, 200))
  check(envelope?.result?.ok === true, 'session/list answers ok', JSON.stringify(envelope?.result)?.slice(0, 200))
  const value = envelope?.result?.value
  notes.push(`session/list value shape: ${Array.isArray(value) ? `array(${value.length})` : typeof value}`)

  // a missing method must surface as a capability error, not a crash
  const missing = await request(`${listener}/api/probe/definitelyMissing`, {
    method: 'POST',
    headers: bearer,
    body: { type: 'client-request', rpcId: randomUUID(), method: 'probe/definitelyMissing', payload: { args: {} } },
  })
  check(missing.status === 404,
    'an unknown method is refused as HTTP 404 (not an ok:false envelope)',
    `HTTP ${missing.status} ${missing.text.slice(0, 160)}`)

  // 4b. a unary method that takes no descriptor argument, over HTTP
  const catalog = await request(`${listener}/api/models/catalog`, {
    method: 'POST',
    headers: bearer,
    body: { type: 'client-request', rpcId: randomUUID(), method: 'models/catalog', payload: { args: {} } },
  })
  check(catalog.status === 200 && catalog.json?.result?.ok === true,
    'models/catalog answers over HTTP (unary methods never use the mux)',
    `HTTP ${catalog.status} ${catalog.text.slice(0, 160)}`)
  const catalogValue = catalog.json?.result?.value
  notes.push(`models/catalog value keys: ${catalogValue !== null && typeof catalogValue === 'object' ? Object.keys(catalogValue).join(',') : typeof catalogValue}`)
  const sessionsValue = value
  notes.push(`session/list value keys: ${sessionsValue !== null && typeof sessionsValue === 'object' ? Object.keys(sessionsValue).join(',') : typeof sessionsValue}`)

  // 5. mux + $events through the proxy
  const socket = await connectWebSocket(`ws://127.0.0.1:${listenerPort}/api/remote.mux`, bearer)
  const ready = await new Promise((resolve) => {
    const timer = setTimeout(() => resolve(undefined), 12000)
    socket.onMessage((frame) => {
      const item = frame?.value ?? frame?.item ?? frame
      if (item?.type === 'ready') { clearTimeout(timer); resolve(item) }
    })
    socket.send({ type: 'open', streamId: 'events', endpoint: '$events', payload: { args: {} } })
  })
  check(ready !== undefined, 'the $events stream reaches ready through the proxied WebSocket',
    ready === undefined ? 'no ready frame in 12 s' : undefined)
  if (ready) {
    check(typeof ready.clientId === 'string' && ready.clientId.length > 0, 'ready carries a clientId',
      JSON.stringify(ready).slice(0, 200))
    notes.push(`ready frame keys: ${Object.keys(ready).join(',')}`)
  }

  // one RPC over the mux, to see the stream item shape the Swift client decodes
  const streamed = await new Promise((resolve) => {
    const timer = setTimeout(() => resolve([]), 12000)
    const items = []
    socket.onMessage((frame) => {
      if (frame?.streamId !== 'probe') return
      items.push(frame)
      if (frame.type === 'end' || frame.type === 'error') { clearTimeout(timer); resolve(items) }
    })
    socket.send({
      type: 'open', streamId: 'probe', endpoint: 'workspace/follow', payload: { args: {} },
    })
  })
  // A follow stream may legitimately stay silent until something changes, so the
  // contract here is "the mux accepted the open and did not refuse it".
  check(streamed.every((frame) => frame.type !== 'error'),
    'a streaming endpoint opens over the mux without an error frame',
    JSON.stringify(streamed).slice(0, 200))
  if (streamed.length > 0) {
    notes.push(`mux item keys: ${Object.keys(streamed[0]).join(',')}`)
    const firstValue = streamed.find((frame) => frame.type === 'item')?.value
    notes.push(`first item value shape: ${Array.isArray(firstValue) ? `array(${firstValue.length})` : typeof firstValue}`)
    const failure = streamed.find((frame) => frame.type === 'error')?.error
    if (failure) notes.push(`mux error frame: ${failure.code}: ${failure.message}`)
    check(failure === undefined, 'the followed stream answers without an error frame',
      failure === undefined ? undefined : `${failure.code}: ${failure.message}`)
  }
  socket.close()

  // 6. revoke one device and confirm the session dies
  const revoked = await request(`${entry.origin}/api/ios-access/devices/revoke`, {
    method: 'POST',
    headers: { cookie, 'content-type': 'application/json' },
    body: { deviceId: auth.deviceId },
  })
  check(revoked.status === 200, 'management revoke accepts a device id', `HTTP ${revoked.status}`)
  const afterRevoke = await request(`${listener}/api/session/list`, {
    method: 'POST',
    headers: bearer,
    body: { type: 'client-request', rpcId: randomUUID(), method: 'session/list', payload: { args: {} } },
  })
  check(afterRevoke.status === 401, 'a revoked device is refused by the proxy', `HTTP ${afterRevoke.status}`)

  console.log('\nnotes')
  for (const note of notes) console.log(`  · ${note}`)
  if (failures.length > 0) {
    console.log(`\n${failures.length} check(s) failed`)
    process.exitCode = 1
  } else {
    console.log('\nall checks passed')
  }
}

main().catch((error) => {
  console.error('probe failed:', error)
  process.exitCode = 1
})
