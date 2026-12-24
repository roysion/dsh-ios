/**
 * Device registry: one JSON file per device under `<stateDir>/devices/`.
 *
 * There is no count validation on boot and no implicit cap. `maxDevices: null`
 * means the registry is unlimited; only an operator-named number is enforced,
 * and then with an explicit error rather than a silent truncation.
 *
 * Records hold the device token as a SHA-256 digest only; the plaintext token
 * exists once, in the pairing response.
 */

import { mkdir, readdir, readFile, rename, unlink } from 'node:fs/promises'
import { join } from 'node:path'

import { AccessError, equalDigest, randomHex, randomToken, sha256Hex, writeFileAtomic } from './util.js'

/** How often `lastSeenAt` may be rewritten on disk, per device. */
export const LAST_SEEN_THROTTLE_MS = 10_000

/**
 * Public projection of one record: the contract's field list, without the digest.
 * @param {Record<string, any>} record - stored record.
 * @returns {Record<string, any>} the JSON a management client receives.
 */
function present(record) {
  return {
    id: record.id,
    label: record.label,
    platform: record.platform,
    clientVersion: record.clientVersion,
    createdAt: record.createdAt,
    expiresAt: record.expiresAt,
    lastSeenAt: record.lastSeenAt,
    ...(record.nativeInstanceId === undefined ? {} : { nativeInstanceId: record.nativeInstanceId }),
    ...(record.revokedAt === undefined ? {} : { revokedAt: record.revokedAt }),
    ...(record.address === undefined ? {} : { address: record.address }),
  }
}

/** Owns the device files and the in-memory index derived from them. */
export class DeviceStore {
  /**
   * @param {object} options - registry options.
   * @param {string} options.dir - `<stateDir>/devices`.
   * @param {number|null} options.maxDevices - operator cap, `null` for unlimited.
   * @param {number} options.deviceTtlMs - absolute lifetime of a newly paired device.
   * @param {{warn: (message: string, detail?: unknown) => void}} [options.logger] - diagnostics sink.
   */
  constructor({ dir, maxDevices, deviceTtlMs, logger }) {
    this.dir = dir
    this.maxDevices = maxDevices
    this.deviceTtlMs = deviceTtlMs
    this.logger = logger ?? { warn: () => {} }
    /** @type {Map<string, Record<string, any>>} */
    this.devices = new Map()
    /** @type {Map<string, number>} deviceId → last durable `lastSeenAt` write. */
    this.persistedSeen = new Map()
  }

  /**
   * Load every device file. A file that is not a readable record is quarantined
   * beside itself as `.corrupt-<timestamp>` and skipped; a missing directory is
   * created. No count is checked here: a store with a thousand devices loads
   * like a store with one.
   */
  async open() {
    await mkdir(this.dir, { recursive: true, mode: 0o700 })
    let entries
    try {
      entries = await readdir(this.dir)
    } catch (error) {
      if (/** @type {NodeJS.ErrnoException} */ (error).code === 'ENOENT') return
      throw error
    }
    for (const name of entries.sort()) {
      if (!name.endsWith('.json')) continue
      const file = join(this.dir, name)
      const record = await this.#readRecord(file)
      if (record === undefined) continue
      this.devices.set(record.id, record)
      this.persistedSeen.set(record.id, record.lastSeenAt)
    }
  }

