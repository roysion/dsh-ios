import assert from 'node:assert/strict'
import { test } from 'node:test'

import {
  DEFAULT_TTL, FLAGS_RESPONSE, MDNS_ADDRESS, MDNS_PORT, RECORD_TYPE, SERVICE_TYPE,
  answerFor, createPublisher, decodeMessage, decodeName, encodeMessage, encodeName,
  formatIpv6, serviceRecords,
} from '../lib/mdns.js'

const quietLogger = { info: () => {}, warn: () => {} }

/** The fixed advertisement the byte-exact vector uses. */
const ADVERTISEMENT = Object.freeze({
  service: SERVICE_TYPE,
  instance: 'dsh',
  host: 'host',
  address: '192.168.1.9',
  family: 4,
  port: 3445,
  ttl: 120,
  txt: { v: 1, iid: '0123456789abcdef', name: 'dsh' },
})

/**
 * The expected wire bytes of {@link ADVERTISEMENT}, derived by hand from RFC
 * 1035: header, PTR `_dships._tcp.local -> dsh._dships._tcp.local`, SRV
 * `dsh._dships._tcp.local -> host.local:3445`, TXT `v=1 iid=… name=dsh`,
 * A `host.local -> 192.168.1.9`, with compression disabled so every name is
 * literal. Length 212 bytes.
 */
const EXPECTED_HEX = [
  // id 0, flags QR|AA, qd 0, an 4, ns 0, ar 0
  '0000', '8400', '0000', '0004', '0000', '0000',
  // PTR record: name `_dships._tcp.local`
  '075f647368697073045f746370056c6f63616c00', '000c', '0001', '00000078', '0018',
  '03647368075f647368697073045f746370056c6f63616c00',
  // SRV record: name `dsh._dships._tcp.local`
  '03647368075f647368697073045f746370056c6f63616c00', '0021', '8001', '00000078', '0012',
  '0000', '0000', '0d75', '04686f7374056c6f63616c00',
  // TXT record: same owner name, entries `v=1`, `iid=…`, `name=dsh`
  '03647368075f647368697073045f746370056c6f63616c00', '0010', '8001', '00000078', '0022',
  '03763d31', '146969643d30313233343536373839616263646566', '086e616d653d647368',
  // A record: name `host.local`, address 192.168.1.9
  '04686f7374056c6f63616c00', '0001', '8001', '00000078', '0004', 'c0a80109',
].join('')

/**
 * A datagram-socket double: records every datagram and exposes the message
 * handler so a test can inject a query.
 * @returns {any} the fake socket.
 */
function fakeSocket() {
  const handlers = new Map()
  return {
    sent: [],
    bindings: [],
    closed: false,
    on(event, handler) {
      handlers.set(event, handler)
      return this
    },
    once(event, handler) {
      handlers.set(event, handler)
      return this
    },
    off(event) {
      handlers.delete(event)
      return this
    },
    bind(port, address, callback) {
      this.bindings.push({ port, address })
      callback?.()
      return this
    },
    addMembership(group, address) {
      this.membership = { group, address }
      return this
    },
    setMulticastTTL() { return this },
    setMulticastLoopback() { return this },
    setMulticastInterface(iface) {
      this.interface = iface
      return this
    },
    send(buffer, port, address, callback) {
      this.sent.push({ buffer: Buffer.from(buffer), port, address, interface: this.interface })
      callback?.()
      return undefined
    },
    close(callback) {
      this.closed = true
      callback?.()
    },
    emit(event, message) {
      handlers.get(event)?.(message)
    },
  }
}

/** Let the responder's queued sends settle. */
const settle = () => new Promise((resolve) => { setTimeout(resolve, 0) })

test('the encoder produces the exact wire bytes for PTR, SRV, TXT and A', () => {
  const records = serviceRecords(ADVERTISEMENT)
  assert.deepEqual(records.map((record) => record.type), [12, 33, 16, 1])
  const packet = encodeMessage({ answers: records }, { compress: false })
  assert.equal(packet.length, 212)
  assert.equal(packet.toString('hex'), EXPECTED_HEX)
  assert.equal(packet.readUInt16BE(2), FLAGS_RESPONSE)
  assert.equal(packet.readUInt16BE(6), 4)
})

