/**
 * Dependency-free DNS-SD (`_dships._tcp`) responder for CONTRACT.md §8.
 *
 * The plugin publishes one service so a native app can find the host with
 * `NWBrowser`/Bonjour instead of typing an IP address. Two transports exist:
 *
 *  - **delegation** — when `avahi-publish-service` (Linux, Synology DSM, fnOS)
 *    or `dns-sd` (macOS, Windows with Bonjour) is on `PATH`, the platform
 *    responder owns multicast and this module only spawns that CLI;
 *  - **internal responder** — otherwise this module encodes DNS messages
 *    itself, joins 224.0.0.251:5353 on every external IPv4 interface, answers
 *    PTR/SRV/TXT/A questions for its own records, and sends a TTL-0 goodbye on
 *    dispose.
 *
 * Wire format: RFC 1035 message layout, RFC 6762 mDNS flags, RFC 6763 service
 * records. Names are compressed when encoding and decompressed (with pointer
 * loop protection) when decoding, so the encoder and decoder can be tested
 * against a fixed vector byte for byte.
 */

import { createSocket as createUdpSocket } from 'node:dgram'
import { spawn as spawnChild } from 'node:child_process'

import { ipv6Groups } from './netinfo.js'

/** mDNS multicast group. */
export const MDNS_ADDRESS = '224.0.0.251'
/** mDNS UDP port, shared by every responder on the machine. */
export const MDNS_PORT = 5353
/** DNS-SD service type this plugin owns, without the `.local` domain. */
export const SERVICE_TYPE = '_dships._tcp'

/** DNS record types the responder speaks. */
export const RECORD_TYPE = Object.freeze({ A: 1, PTR: 12, TXT: 16, AAAA: 28, SRV: 33, ANY: 255 })
/** DNS class IN, plus the mDNS cache-flush bit for unique records. */
export const CLASS_IN = 1
export const CLASS_FLUSH = 0x8000
/** mDNS response flags: QR (response) + AA (authoritative). */
export const FLAGS_RESPONSE = 0x8400
/** Recommended TTL for PTR/SRV/TXT/A records (RFC 6762 §10). */
export const DEFAULT_TTL = 120

/** Longest DNS name in wire form. */
const MAX_NAME_BYTES = 255
/** Longest single label. */
const MAX_LABEL_BYTES = 63
/** How many compression pointers a name may follow before it is treated as a loop. */
const MAX_POINTER_HOPS = 16

/**
 * Lowercase key for comparing DNS names, which are case-insensitive.
 * @param {string} name - dotted name.
 * @returns {string} comparison key.
 */
function nameKey(name) {
  return String(name).toLowerCase().replace(/\.$/u, '')
}

/**
 * Ensure a name is absolute in the `.local` domain.
 * @param {string} name - dotted name, with or without `.local`.
 * @returns {string} an absolute name ending in `.local`.
 */
function ensureLocal(name) {
  const key = nameKey(name)
  return key.endsWith('.local') ? key : `${key}.local`
}

/**
 * Convert a dotted-quad IPv4 address to four bytes.
 * @param {string} address - IPv4 text.
 * @returns {Buffer} the four address bytes.
 */
function ipv4Bytes(address) {
  const parts = String(address).split('.')
  if (parts.length !== 4) throw new Error(`not an IPv4 address: ${address}`)
  return Buffer.from(parts.map((part) => {
    const octet = Number(part)
    if (!Number.isInteger(octet) || octet < 0 || octet > 255) throw new Error(`not an IPv4 address: ${address}`)
    return octet
  }))
}

/**
 * Convert an IPv6 address to sixteen bytes.
 * @param {string} address - IPv6 text.
 * @returns {Buffer} the sixteen address bytes.
 */
function ipv6Bytes(address) {
  const groups = ipv6Groups(address)
  if (groups === undefined) throw new Error(`not an IPv6 address: ${address}`)
  const buffer = Buffer.alloc(16)
  groups.forEach((group, index) => { buffer.writeUInt16BE(group, index * 2) })
  return buffer
}

/**
 * Format sixteen bytes as a compressed IPv6 address, the way `net` prints it.
 * @param {Buffer} buffer - sixteen address bytes.
 * @returns {string} the address text.
 */
