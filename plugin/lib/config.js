/**
 * dsh-ios-access configuration: the loader schema plus resolution into the
 * frozen, validated object `apply` uses.
 *
 * Every resource bound is a named field. `maxDevices: null` means unlimited and
 * is never replaced by a hidden constant: the device registry has no count
 * validation at all unless an operator names a cap.
 */

import { createHash } from 'node:crypto'
import { isIP } from 'node:net'
import { join, resolve, sep } from 'node:path'

import { sanitizeHostLabel } from './netinfo.js'
import { isPrivateLanAddress, MAX_LISTENERS, PROFILE_MODES, resolveProfile } from './proxyprofile.js'
import { isLoopbackAddress, isWildcardHost } from './util.js'

/** Loader-facing defaults; identical to `cordis.patch.yml`. */
export const DEFAULTS = Object.freeze({
  listenHost: '127.0.0.1',
  listenPort: 3445,
  lanMode: false,
  trustedAuthorities: [],
  tls: { mode: 'disabled' },
  pairingTtlMs: 120_000,
  deviceTtlMs: 7_776_000_000,
  sessionTtlMs: 28_800_000,
  maxDevices: null,
  maxSessions: 256,
  maxConnections: 256,
  maxBodyBytes: 167_772_160,
  requestTimeoutMs: 120_000,
  rateLimitWindowMs: 60_000,
  maxPairingAttempts: 8,
  maxRateLimitKeys: 512,
})

/**
 * Defaults for the reachability fields (CONTRACT.md §8). They are kept out of
 * {@link DEFAULTS} because that object mirrors the legacy loader schema exactly;
 * a profile selection additionally persists to `<stateDir>/settings.json` and
 * overrides these at boot.
 */
export const NETWORK_DEFAULTS = Object.freeze({
  mode: /** @type {const} */ ('lan'),
  bindAddress: '127.0.0.1',
  publicOrigin: null,
  mdns: Object.freeze({ enabled: false, label: null }),
})

/** Bounds the contract states for the pairing window (`POST /pairing/open`). */
export const PAIRING_TTL_MIN_MS = 10_000
export const PAIRING_TTL_MAX_MS = 600_000

/**
 * Read an integer field with a fallback and an inclusive range.
 * @param {unknown} value - configured value.
 * @param {string} name - field name for the diagnostic.
 * @param {number} fallback - default when the value is absent.
 * @param {number} minimum - smallest accepted value.
 * @param {number} [maximum] - largest accepted value.
 * @returns {number} the resolved integer.
 */
function integer(value, name, fallback, minimum, maximum = Number.MAX_SAFE_INTEGER) {
  const resolved = value ?? fallback
  if (typeof resolved !== 'number' || !Number.isSafeInteger(resolved) || resolved < minimum || resolved > maximum) {
    throw new Error(`${name} must be an integer from ${String(minimum)} through ${String(maximum)}`)
  }
  return resolved
}

/**
 * Resolve the TLS block: either plain HTTP on a loopback listener, or a
 * certificate and key pair for the LAN listener.
 * @param {unknown} value - configured `tls`.
 * @param {string} listenHost - resolved bind address.
 * @returns {{mode: 'disabled'}|{mode: 'provided', certFile: string, keyFile: string}} resolved TLS.
 */
function resolveTlsMaterial(value) {
  if (value !== undefined && (value === null || typeof value !== 'object' || Array.isArray(value))) {
    throw new Error('tls must be an object')
  }
  const tls = value ?? {}
  const mode = tls.mode ?? 'disabled'
  if (mode === 'disabled') {
    return Object.freeze({ mode })
  }
  if (mode === 'managed') {
    throw new Error('tls.mode "managed" is not implemented; provide certFile/keyFile or let a reverse proxy terminate TLS')
  }
  if (mode !== 'provided') throw new Error('tls.mode must be "disabled" or "provided"')
  const certFile = tls.certFile
  const keyFile = tls.keyFile
  if (typeof certFile !== 'string' || certFile === '') throw new Error('tls.certFile must be an absolute path')
  if (typeof keyFile !== 'string' || keyFile === '') throw new Error('tls.keyFile must be an absolute path')
  return Object.freeze({ mode, certFile: resolve(certFile), keyFile: resolve(keyFile) })
}

/**
 * Resolve the TLS block for the legacy (loopback-only plaintext) path.
 * @param {unknown} value - configured `tls`.
 * @param {string} listenHost - resolved bind address.
 * @returns {{mode: 'disabled'}|{mode: 'provided', certFile: string, keyFile: string}} resolved TLS.
 */
function resolveTls(value, listenHost) {
  const tls = resolveTlsMaterial(value)
  if (tls.mode === 'disabled' && !isLoopbackAddress(listenHost) && !isPrivateLanAddress(listenHost)) {
    throw new Error('tls.mode "disabled" is allowed only on a loopback or private LAN listenHost')
  }
  return tls
}

/**
 * Resolve the mDNS block: off by default, with a label derived from the OS
 * hostname when none is named.
 * @param {unknown} value - configured `mdns`.
 * @returns {{enabled: boolean, label: string|null}} frozen mDNS settings.
 */
