/**
 * Small shared helpers for dsh-ios-access: tokens, digests, JSON responses,
 * address classification and durable file writes. No third-party code.
 */

import { createHash, randomBytes, timingSafeEqual } from 'node:crypto'
import { mkdir, open, rename } from 'node:fs/promises'
import { isIP } from 'node:net'
import { basename, dirname, join, resolve } from 'node:path'

/** Wire protocol revision spoken by `/ios/*` and the management API. */
export const PROTOCOL = '1'
/** Kept in step with `package.json`; the bundle is loaded from disk, never from the registry. */
/**
 * Version advertised by `/ios/health`. Kept in step with `package.json` by a
 * test, because the two numbers mean the same thing to the app and to npm.
 */
export const VERSION = '0.2.0'

/** Errors answered to a client as `{"error":code,"message":...}`. */
export class AccessError extends Error {
  /**
   * @param {number} status - HTTP status to answer.
   * @param {string} code - stable machine-readable code from CONTRACT.md.
   * @param {string} message - human-readable detail.
   */
  constructor(status, code, message) {
    super(message)
    this.name = 'AccessError'
    this.status = status
    this.code = code
  }
}

/**
 * @param {number} bytes - entropy size.
 * @returns {string} unpadded base64url text.
 */
export function randomToken(bytes = 32) {
  return randomBytes(bytes).toString('base64url')
}

/**
 * @param {number} bytes - entropy size.
 * @returns {string} lowercase hex text.
 */
export function randomHex(bytes) {
  return randomBytes(bytes).toString('hex')
}

/**
 * @param {string} text - value to digest.
 * @returns {string} lowercase hex SHA-256.
 */
export function sha256Hex(text) {
  return createHash('sha256').update(text).digest('hex')
}

/**
 * Compare two hex digests without leaking position information.
 * @param {string} left - expected digest.
 * @param {string} right - presented digest.
 * @returns {boolean} whether both describe the same value.
 */
export function equalDigest(left, right) {
  if (typeof left !== 'string' || typeof right !== 'string' || left.length !== right.length) return false
  return timingSafeEqual(Buffer.from(left, 'utf8'), Buffer.from(right, 'utf8'))
}

/**
 * @param {string} value - text to encode.
 * @returns {string} base64url text without padding.
 */
export function encodeBase64Url(value) {
  return Buffer.from(value, 'utf8').toString('base64url')
}

/**
 * Whether a socket address is on this machine. IPv4-mapped IPv6 forms read as IPv4.
 * @param {string|undefined} address - `socket.remoteAddress`.
 * @returns {boolean} true for 127/8, `::1` and their mapped forms.
 */
export function isLoopbackAddress(address) {
  if (typeof address !== 'string') return false
  let text = address
  if (text.startsWith('::ffff:')) text = text.slice('::ffff:'.length)
  if (isIP(text) === 4) return text.startsWith('127.')
  if (isIP(text) === 6) return text === '::1' || text === '0:0:0:0:0:0:0:1'
  return false
}

/**
 * Whether a bind literal names every interface at once.
 * @param {string} host - candidate bind address.
 * @returns {boolean} true for `0.0.0.0`, `::`, and their mapped forms.
 */
export function isWildcardHost(host) {
  let text = host
  if (text.startsWith('::ffff:')) text = text.slice('::ffff:'.length)
  if (isIP(text) === 4) return text === '0.0.0.0'
  if (isIP(text) === 6) return /^[0:]+$/u.test(text)
  return false
}

/**
 * Answer one JSON response.
 * @param {import('node:http').ServerResponse} res - response to own.
 * @param {number} status - HTTP status.
 * @param {unknown} value - JSON body.
 */
export function sendJson(res, status, value) {
  const body = Buffer.from(JSON.stringify(value), 'utf8')
  res.writeHead(status, {
    'content-type': 'application/json',
    'content-length': String(body.length),
    'cache-control': 'no-store',
  })
  res.end(body)
}

/**
 * Answer one error body in the contract's shape.
 * @param {import('node:http').ServerResponse} res - response to own.
 * @param {number} status - HTTP status.
 * @param {string} code - stable code.
 * @param {string} message - human-readable detail.
 */
export function sendError(res, status, code, message) {
  sendJson(res, status, { error: code, message })
}

/**
 * Read a bounded JSON body.
 * @param {import('node:http').IncomingMessage} req - request to drain.
 * @param {number} limit - maximum accepted body bytes.
 * @returns {Promise<Record<string, unknown>>} the parsed object, empty when the body is absent.
 * @throws {AccessError} `413 BODY_TOO_LARGE` or `400 BAD_REQUEST`.
 */
export async function readJsonBody(req, limit) {
  const chunks = []
  let size = 0
  for await (const chunk of req) {
    size += chunk.length
    if (size > limit) throw new AccessError(413, 'BODY_TOO_LARGE', `request body exceeds ${String(limit)} bytes`)
    chunks.push(chunk)
  }
  if (size === 0) return {}
  let value
  try {
    value = JSON.parse(Buffer.concat(chunks).toString('utf8'))
  } catch {
    throw new AccessError(400, 'BAD_REQUEST', 'request body is not valid JSON')
  }
  if (value === null || typeof value !== 'object' || Array.isArray(value)) {
    throw new AccessError(400, 'BAD_REQUEST', 'request body must be a JSON object')
  }
  return value
}

/**
 * Write one file durably: a 0600 temporary file in the destination directory,
 * fsync of the file, rename over the destination, fsync of the directory.
 * @param {string} file - absolute destination path.
 * @param {string} text - complete content.
 */
export async function writeFileAtomic(file, text) {
  const directory = dirname(file)
  await mkdir(directory, { recursive: true, mode: 0o700 })
  const temporary = join(directory, `.${basename(file)}.tmp-${process.pid.toString(36)}-${randomBytes(6).toString('hex')}`)
  const handle = await open(temporary, 'w', 0o600)
  try {
    await handle.writeFile(text, 'utf8')
    await handle.sync()
  } finally {
    await handle.close()
  }
  await rename(temporary, file)
  const directoryHandle = await open(directory, 'r')
  try {
    await directoryHandle.sync()
  } finally {
    await directoryHandle.close()
  }
}

/**
 * Resolve a configuration path against the working directory.
 * @param {string} value - absolute or relative path.
 * @returns {string} absolute path.
 */
export function absolutePath(value) {
  return resolve(value)
}

/**
 * Read the bearer token of a request's `Authorization` header.
 * @param {import('node:http').IncomingHttpHeaders} headers - request headers.
 * @returns {string|undefined} the token, or undefined when the scheme is not `Bearer`.
 */
export function bearerToken(headers) {
  const raw = headers.authorization
  if (typeof raw !== 'string') return undefined
  const match = /^Bearer +([A-Za-z0-9_-]+)$/iu.exec(raw.trim())
  return match?.[1]
}