export function formatIpv6(buffer) {
  const groups = []
  for (let index = 0; index < 16; index += 2) groups.push(buffer.readUInt16BE(index))
  let bestStart = -1
  let bestLength = 0
  for (let index = 0; index < 8;) {
    if (groups[index] !== 0) {
      index += 1
      continue
    }
    let end = index
    while (end < 8 && groups[end] === 0) end += 1
    if (end - index > bestLength) {
      bestStart = index
      bestLength = end - index
    }
    index = end
  }
  const text = (values) => values.map((group) => group.toString(16)).join(':')
  if (bestLength < 2) return text(groups)
  return `${text(groups.slice(0, bestStart))}::${text(groups.slice(bestStart + bestLength))}`
}

/** Growable DNS message writer with optional name compression. */
class Writer {
  /**
   * @param {object} [options] - writer options.
   * @param {boolean} [options.compress] - whether repeated names become pointers.
   */
  constructor({ compress = true } = {}) {
    /** @type {Buffer[]} */
    this.parts = []
    this.length = 0
    this.compress = compress
    /** @type {Map<string, number>} */
    this.offsets = new Map()
  }

  /**
   * @param {Buffer} buffer - bytes to append.
   */
  push(buffer) {
    this.parts.push(buffer)
    this.length += buffer.length
  }

  /**
   * @param {number} value - unsigned 16-bit integer.
   */
  u16(value) {
    const buffer = Buffer.alloc(2)
    buffer.writeUInt16BE(value & 0xffff)
    this.push(buffer)
  }

  /**
   * @param {number} value - unsigned 32-bit integer.
   */
  u32(value) {
    const buffer = Buffer.alloc(4)
    buffer.writeUInt32BE(value >>> 0)
    this.push(buffer)
  }

  /**
   * Write one dotted name, compressing the longest matching suffix already sent.
   * @param {string} name - dotted name.
   */
  name(name) {
    const labels = nameKey(name).split('.').filter((label) => label !== '')
    if (labels.length === 0) {
      this.push(Buffer.from([0]))
      return
    }
    for (let index = 0; index < labels.length; index += 1) {
      const suffix = labels.slice(index).join('.')
      const known = this.offsets.get(suffix)
      if (this.compress && known !== undefined && known < 0x4000) {
        this.u16(0xc000 | known)
        return
      }
      if (this.length < 0x4000) this.offsets.set(suffix, this.length)
      const bytes = Buffer.from(labels[index], 'utf8')
      if (bytes.length === 0 || bytes.length > MAX_LABEL_BYTES) throw new Error(`invalid DNS label in ${name}`)
      this.push(Buffer.from([bytes.length]))
      this.push(bytes)
    }
    this.push(Buffer.from([0]))
    if (this.length > MAX_NAME_BYTES) throw new Error(`DNS name too long: ${name}`)
  }

  /**
   * @returns {Buffer} the accumulated message.
   */
  buffer() {
    return Buffer.concat(this.parts, this.length)
  }
}

/**
 * Encode one dotted name in wire form.
 * @param {string} name - dotted name.
 * @param {object} [options] - encoder options.
 * @param {boolean} [options.compress] - compress a repeated suffix within this name.
 * @returns {Buffer} the encoded name.
 */
export function encodeName(name, { compress = false } = {}) {
  const writer = new Writer({ compress })
  writer.name(name)
  return writer.buffer()
}

/**
 * Decode one dotted name, following compression pointers.
 * @param {Buffer} buffer - message bytes.
 * @param {number} offset - where the name starts.
 * @returns {{name: string, offset: number}} the name and the offset just past it in the message stream.
 */
export function decodeName(buffer, offset) {
  const labels = []
  let position = offset
  let end = offset
  let jumped = false
  let hops = 0
  for (;;) {
    if (position >= buffer.length) throw new Error('truncated DNS name')
    const length = buffer[position]
    if (length === 0) {
      position += 1
      if (!jumped) end = position
      break
    }
    if ((length & 0xc0) === 0xc0) {
      if (position + 1 >= buffer.length) throw new Error('truncated DNS pointer')
      const pointer = ((length & 0x3f) << 8) | buffer[position + 1]
      if (!jumped) end = position + 2
      jumped = true
      hops += 1
      if (hops > MAX_POINTER_HOPS) throw new Error('DNS name pointer loop')
      position = pointer
      continue
    }
    if ((length & 0xc0) !== 0) throw new Error('unsupported DNS label type')
    position += 1
    if (position + length > buffer.length) throw new Error('truncated DNS label')
    labels.push(buffer.toString('utf8', position, position + length))
    position += length
    if (!jumped) end = position
  }
  return { name: labels.join('.'), offset: jumped ? end : position }
}