function resolveMdns(value) {
  if (value === undefined || value === null) return NETWORK_DEFAULTS.mdns
  if (typeof value !== 'object' || Array.isArray(value)) throw new Error('mdns must be an object')
  const mdns = /** @type {Record<string, any>} */ (value)
  const enabled = mdns.enabled ?? NETWORK_DEFAULTS.mdns.enabled
  if (typeof enabled !== 'boolean') throw new Error('mdns.enabled must be a boolean')
  const label = mdns.label ?? NETWORK_DEFAULTS.mdns.label
  if (label !== null && (typeof label !== 'string' || label.trim() === '')) {
    throw new Error('mdns.label must be a non-empty string or null (null derives it from the OS hostname)')
  }
  return Object.freeze({ enabled, label: label === null ? null : sanitizeHostLabel(label) })
}

/**
 * Resolve the trusted-authority list: the authorities a client may use to
 * reach this listener, used for the pairing origin and the LAN-mode guard.
 * @param {unknown} value - configured `trustedAuthorities`.
 * @returns {readonly string[]} frozen authority strings.
 */
function resolveTrustedAuthorities(value) {
  if (value === undefined || value === null) return Object.freeze([])
  if (!Array.isArray(value) || value.some(entry => typeof entry !== 'string' || entry === '')) {
    throw new Error('trustedAuthorities must be an array of non-empty strings')
  }
  return Object.freeze([...value])
}

/**
 * The Host's stable identity, derived from its state directory.
 *
 * The path is normalized before hashing because Windows is case-insensitive and
 * accepts both separators: `C:\Dsh` and `c:/dsh` are the same directory but two
 * different hashes, and a changed identity makes every paired phone report
 * 「主机身份已变化」and ask to pair again. On POSIX paths `resolve` already returns
 * the canonical spelling, so the value does not move there.
 * @param {string} stateDir - resolved state directory.
 * @returns {string} 16 hex characters.
 */
function deriveInstanceId(stateDir) {
  let normalized = resolve(stateDir)
  if (normalized.length > 1 && normalized.endsWith(sep)) normalized = normalized.slice(0, -1)
  if (process.platform === 'win32') normalized = normalized.replace(/\\/gu, '/').toLowerCase()
  return createHash('sha256').update(normalized).digest('hex').slice(0, 16)
}

/**
 * Validate and normalize the plugin's row configuration.
 * @param {unknown} raw - configuration as the loader validated it (or test input).
 * @returns {Readonly<object>} resolved configuration, including derived paths and instanceId.
 */