  /**
   * Read and validate one device file, quarantining it when it is not a record.
   * @param {string} file - absolute path.
   * @returns {Promise<Record<string, any>|undefined>} the record, or undefined when it was rejected.
   */
  async #readRecord(file) {
    let parsed
    try {
      parsed = JSON.parse(await readFile(file, 'utf8'))
    } catch {
      parsed = undefined
    }
    if (!isRecord(parsed)) {
      const quarantined = `${file}.corrupt-${Date.now()}`
      try {
        await rename(file, quarantined)
      } catch (error) {
        this.logger.warn(`ios-access: cannot quarantine unreadable device file ${file}`, error)
      }
      this.logger.warn(`ios-access: quarantined unreadable device file ${file} as ${quarantined}`)
      return undefined
    }
    return parsed
  }

  /** @returns {number} how many devices are stored, revoked ones included. */
  get count() {
    return this.devices.size
  }

  /**
   * List devices, newest first.
   * @returns {Record<string, any>[]} public device objects.
   */
  list() {
    return [...this.devices.values()].sort((left, right) => right.createdAt - left.createdAt).map(present)
  }

  /**
   * Read one device.
   * @param {string} deviceId - device id.
   * @returns {Record<string, any>|undefined} the stored record.
   */
  get(deviceId) {
    return this.devices.get(deviceId)
  }

  /**
   * Whether a record may still be used.
   * @param {Record<string, any>} record - stored record.
   * @param {number} [now] - current time in milliseconds.
   * @returns {boolean} true while the device is neither revoked nor expired.
   */
  static usable(record, now = Date.now()) {
    return record.revokedAt === undefined && record.expiresAt > now
  }

  /**
   * Pair a new device. The plaintext token is returned once and never stored.
   * @param {object} input - pairing facts.
   * @param {string} input.label - user-visible name.
   * @param {string} input.platform - `ios` in v1.
   * @param {string} input.clientVersion - app version string.
   * @param {string} [input.nativeInstanceId] - app-side installation identity.
   * @returns {Promise<{record: Record<string, any>, token: string}>} the stored record and its plaintext token.
   * @throws {AccessError} `409 DEVICE_CAPACITY` when an explicit `maxDevices` is reached.
   */
  async create({ label, platform, clientVersion, nativeInstanceId }) {
    if (this.maxDevices !== null && this.devices.size >= this.maxDevices) {
      // Only an operator-named cap can reach this; the contract's unlimited
      // default never does, and the code is deliberately not DEVICE_LIMIT.
      throw new AccessError(409, 'DEVICE_CAPACITY', `the configured maxDevices (${String(this.maxDevices)}) is reached`)
    }
    const now = Date.now()
    const token = randomToken(32)
    const record = {
      id: randomHex(16),
      label,
      platform,
      clientVersion,
      createdAt: now,
      expiresAt: now + this.deviceTtlMs,
      lastSeenAt: now,
      ...(nativeInstanceId === undefined ? {} : { nativeInstanceId }),
      tokenHash: sha256Hex(token),
    }
    try {
      await this.#persist(record)
    } catch (error) {
      // The write is atomic, but it can still fail *after* the rename (a directory
      // fsync on Windows did exactly that). Leaving the file behind accumulated
      // dead device records that no phone ever received a token for — see issue #1.
      await this.#remove(join(this.dir, `${record.id}.json`)).catch(() => {})
      throw error
    }
    this.devices.set(record.id, record)
    this.persistedSeen.set(record.id, record.lastSeenAt)
    return { record, token }
  }

  /**
   * Verify a presented device token.
   * @param {string} deviceId - claimed device id.
   * @param {string} token - presented plaintext token.
   * @returns {Record<string, any>|undefined} the record when the token matches and the device is usable.
   */
  verify(deviceId, token) {
    const record = this.devices.get(deviceId)
    if (record === undefined || typeof token !== 'string' || token === '') return undefined
    if (!DeviceStore.usable(record)) return undefined
    return equalDigest(record.tokenHash, sha256Hex(token)) ? record : undefined
  }

  /**
   * Find the device a token belongs to. `renew` and `probe` carry only the
   * device token, so the registry is scanned: digests are stored, not tokens,
   * and an index over plaintext tokens would be the very thing to avoid.
   * @param {unknown} token - presented plaintext token.
   * @returns {Record<string, any>|undefined} the usable record, if any.
   */
  findByToken(token) {
    if (typeof token !== 'string' || token === '') return undefined
    const digest = sha256Hex(token)
    for (const record of this.devices.values()) {
      if (!DeviceStore.usable(record)) continue
      if (equalDigest(record.tokenHash, digest)) return record
    }
    return undefined
  }

  /**
   * Why a presented token is not usable, so `renew` can answer "revoked" instead of
   * "unknown": the client needs the difference to decide between "pair again" and
   * "this Host forgot its sessions, just renew".
   * @param {unknown} token - presented plaintext token.
   * @returns {{record: Record<string, any>|undefined, reason: 'ok'|'revoked'|'expired'|'unknown'}} the match and its state.
   */
  inspectToken(token) {
    if (typeof token !== 'string' || token === '') return { record: undefined, reason: 'unknown' }
    const digest = sha256Hex(token)
    for (const record of this.devices.values()) {
      if (!equalDigest(record.tokenHash, digest)) continue
      if (record.revokedAt !== undefined) return { record, reason: 'revoked' }
      if (!(record.expiresAt > Date.now())) return { record, reason: 'expired' }
      return { record, reason: 'ok' }
    }
    return { record: undefined, reason: 'unknown' }
  }

  /**
   * Refresh `lastSeenAt` on a proxied request, writing the file at most once per
   * {@link LAST_SEEN_THROTTLE_MS}. The in-memory value is always current.
   * @param {string} deviceId - device id.
   * @param {string} [address] - observed client address.
   */
  async touch(deviceId, address) {
    const record = this.devices.get(deviceId)
    if (record === undefined || record.revokedAt !== undefined) return
    const now = Date.now()
    record.lastSeenAt = now
    if (address !== undefined && record.address !== address) record.address = address
    const persisted = this.persistedSeen.get(deviceId) ?? 0
    if (now - persisted < LAST_SEEN_THROTTLE_MS) return
    this.persistedSeen.set(deviceId, now)
    await this.#persist(record)
    // A revoke (or reset) that landed while the atomic rename was in flight must not
    // be undone by it: the record is gone from the store, so its file must go too.
    // Otherwise the revoked device came back usable on the next start.
    if (this.devices.get(deviceId) !== record) {
      this.persistedSeen.delete(deviceId)
      await this.#remove(join(this.dir, `${deviceId}.json`)).catch(() => {})
    }
  }

  /**
   * Revoke one device and delete its file.
   * @param {string} deviceId - device id.
   * @returns {Promise<boolean>} whether a device was removed.
   */
  async revoke(deviceId) {
    if (!this.devices.has(deviceId)) return false
    this.devices.delete(deviceId)
    this.persistedSeen.delete(deviceId)
    await this.#remove(join(this.dir, `${deviceId}.json`))
    return true
  }

  /**
   * Remove every device file.
   * @returns {Promise<number>} how many devices were removed.
   */
  async reset() {
    const removed = this.devices.size
    this.devices.clear()
    this.persistedSeen.clear()
    const entries = await readdir(this.dir).catch(() => [])
    await Promise.all(entries
      .filter(name => name.endsWith('.json'))
      .map(name => this.#remove(join(this.dir, name))))
    return removed
  }

  /**
   * @param {string} file - absolute path to delete; a missing file is not an error.
   */
  async #remove(file) {
    try {
      await unlink(file)
    } catch (error) {
      if (/** @type {NodeJS.ErrnoException} */ (error).code !== 'ENOENT') throw error
    }
  }

  /**
   * @param {Record<string, any>} record - record to store durably.
   */
  async #persist(record) {
    await writeFileAtomic(join(this.dir, `${record.id}.json`), `${JSON.stringify(record)}\n`)
  }
}

/**
 * @param {unknown} value - parsed file content.
 * @returns {boolean} whether the value is a well-formed device record.
 */
function isRecord(value) {
  if (value === null || typeof value !== 'object' || Array.isArray(value)) return false
  const record = /** @type {Record<string, any>} */ (value)
  return typeof record.id === 'string' && /^[0-9a-f]{32}$/u.test(record.id)
    && typeof record.tokenHash === 'string' && /^[0-9a-f]{64}$/u.test(record.tokenHash)
    && typeof record.label === 'string' && typeof record.platform === 'string'
    && typeof record.createdAt === 'number' && typeof record.expiresAt === 'number'
    && typeof record.lastSeenAt === 'number'
}