/**
 * Encode one record's RDATA.
 * @param {object} record - record with a typed `data` field.
 * @param {Writer} writer - writer that owns the RDATA bytes.
 */
function encodeRecordData(record, writer) {
  const data = record.data ?? {}
  if (record.type === RECORD_TYPE.PTR) {
    writer.name(data.target)
    return
  }
  if (record.type === RECORD_TYPE.SRV) {
    writer.u16(data.priority ?? 0)
    writer.u16(data.weight ?? 0)
    writer.u16(data.port)
    writer.name(data.target)
    return
  }
  if (record.type === RECORD_TYPE.TXT) {
    const entries = data.entries ?? []
    if (entries.length === 0) {
      writer.push(Buffer.from([0]))
      return
    }
    for (const entry of entries) {
      const bytes = Buffer.from(entry, 'utf8')
      if (bytes.length > 255) throw new Error('TXT entry longer than 255 bytes')
      writer.push(Buffer.from([bytes.length]))
      writer.push(bytes)
    }
    return
  }
  if (record.type === RECORD_TYPE.A) {
    writer.push(ipv4Bytes(data.address))
    return
  }
  if (record.type === RECORD_TYPE.AAAA) {
    writer.push(ipv6Bytes(data.address))
    return
  }
  if (Buffer.isBuffer(data.bytes)) {
    writer.push(data.bytes)
    return
  }
  throw new Error(`cannot encode record type ${String(record.type)}`)
}

/**
 * Encode one resource record.
 * @param {object} record - record descriptor.
 * @param {Writer} writer - writer to append to.
 */
function encodeRecord(record, writer) {
  writer.name(record.name)
  writer.u16(record.type)
  writer.u16(CLASS_IN | (record.flush === false ? 0 : CLASS_FLUSH))
  writer.u32(record.ttl ?? DEFAULT_TTL)
  const data = new Writer({ compress: true })
  encodeRecordData(record, data)
  const rdata = data.buffer()
  writer.u16(rdata.length)
  writer.push(rdata)
}

/**
 * Encode one question.
 * @param {{name: string, type: number, unicastResponse?: boolean}} question - question descriptor.
 * @param {Writer} writer - writer to append to.
 */
function encodeQuestion(question, writer) {
  writer.name(question.name)
  writer.u16(question.type)
  writer.u16(question.unicastResponse === true ? CLASS_IN | 0x8000 : CLASS_IN)
}

/**
 * Encode a complete DNS message.
 * @param {object} message - message sections.
 * @param {number} [message.id] - transaction id; 0 for mDNS.
 * @param {number} [message.flags] - header flags; defaults to an authoritative response.
 * @param {object[]} [message.questions] - question records.
 * @param {object[]} [message.answers] - answer records.
 * @param {object[]} [message.authorities] - authority records.
 * @param {object[]} [message.additionals] - additional records.
 * @param {object} [options] - encoder options.
 * @param {boolean} [options.compress] - whether to compress names; defaults to true.
 * @returns {Buffer} the encoded message.
 */
export function encodeMessage(message, { compress = true } = {}) {
  const questions = message.questions ?? []
  const answers = message.answers ?? []
  const authorities = message.authorities ?? []
  const additionals = message.additionals ?? []
  const writer = new Writer({ compress })
  writer.u16(message.id ?? 0)
  writer.u16(message.flags ?? FLAGS_RESPONSE)
  writer.u16(questions.length)
  writer.u16(answers.length)
  writer.u16(authorities.length)
  writer.u16(additionals.length)
  for (const question of questions) encodeQuestion(question, writer)
  for (const record of answers) encodeRecord(record, writer)
  for (const record of authorities) encodeRecord(record, writer)
  for (const record of additionals) encodeRecord(record, writer)
  return writer.buffer()
}

/**
 * Decode one resource record.
 * @param {Buffer} buffer - message bytes.
 * @param {number} offset - where the record starts.
 * @returns {{record: object, offset: number}} the decoded record and the next offset.
 */