test('the decoder reads every record back, including the TXT entries', () => {
  const decoded = decodeMessage(Buffer.from(EXPECTED_HEX, 'hex'))
  assert.equal(decoded.id, 0)
  assert.equal(decoded.flags, 0x8400)
  assert.deepEqual(decoded.answers.map((record) => record.name), [
    '_dships._tcp.local',
    'dsh._dships._tcp.local',
    'dsh._dships._tcp.local',
    'host.local',
  ])
  const [ptr, srv, txt, a] = decoded.answers
  assert.deepEqual(ptr.data, { target: 'dsh._dships._tcp.local' })
  assert.equal(ptr.flush, false)
  assert.deepEqual(srv.data, { priority: 0, weight: 0, port: 3445, target: 'host.local' })
  assert.equal(srv.flush, true, 'unique records carry the mDNS cache-flush bit')
  assert.deepEqual(txt.data.entries, ['v=1', 'iid=0123456789abcdef', 'name=dsh'])
  assert.deepEqual(a.data, { address: '192.168.1.9' })
  assert.equal(a.ttl, 120)
})

test('name compression shrinks a message and still decodes to the same names', () => {
  const records = serviceRecords(ADVERTISEMENT)
  const questions = [{ name: '_dships._tcp.local', type: RECORD_TYPE.PTR }]
  const plain = encodeMessage({ questions, answers: records }, { compress: false })
  const compressed = encodeMessage({ questions, answers: records }, { compress: true })
  assert.ok(compressed.length < plain.length, `${compressed.length} < ${plain.length}`)
  // A pointer is any label byte with both top bits set.
  assert.ok(compressed.includes(0xc0))
  const decoded = decodeMessage(compressed)
  assert.equal(decoded.questions[0].name, '_dships._tcp.local')
  assert.deepEqual(
    decoded.answers.map((record) => record.name),
    ['_dships._tcp.local', 'dsh._dships._tcp.local', 'dsh._dships._tcp.local', 'host.local'],
  )
  assert.equal(decoded.answers[2].data.entries[1], 'iid=0123456789abcdef')
})

test('names round-trip and a compression pointer loop is refused', () => {
  assert.equal(encodeName('_dships._tcp.local').toString('hex'), '075f647368697073045f746370056c6f63616c00')
  assert.deepEqual(decodeName(encodeName('dsh._dships._tcp.local'), 0), { name: 'dsh._dships._tcp.local', offset: 24 })
  assert.deepEqual(decodeName(Buffer.from([0]), 0), { name: '', offset: 1 })
  // 0xc0 points back at itself: a malformed packet must not hang the responder.
  assert.throws(() => decodeName(Buffer.from([0xc0, 0x00]), 0), /pointer loop/u)
  assert.throws(() => decodeMessage(Buffer.from([0, 1, 2])), /truncated DNS header/u)
})

test('a PTR question is answered with PTR plus the SRV/TXT/A additionals', () => {
  const records = serviceRecords(ADVERTISEMENT)
  const ptr = answerFor(records, { name: '_dships._tcp.local', type: RECORD_TYPE.PTR })
  assert.equal(ptr.answers.length, 1)
  assert.deepEqual(ptr.additionals.map((record) => record.type), [33, 16, 1])

  const service = answerFor(records, { name: '_DSHIPS._TCP.LOCAL', type: RECORD_TYPE.ANY })
  assert.equal(service.answers.length, 1, 'names compare case-insensitively')

  const srv = answerFor(records, { name: 'dsh._dships._tcp.local', type: RECORD_TYPE.SRV })
  assert.deepEqual(srv.answers.map((record) => record.type), [33])
  assert.deepEqual(srv.additionals.map((record) => record.type), [1])

  const txt = answerFor(records, { name: 'dsh._dships._tcp.local', type: RECORD_TYPE.TXT })
  assert.deepEqual(txt.answers.map((record) => record.type), [16])

  const address = answerFor(records, { name: 'host.local', type: RECORD_TYPE.A })
  assert.deepEqual(address.answers.map((record) => record.data), [{ address: '192.168.1.9' }])

  assert.deepEqual(answerFor(records, { name: 'other.local', type: RECORD_TYPE.PTR }), { answers: [], additionals: [] })
  assert.deepEqual(answerFor(records, { name: '_other._tcp.local', type: RECORD_TYPE.PTR }), { answers: [], additionals: [] })
})

test('IPv6 addresses are published as AAAA and formatted canonically', () => {
  const records = serviceRecords({ ...ADVERTISEMENT, address: 'fd7a:115c:a1e0:ab12::5', family: 6 })
  assert.equal(records.at(-1).type, RECORD_TYPE.AAAA)
  const decoded = decodeMessage(encodeMessage({ answers: records }))
  assert.equal(decoded.answers.at(-1).data.address, 'fd7a:115c:a1e0:ab12::5')
  assert.equal(formatIpv6(Buffer.alloc(16)), '::')
  assert.equal(formatIpv6(Buffer.from('fd7a115ca1e000000000000000000005', 'hex')), 'fd7a:115c:a1e0::5')
})