export function resolveConfig(raw) {
  if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) throw new Error('ios-access config must be an object')
  const config = /** @type {Record<string, any>} */ (raw)

  if (typeof config.stateDir !== 'string' || config.stateDir === '') {
    throw new Error('stateDir must be a non-empty path')
  }
  const stateDir = resolve(config.stateDir)

  const listenHost = config.listenHost ?? DEFAULTS.listenHost
  if (typeof listenHost !== 'string' || isIP(listenHost) === 0) throw new Error('listenHost must be an IPv4 or IPv6 address literal')
  if (isWildcardHost(listenHost)) {
    throw new Error('listenHost must name one interface; binding every interface would expose the listener on the whole network')
  }
  const listenPort = integer(config.listenPort, 'listenPort', DEFAULTS.listenPort, 0, 65_535)
  const lanMode = config.lanMode ?? DEFAULTS.lanMode
  if (typeof lanMode !== 'boolean') throw new Error('lanMode must be a boolean')
  const trustedAuthorities = resolveTrustedAuthorities(config.trustedAuthorities)
  // The profile fields are the CONTRACT.md §8 spelling of "where the phone
  // finds this host". When any of them is present it owns the bind address and
  // the TLS decision; otherwise the legacy listenHost/lanMode pair is used and a
  // profile is derived from it, so existing configurations keep their meaning.
  const profileConfigured = config.mode !== undefined || config.bindAddress !== undefined
    || config.bindAddresses !== undefined || config.publicOrigin !== undefined
  /** @type {Readonly<object>[]} */
  let profiles
  /** @type {Readonly<object>} */
  let profile
  /** @type {Readonly<{mode: string, certFile?: string, keyFile?: string}>} */
  let tls
  /** @type {string} */
  let resolvedListenHost
  if (profileConfigured) {
    const mode = config.mode ?? NETWORK_DEFAULTS.mode
    if (!PROFILE_MODES.includes(mode)) {
      throw new Error(`mode must be one of ${PROFILE_MODES.map((entry) => `"${entry}"`).join(', ')}`)
    }
    const requested = Array.isArray(config.bindAddresses) && config.bindAddresses.length > 0
      ? config.bindAddresses
      : [config.bindAddress ?? (mode === 'reverse-proxy' ? '127.0.0.1' : DEFAULTS.listenHost)]
    if (requested.length > MAX_LISTENERS) {
      throw new Error(`at most ${String(MAX_LISTENERS)} addresses can be listened on at once`)
    }
    tls = resolveTlsMaterial(config.tls)
    profiles = requested.map((bindAddress, index) => resolveProfile({
      mode,
      bindAddress,
      listenPort,
      publicOrigin: config.publicOrigin ?? null,
      tls,
      // `trustedAuthorities[0]` stays a pairing-origin override in both
      // spellings, so resolving an already-resolved config is idempotent. It
      // belongs to the primary listener, not to every address.
      trustedAuthority: index === 0 ? trustedAuthorities[0] : undefined,
    }))
    profile = profiles.find((entry) => !entry.loopback) ?? profiles[0]
    resolvedListenHost = profile.bindAddress
  } else {
    // Exposing the listener on any non-loopback address is always explicit. A
    // private address may then run in plaintext (see `resolveTls`); a public one
    // still needs TLS, because the device token must not cross the internet in
    // clear text.
    if (lanMode && !isLoopbackAddress(listenHost) && trustedAuthorities.length === 0) {
      throw new Error('lanMode on a non-loopback listenHost requires the listener authority in trustedAuthorities')
    }
    if (!lanMode && !isLoopbackAddress(listenHost)) {
      throw new Error('a non-loopback listenHost requires lanMode: true')
    }
    tls = resolveTls(config.tls, listenHost)
    resolvedListenHost = listenHost
    profile = resolveProfile({
      mode: 'lan',
      bindAddress: listenHost,
      listenPort,
      publicOrigin: null,
      tls,
      trustedAuthority: trustedAuthorities[0],
    })
    profiles = [profile]
  }
  const mdns = resolveMdns(config.mdns)

  const deviceTtlMs = integer(config.deviceTtlMs, 'deviceTtlMs', DEFAULTS.deviceTtlMs, 1_000)
  const sessionTtlMs = integer(config.sessionTtlMs, 'sessionTtlMs', DEFAULTS.sessionTtlMs, 1_000, deviceTtlMs)

  // `null` (and an absent field) is the unlimited device registry; a number is an
  // operator-named cap. Nothing else substitutes for it.
  const maxDevices = config.maxDevices === undefined || config.maxDevices === null
    ? null
    : integer(config.maxDevices, 'maxDevices', 0, 1)

  return Object.freeze({
    stateDir,
    devicesDir: join(stateDir, 'devices'),
    pairingFile: join(stateDir, 'pairing.json'),
    settingsFile: join(stateDir, 'settings.json'),
    instanceId: deriveInstanceId(stateDir),
    listenHost: resolvedListenHost,
    listenPort,
    lanMode: profile.mode === 'lan' && !profile.loopback,
    mode: profile.mode,
    bindAddress: profile.bindAddress,
    publicOrigin: profile.publicOrigin,
    mdns,
    profile,
    profiles,
    trustedAuthorities,
    tls,
    pairingTtlMs: integer(config.pairingTtlMs, 'pairingTtlMs', DEFAULTS.pairingTtlMs, PAIRING_TTL_MIN_MS, PAIRING_TTL_MAX_MS),
    deviceTtlMs,
    sessionTtlMs,
    maxDevices,
    maxSessions: integer(config.maxSessions, 'maxSessions', DEFAULTS.maxSessions, 1),
    maxConnections: integer(config.maxConnections, 'maxConnections', DEFAULTS.maxConnections, 1),
    maxBodyBytes: integer(config.maxBodyBytes, 'maxBodyBytes', DEFAULTS.maxBodyBytes, 1_024),
    requestTimeoutMs: integer(config.requestTimeoutMs, 'requestTimeoutMs', DEFAULTS.requestTimeoutMs, 1_000),
    rateLimitWindowMs: integer(config.rateLimitWindowMs, 'rateLimitWindowMs', DEFAULTS.rateLimitWindowMs, 1_000),
    maxPairingAttempts: integer(config.maxPairingAttempts, 'maxPairingAttempts', DEFAULTS.maxPairingAttempts, 1),
    maxRateLimitKeys: integer(config.maxRateLimitKeys, 'maxRateLimitKeys', DEFAULTS.maxRateLimitKeys, 1),
  })
}

/**
 * Loader schema. This bundle ships no dependencies, so the schema is the
 * Standard Schema V1 contract cordis validates with (`~standard.validate`)
 * rather than a Schemastery graph. `cordis_inspect` reports such a Config as
 * `unsupported` instead of projecting a JSON Schema for it; the defaults above
 * are the readable source of truth.
 */
export const Config = Object.freeze({
  '~standard': Object.freeze({
    version: /** @type {const} */ (1),
    vendor: 'dsh-ios-access',
    /**
     * @param {unknown} raw - candidate configuration.
     * @returns {{value: object}|{issues: {message: string, path: (string|number)[]}[]}} the result.
     */
    validate(raw) {
      try {
        return { value: resolveConfig(raw) }
      } catch (error) {
        return { issues: [{ message: error instanceof Error ? error.message : String(error), path: [] }] }
      }
    },
  }),
})