function decodeRecord(buffer, offset) {
  const { name, offset: afterName } = decodeName(buffer, offset)
  if (afterName + 10 > buffer.length) throw new Error('truncated DNS record')
  const type = buffer.readUInt16BE(afterName)
  const classRaw = buffer.readUInt16BE(afterName + 2)
  const ttl = buffer.readUInt32BE(afterName + 4)
  const length = buffer.readUInt16BE(afterName + 8)
  const start = afterName + 10
  if (start + length > buffer.length) throw new Error('truncated DNS RDATA')
  const record = { name, type, flush: (classRaw & CLASS_FLUSH) !== 0, class: classRaw & ~CLASS_FLUSH, ttl }
  if (type === RECORD_TYPE.PTR) {
    record.data = { target: decodeName(buffer, start).name }
  } else if (type === RECORD_TYPE.SRV) {
    record.data = {
      priority: buffer.readUInt16BE(start),
      weight: buffer.readUInt16BE(start + 2),
      port: buffer.readUInt16BE(start + 4),
      target: decodeName(buffer, start + 6).name,
    }
  } else if (type === RECORD_TYPE.TXT) {
    const entries = []
    let cursor = start
    while (cursor < start + length) {
      const size = buffer[cursor]
      cursor += 1
      entries.push(buffer.toString('utf8', cursor, cursor + size))
      cursor += size
    }
    record.data = { entries }
  } else if (type === RECORD_TYPE.A) {
    record.data = { address: [...buffer.subarray(start, start + 4)].join('.') }
  } else if (type === RECORD_TYPE.AAAA) {
    record.data = { address: formatIpv6(buffer.subarray(start, start + 16)) }
  } else {
    record.data = { bytes: Buffer.from(buffer.subarray(start, start + length)) }
  }
  return { record, offset: start + length }
}

/**
 * Decode a complete DNS message.
 * @param {Buffer} buffer - message bytes.
 * @returns {{id: number, flags: number, questions: object[], answers: object[], authorities: object[], additionals: object[]}} the message.
 */
export function decodeMessage(buffer) {
  if (buffer.length < 12) throw new Error('truncated DNS header')
  const id = buffer.readUInt16BE(0)
  const flags = buffer.readUInt16BE(2)
  const counts = [4, 6, 8, 10].map((position) => buffer.readUInt16BE(position))
  let offset = 12
  const questions = []
  for (let index = 0; index < counts[0]; index += 1) {
    const { name, offset: afterName } = decodeName(buffer, offset)
    const type = buffer.readUInt16BE(afterName)
    questions.push({ name, type, unicastResponse: (buffer.readUInt16BE(afterName + 2) & 0x8000) !== 0 })
    offset = afterName + 4
  }
  const sections = []
  for (let section = 0; section < 3; section += 1) {
    const records = []
    for (let index = 0; index < counts[section + 1]; index += 1) {
      const decoded = decodeRecord(buffer, offset)
      records.push(decoded.record)
      offset = decoded.offset
    }
    sections.push(records)
  }
  return { id, flags, questions, answers: sections[0], authorities: sections[1], additionals: sections[2] }
}

/**
 * Build the record set a responder publishes for one advertisement.
 * @param {object} advertisement - what the service advertises.
 * @param {string} [advertisement.service] - service type; defaults to `_dships._tcp`.
 * @param {string} advertisement.instance - service instance label.
 * @param {string} advertisement.host - host label carrying the address records.
 * @param {string} advertisement.address - IPv4 or IPv6 address to publish.
 * @param {4|6} [advertisement.family] - address family; inferred from the address when absent.
 * @param {number} advertisement.port - listener port.
 * @param {number} [advertisement.ttl] - record TTL in seconds.
 * @param {Record<string, string|number>} [advertisement.txt] - TXT key/value pairs.
 * @returns {object[]} PTR, SRV, TXT and A/AAAA records, in that order.
 */