test('the internal responder announces, answers queries and says goodbye on dispose', async () => {
  const socket = fakeSocket()
  let current = ADVERTISEMENT
  const publisher = createPublisher({
    advertisement: () => current,
    provider: 'embedded',
    interfaces: [{ address: '192.168.1.9', family: 4, interface: 'eth0' }],
    logger: quietLogger,
    createSocket: () => socket,
  })
  await publisher.start()
  assert.deepEqual(socket.bindings, [{ port: MDNS_PORT, address: '0.0.0.0' }])
  assert.deepEqual(socket.membership, { group: MDNS_ADDRESS, address: '192.168.1.9' })
  assert.equal(socket.sent.length, 1, 'one announcement at start')
  const announced = decodeMessage(socket.sent[0].buffer)
  assert.equal(announced.answers.length, 4)
  assert.deepEqual(socket.sent[0].address, MDNS_ADDRESS)
  assert.deepEqual(socket.sent[0].port, MDNS_PORT)
  assert.equal(announced.answers[0].ttl, DEFAULT_TTL)

  // A browsing client asks for the service; the responder answers with PTR and
  // the additionals a browser needs to resolve the instance and address.
  socket.emit('message', encodeMessage({ flags: 0, questions: [{ name: '_dships._tcp.local', type: RECORD_TYPE.PTR }] }))
  await settle()
  assert.equal(socket.sent.length, 2)
  const reply = decodeMessage(socket.sent[1].buffer)
  assert.deepEqual(reply.questions.map((question) => question.name), ['_dships._tcp.local'])
  assert.deepEqual(reply.answers.map((record) => record.type), [12])
  assert.deepEqual(reply.additionals.map((record) => record.type), [33, 16, 1])

  // A response from another responder is not answered, avoiding a packet storm.
  socket.emit('message', encodeMessage({ flags: FLAGS_RESPONSE, answers: serviceRecords(ADVERTISEMENT) }))
  await settle()
  assert.equal(socket.sent.length, 2)

  // Rebinding the listener changes the advertised A record without a restart.
  current = { ...ADVERTISEMENT, address: '100.101.2.3', port: 4000 }
  await publisher.dispose()
  assert.equal(socket.closed, true)
  const goodbye = decodeMessage(socket.sent.at(-1).buffer)
  assert.equal(goodbye.answers.length, 4, 'every record is withdrawn')
  for (const record of goodbye.answers) assert.equal(record.ttl, 0)
  assert.deepEqual(goodbye.answers.at(-1).data, { address: '100.101.2.3' })
  assert.equal(goodbye.answers[1].data.port, 4000)
})

test('the responder refuses to start without an external IPv4 interface', async () => {
  const publisher = createPublisher({
    advertisement: () => ADVERTISEMENT,
    provider: 'embedded',
    interfaces: [{ address: 'fd00::1', family: 6, interface: 'en0' }],
    logger: quietLogger,
    createSocket: fakeSocket,
  })
  await assert.rejects(() => publisher.start(), /no external IPv4 interface/u)
})

test('a publisher CLI is preferred when detection found one', async () => {
  const calls = []
  const kills = []
  const child = {
    once(event, callback) {
      if (event === 'exit') this.exit = callback
      return this
    },
    kill(signal) {
      kills.push(signal)
      this.exit?.(0, signal)
      return true
    },
  }
  const publisher = createPublisher({
    advertisement: () => ADVERTISEMENT,
    provider: 'avahi',
    logger: quietLogger,
    spawn: (command, args, options) => {
      calls.push({ command, args, options })
      return child
    },
  })
  await publisher.start()
  assert.equal(calls.length, 1)
  assert.equal(calls[0].command, 'avahi-publish-service')
  assert.deepEqual(calls[0].args, [
    '--replace', 'dsh', SERVICE_TYPE, '3445', 'v=1', 'iid=0123456789abcdef', 'name=dsh',
  ])
  assert.deepEqual(calls[0].options, { stdio: 'ignore', windowsHide: true })
  await publisher.dispose()
  assert.deepEqual(kills, ['SIGTERM'])
})

test('the macOS dns-sd publisher uses the browse-compatible argument order', async () => {
  const calls = []
  const child = {
    once(event, callback) {
      if (event === 'exit') this.exit = callback
      return this
    },
    kill() {
      this.exit?.(0, 'SIGTERM')
      return true
    },
  }
  const publisher = createPublisher({
    advertisement: () => ADVERTISEMENT,
    provider: 'dns-sd',
    logger: quietLogger,
    spawn: (command, args) => {
      calls.push({ command, args })
      return child
    },
  })
  await publisher.start()
  assert.equal(calls[0].command, 'dns-sd')
  assert.deepEqual(calls[0].args, ['-R', 'dsh', SERVICE_TYPE, 'local', '3445', 'v=1', 'iid=0123456789abcdef', 'name=dsh'])
  await publisher.dispose()
})