export function serviceRecords({
  service = SERVICE_TYPE,
  instance,
  host,
  address,
  family,
  port,
  ttl = DEFAULT_TTL,
  txt = {},
}) {
  if (typeof instance !== 'string' || instance === '') throw new Error('instance must be a non-empty label')
  if (typeof host !== 'string' || host === '') throw new Error('host must be a non-empty label')
  if (typeof port !== 'number' || !Number.isSafeInteger(port) || port < 0 || port > 65_535) {
    throw new Error('port must be an integer from 0 through 65535')
  }
  const serviceName = ensureLocal(service)
  const instanceName = `${nameKey(instance)}.${serviceName}`
  const hostName = ensureLocal(host)
  const addressFamily = family ?? (String(address).includes(':') ? 6 : 4)
  const records = [
    { name: serviceName, type: RECORD_TYPE.PTR, flush: false, ttl, data: { target: instanceName } },
    { name: instanceName, type: RECORD_TYPE.SRV, flush: true, ttl, data: { priority: 0, weight: 0, port, target: hostName } },
    {
      name: instanceName,
      type: RECORD_TYPE.TXT,
      flush: true,
      ttl,
      data: { entries: Object.entries(txt).map(([key, value]) => `${key}=${String(value)}`) },
    },
  ]
  records.push(addressFamily === 6
    ? { name: hostName, type: RECORD_TYPE.AAAA, flush: true, ttl, data: { address } }
    : { name: hostName, type: RECORD_TYPE.A, flush: true, ttl, data: { address } })
  return records
}

/**
 * Work out which of our records answer one question.
 * @param {object[]} records - the published record set.
 * @param {{name: string, type: number}} question - received question.
 * @returns {{answers: object[], additionals: object[]}} records to send.
 */
export function answerFor(records, question) {
  const ptr = records.find((record) => record.type === RECORD_TYPE.PTR)
  const srv = records.find((record) => record.type === RECORD_TYPE.SRV)
  const key = nameKey(question.name)
  const any = question.type === RECORD_TYPE.ANY
  const serviceName = ptr === undefined ? undefined : nameKey(ptr.name)
  const instanceName = srv === undefined ? undefined : nameKey(srv.name)
  const hostName = srv === undefined ? undefined : nameKey(srv.data.target)
  if (serviceName !== undefined && key === serviceName && (any || question.type === RECORD_TYPE.PTR)) {
    return {
      answers: records.filter((record) => record.type === RECORD_TYPE.PTR),
      additionals: records.filter((record) => record.type !== RECORD_TYPE.PTR),
    }
  }
  if (instanceName !== undefined && key === instanceName && (any || question.type === RECORD_TYPE.SRV)) {
    return {
      answers: records.filter((record) => record.type === RECORD_TYPE.SRV),
      additionals: records.filter((record) => record.type === RECORD_TYPE.A || record.type === RECORD_TYPE.AAAA),
    }
  }
  if (instanceName !== undefined && key === instanceName && question.type === RECORD_TYPE.TXT) {
    return { answers: records.filter((record) => record.type === RECORD_TYPE.TXT), additionals: [] }
  }
  if (hostName !== undefined && key === hostName && (any
    || question.type === RECORD_TYPE.A || question.type === RECORD_TYPE.AAAA)) {
    return {
      answers: records.filter((record) => record.type === RECORD_TYPE.A || record.type === RECORD_TYPE.AAAA),
      additionals: [],
    }
  }
  return { answers: [], additionals: [] }
}

/**
 * Bind a datagram socket, treating an error as a rejected promise.
 * @param {import('node:dgram').Socket} socket - socket to bind.
 * @param {number} port - UDP port.
 * @param {string} address - local address.
 * @returns {Promise<void>} resolves once bound.
 */
function bindSocket(socket, port, address) {
  return new Promise((resolve, reject) => {
    const onError = (error) => {
      socket.off?.('error', onError)
      reject(error)
    }
    socket.once?.('error', onError)
    socket.bind(port, address, () => {
      socket.off?.('error', onError)
      resolve()
    })
  })
}

/**
 * Send one datagram, treating a synchronous throw or an error callback as fatal
 * for that send only.
 * @param {import('node:dgram').Socket} socket - socket to send on.
 * @param {Buffer} message - bytes to send.
 * @param {string} address - destination address.
 * @param {number} port - destination port.
 * @returns {Promise<void>} resolves when queued.
 */
function sendDatagram(socket, message, address, port) {
  return new Promise((resolve) => {
    try {
      socket.send(message, port, address, () => { resolve(undefined) })
    } catch {
      resolve(undefined)
    }
  })
}

/**
 * Build the internal multicast responder.
 * @param {object} options - responder options.
 * @param {() => object} options.advertisement - current advertisement facts.
 * @param {{address: string, family: 4|6, interface: string}[]} options.interfaces - external interfaces to publish on.
 * @param {any} options.logger - diagnostics sink.
 * @param {(type: 'udp4') => any} [options.createSocket] - socket factory, for tests.
 * @returns {{start: () => Promise<void>, announce: () => void, dispose: () => Promise<void>, records: () => object[]}} the responder.
 */
function createEmbeddedResponder({ advertisement, interfaces, logger, createSocket = createUdpSocket }) {
  /** @type {any} */
  let socket
  /** @type {NodeJS.Timeout|undefined} */
  let timer
  /** @type {{address: string, family: 4|6, interface: string}[]} */
  let targets = []

  /**
   * @param {number} [ttl] - override TTL; 0 publishes a goodbye.
   * @returns {object[]} records to send.
   */
  const records = (ttl) => {
    const facts = advertisement()
    return serviceRecords({ ...facts, ...(ttl === undefined ? {} : { ttl }) })
  }

  /**
   * Send one message out of every external interface.
   * @param {Buffer} message - encoded DNS message.
   * @returns {Promise<void>} resolves once every send is queued.
   */
  const sendToAll = async (message) => {
    for (const target of targets) {
      try {
        socket.setMulticastInterface?.(target.address)
      } catch {
        // An interface that vanished between enumeration and send is skipped.
      }
      await sendDatagram(socket, message, MDNS_ADDRESS, MDNS_PORT)
    }
  }

  /** Send the full record set as an unsolicited announcement. */
  const announce = () => {
    if (socket === undefined) return
    void sendToAll(encodeMessage({ answers: records() }))
  }

  /**
   * Answer one received datagram when it carries a question for this service.
   * @param {Buffer} message - received bytes.
   */
  const onMessage = (message) => {
    let decoded
    try {
      decoded = decodeMessage(message)
    } catch {
      return
    }
    // Only queries: a response (QR bit) is somebody else's announcement.
    if ((decoded.flags & 0x8000) !== 0) return
    const published = records()
    const answers = []
    const additionals = []
    for (const question of decoded.questions) {
      const result = answerFor(published, question)
      answers.push(...result.answers)
      additionals.push(...result.additionals)
    }
    if (answers.length === 0) return
    const unique = (list) => [...new Map(list.map((record) => [`${record.type}:${nameKey(record.name)}`, record])).values()]
    void sendToAll(encodeMessage({
      questions: decoded.questions.map((question) => ({ name: question.name, type: question.type })),
      answers: unique(answers),
      additionals: unique(additionals),
    }))
  }

  return {
    records,
    /**
     * Bind UDP 5353, join the multicast group on every external interface and
     * send the first announcement.
     * @returns {Promise<void>} resolves once published.
     */
    async start() {
      targets = interfaces.filter((entry) => entry.family === 4)
      if (targets.length === 0) throw new Error('no external IPv4 interface to publish DNS-SD on')
      socket = createSocket('udp4')
      socket.on?.('error', (error) => logger?.warn?.('ios-access: mDNS socket failed', error))
      socket.on?.('message', (message) => { onMessage(Buffer.from(message)) })
      try {
        await bindSocket(socket, MDNS_PORT, '0.0.0.0')
      } catch (error) {
        // Port 5353 belongs to another responder (avahi-daemon, mDNSResponder,
        // another DSH): release the socket and report why discovery is off.
        try {
          socket.close()
        } catch {
          // Already closed.
        }
        socket = undefined
        throw error
      }
      for (const target of targets) {
        try {
          socket.addMembership?.(MDNS_ADDRESS, target.address)
        } catch (error) {
          logger?.warn?.(`ios-access: cannot join mDNS group on ${target.address}`, error)
        }
      }
      socket.setMulticastTTL?.(255)
      socket.setMulticastLoopback?.(true)
      announce()
      const ttl = advertisement().ttl ?? DEFAULT_TTL
      timer = setInterval(announce, Math.max(30_000, Math.floor((ttl * 1_000) / 2)))
      timer.unref?.()
    },
    announce,
    /**
     * Send a TTL-0 goodbye for every record, then close the socket.
     * @returns {Promise<void>} resolves once closed.
     */
    async dispose() {
      if (timer !== undefined) {
        clearInterval(timer)
        timer = undefined
      }
      if (socket === undefined) return
      try {
        await sendToAll(encodeMessage({ answers: records(0) }))
      } catch (error) {
        logger?.warn?.('ios-access: mDNS goodbye failed', error)
      }
      const closing = socket
      socket = undefined
      await new Promise((resolve) => {
        try {
          closing.close(() => { resolve(undefined) })
        } catch {
          resolve(undefined)
        }
      })
    },
  }
}

/**
 * Publish the service through `avahi-publish-service` or `dns-sd`.
 * @param {object} options - delegation options.
 * @param {'avahi'|'dns-sd'} options.provider - CLI to spawn.
 * @param {() => object} options.advertisement - current advertisement facts.
 * @param {any} options.logger - diagnostics sink.
 * @param {typeof spawnChild} [options.spawn] - child-process factory, for tests.
 * @param {number} [options.killGraceMs] - time SIGTERM gets before SIGKILL.
 * @returns {{start: () => Promise<void>, announce: () => void, dispose: () => Promise<void>, records: () => object[]}} the publisher.
 */
function createCliPublisher({ provider, advertisement, logger, spawn = spawnChild, killGraceMs = 2_000 }) {
  /** @type {import('node:child_process').ChildProcess|undefined} */
  let child

  /**
   * @param {object} facts - current advertisement.
   * @returns {string[]} CLI arguments.
   */
  const argsFor = (facts) => {
    const txt = Object.entries(facts.txt ?? {}).map(([key, value]) => `${key}=${String(value)}`)
    const service = facts.service ?? SERVICE_TYPE
    if (provider === 'avahi') {
      return ['--replace', facts.instance, service, String(facts.port), ...txt]
    }
    return ['-R', facts.instance, service, 'local', String(facts.port), ...txt]
  }

  return {
    records: () => serviceRecords(advertisement()),
    async start() {
      const command = provider === 'avahi' ? 'avahi-publish-service' : 'dns-sd'
      child = spawn(command, argsFor(advertisement()), { stdio: 'ignore', windowsHide: true })
      child.once?.('error', (error) => logger?.warn?.(`ios-access: ${command} failed`, error))
      // avahi-publish-service exits non-zero when the name only needs replacing;
      // that is reported, never fatal for the plugin.
      child.once?.('exit', (code) => {
        if (child !== undefined && code !== 0 && code !== null) {
          logger?.warn?.(`ios-access: ${command} exited with code ${String(code)}`)
        }
      })
    },
    announce() {
      // DNS-SD CLIs publish once; the platform responder refreshes its records.
    },
    async dispose() {
      const running = child
      child = undefined
      if (running === undefined) return
      await new Promise((resolve) => {
        let settled = false
        const finish = () => {
          if (settled) return
          settled = true
          resolve(undefined)
        }
        running.once?.('exit', finish)
        try {
          running.kill('SIGTERM')
        } catch {
          finish()
          return
        }
        const timer = setTimeout(() => {
          try {
            running.kill('SIGKILL')
          } catch {
            // Already gone.
          }
          finish()
        }, killGraceMs)
        timer.unref?.()
      })
    },
  }
}

/**
 * Create a publisher for one advertisement through the best available transport.
 * @param {object} options - publisher options.
 * @param {() => object} options.advertisement - current advertisement facts (`instance`, `host`, `address`, `family`, `port`, `txt`, optional `service`, `ttl`).
 * @param {'avahi'|'dns-sd'|'embedded'|null} options.provider - chosen transport from `detectMdns()`.
 * @param {{address: string, family: 4|6, interface: string}[]} [options.interfaces] - external interfaces for the embedded responder.
 * @param {any} [options.logger] - diagnostics sink.
 * @param {(type: 'udp4') => any} [options.createSocket] - socket factory, for tests.
 * @param {typeof spawnChild} [options.spawn] - child-process factory, for tests.
 * @returns {{start: () => Promise<void>, announce: () => void, dispose: () => Promise<void>, records: () => object[]}} the publisher.
 */
export function createPublisher({ advertisement, provider, interfaces = [], logger, createSocket, spawn }) {
  if (provider === 'avahi' || provider === 'dns-sd') {
    return createCliPublisher({ provider, advertisement, logger, spawn })
  }
  return createEmbeddedResponder({ advertisement, interfaces, logger, createSocket })
}
