/**
 * Host reachability inventory: which addresses this machine can be reached on,
 * how each one is classified, and whether the platform can publish mDNS.
 *
 * Everything here is pure given its inputs (`interfaces`, `which`, `exists`), so
 * the tests drive it with a fixed interface table instead of the machine they
 * run on. `enumerateCandidates()` is the only function that reads the OS by
 * default, and it reads exactly `node:os.networkInterfaces()`.
 *
 * The classification mirrors CONTRACT.md §8: the plugin runs unmodified on
 * Windows, Linux, Docker, Synology DSM, fnOS and macOS; only the way the phone
 * finds the machine differs, so the profiles are derived from address ranges
 * and interface names rather than from `process.platform`.
 */

import { accessSync, constants as fsConstants } from 'node:fs'
import { networkInterfaces, hostname as osHostname } from 'node:os'
import { isIP } from 'node:net'
import { delimiter, join } from 'node:path'

/** Address kinds, most preferred first. Order is the default-selection order. */
export const ADDRESS_KINDS = Object.freeze(['tailscale', 'lan', 'zerotier', 'other', 'docker'])

/** Human-readable prefix per kind, used to build a candidate's label. */
const KIND_LABELS = Object.freeze({
  tailscale: 'Tailscale',
  lan: 'LAN',
  zerotier: 'ZeroTier',
  docker: 'Docker',
  other: 'Other',
})

/** Interface names that always mean a particular overlay or container bridge. */
const TAILSCALE_NAME = /^tailscale\d*$/u
const ZEROTIER_NAME = /^zt[0-9a-z]*$/u
const DOCKER_NAME = /^(?:docker\d*|br-[0-9a-f]+|veth[0-9a-z]+)$/u

/**
 * Parse a dotted-quad IPv4 address into its unsigned 32-bit value.
 * @param {string} address - IPv4 text.
 * @returns {number|undefined} the value, or undefined when the text is not IPv4.
 */
function ipv4Value(address) {
  if (isIP(address) !== 4) return undefined
  const parts = address.split('.')
  if (parts.length !== 4) return undefined
  let value = 0
  for (const part of parts) {
    const octet = Number(part)
    if (!Number.isInteger(octet) || octet < 0 || octet > 255) return undefined
    value = ((value << 8) | octet) >>> 0
  }
  return value
}

/**
 * Whether an IPv4 address lies in a CIDR block.
 * @param {string} address - IPv4 text.
 * @param {string} network - IPv4 network address.
 * @param {number} prefix - prefix length 0–32.
 * @returns {boolean} true when the address is inside the block.
 */
export function inIpv4Cidr(address, network, prefix) {
  const value = ipv4Value(address)
  const base = ipv4Value(network)
  if (value === undefined || base === undefined || prefix < 0 || prefix > 32) return false
  if (prefix === 0) return true
  const mask = (0xffffffff << (32 - prefix)) >>> 0
  return (value & mask) >>> 0 === (base & mask) >>> 0
}

/**
 * Expand a textual IPv6 address into eight 16-bit groups.
 * @param {string} address - IPv6 text, optionally with one `::` run.
 * @returns {number[]|undefined} eight groups, or undefined when unparsable.
 */
export function ipv6Groups(address) {
  let text = address
  const zoneAt = text.indexOf('%')
  if (zoneAt !== -1) text = text.slice(0, zoneAt)
  if (isIP(text) !== 6) return undefined
  const halves = text.split('::')
  if (halves.length > 2) return undefined
  /**
   * @param {string} half - one side of a potential `::`.
   * @returns {number[]|undefined} the groups that side contributes.
   */
  const parse = (half) => {
    /** @type {number[]} */
    const groups = []
    if (half === '') return groups
    for (const part of half.split(':')) {
      if (part.includes('.')) {
        const value = ipv4Value(part)
        if (value === undefined) return undefined
        groups.push((value >>> 16) & 0xffff, value & 0xffff)
        continue
      }
      if (!/^[0-9a-fA-F]{1,4}$/u.test(part)) return undefined
      groups.push(Number.parseInt(part, 16))
    }
    return groups
  }
  const head = parse(halves[0])
  const tail = halves.length === 2 ? parse(halves[1]) : []
  if (head === undefined || tail === undefined) return undefined
  const missing = 8 - head.length - tail.length
  if (missing < 0 || (halves.length === 1 && missing !== 0)) return undefined
  return [...head, ...new Array(missing).fill(0), ...tail]
}

/**
 * Whether an IPv6 address lies in a CIDR block.
 * @param {string} address - IPv6 text.
 * @param {string} network - IPv6 network text.
 * @param {number} prefix - prefix length 0–128.
 * @returns {boolean} true when the address is inside the block.
 */
export function inIpv6Cidr(address, network, prefix) {
  const groups = ipv6Groups(address)
  const base = ipv6Groups(network)
  if (groups === undefined || base === undefined || prefix < 0 || prefix > 128) return false
  let remaining = prefix
  for (let index = 0; index < 8 && remaining > 0; index += 1) {
    const bits = Math.min(remaining, 16)
    const mask = bits === 16 ? 0xffff : (0xffff << (16 - bits)) & 0xffff
    if ((groups[index] & mask) !== (base[index] & mask)) return false
    remaining -= bits
  }
  return true
}

/** Private IPv4 blocks a plaintext listener is allowed on. */
const PRIVATE_V4 = Object.freeze([
  '10.0.0.0/8',
  '172.16.0.0/12',
  '192.168.0.0/16',
  '169.254.0.0/16',
  '100.64.0.0/10',
])

/**
 * Whether an address stays inside a private network: loopback, RFC 1918,
 * link-local, CGNAT, or IPv6 ULA/link-local. A plaintext listener is allowed
 * only here, so a public address keeps the TLS requirement.
 * @param {string} address - IPv4 or IPv6 literal.
 * @returns {boolean} true when the address is private enough for a plaintext listener.
 */
export function isPrivateLanAddress(address) {
  if (typeof address !== 'string') return false
  if (address.startsWith('127.') || address === '::1') return true
  const family = isIP(address)
  if (family === 4) {
    return PRIVATE_V4.some((block) => {
      const [network, prefix] = block.split('/')
      return inIpv4Cidr(address, network, Number(prefix))
    })
  }
  if (family === 6) {
    return inIpv6Cidr(address, 'fc00::', 7) || inIpv6Cidr(address, 'fe80::', 10)
  }
  return false
}

/**
 * Classify one address by its value alone, ignoring the interface name.
 * @param {string} address - IPv4 or IPv6 text.
 * @returns {'tailscale'|'lan'|'zerotier'|'docker'|'other'} the kind.
 */
export function classifyAddress(address) {
  const family = isIP(address)
  if (family === 4) {
    // Tailscale hands out addresses from the CGNAT range (100.64.0.0/10).
    if (inIpv4Cidr(address, '100.64.0.0', 10)) return 'tailscale'
    // ZeroTier's default managed range, and the range DSM packages use.
    if (inIpv4Cidr(address, '10.147.0.0', 16)) return 'zerotier'
    // Docker's default bridge address pools are 172.17.0.0 through 172.31.255.255.
    if (inIpv4Cidr(address, '172.16.0.0', 12)) {
      const second = Number(address.split('.')[1])
      if (second >= 17 && second <= 31) return 'docker'
      return 'lan'
    }
    // APIPA link-local addresses are not reachable from a phone in practice.
    if (inIpv4Cidr(address, '169.254.0.0', 16)) return 'other'
    if (inIpv4Cidr(address, '10.0.0.0', 8)) return 'lan'
    if (inIpv4Cidr(address, '192.168.0.0', 16)) return 'lan'
    return 'other'
  }
  if (family === 6) {
    // Tailscale IPv6 prefix (fd7a:115c:a1e0::/48).
    if (inIpv6Cidr(address, 'fd7a:115c:a1e0::', 48)) return 'tailscale'
    // IPv6 link-local addresses need a zone index to be dialled.
    if (inIpv6Cidr(address, 'fe80::', 10)) return 'other'
    // Unique local addresses are the IPv6 equivalent of RFC 1918 space.
    if (inIpv6Cidr(address, 'fc00::', 7)) return 'lan'
    return 'other'
  }
  return 'other'
}

/**
 * Classify one interface address, letting the interface name confirm an overlay
 * or container bridge even when its range is unusual.
 * @param {string} interfaceName - `networkInterfaces()` key.
 * @param {string} address - IPv4 or IPv6 text.
 * @returns {'tailscale'|'lan'|'zerotier'|'docker'|'other'} the kind.
 */
export function classifyInterface(interfaceName, address) {
  const name = String(interfaceName).toLowerCase()
  const byValue = classifyAddress(address)
  if (TAILSCALE_NAME.test(name) && isIP(address) !== 0) return 'tailscale'
  if (ZEROTIER_NAME.test(name) && isIP(address) !== 0) return 'zerotier'
  if (DOCKER_NAME.test(name) && (byValue === 'docker' || byValue === 'lan')) return 'docker'
  return byValue
}

/**
 * Whether an address is loopback, wildcard, or otherwise unusable as a bind
 * candidate. Zone indices are stripped before the check; an IPv6 link-local
 * address is dropped because a phone cannot dial it without a zone index and
 * this plugin refuses zoned bind literals.
 * @param {string} address - address text.
 * @returns {boolean} true for loopback and wildcard literals.
 */
export function isUnreachableAddress(address) {
  let text = address
  const zoneAt = text.indexOf('%')
  if (zoneAt !== -1) text = text.slice(0, zoneAt)
  if (isIP(text) === 4) return text === '0.0.0.0' || text.startsWith('127.')
  if (isIP(text) === 6) {
    if (/^[0:]+$/u.test(text) || text === '::1' || text === '0:0:0:0:0:0:0:1') return true
    return inIpv6Cidr(text, 'fe80::', 10)
  }
  return true
}

/**
 * Normalize one `networkInterfaces()` entry's family field.
 * @param {string|number|undefined} family - `'IPv4'`, `'IPv6'`, 4 or 6.
 * @returns {4|6|undefined} the normalized family.
 */
function normalizeFamily(family) {
  if (family === 4 || family === 'IPv4') return 4
  if (family === 6 || family === 'IPv6') return 6
  return undefined
}

/**
 * Build a candidate's display label.
 * @param {'tailscale'|'lan'|'zerotier'|'docker'|'other'} kind - address kind.
 * @param {string} address - address text.
 * @param {string} interfaceName - interface name.
 * @returns {string} the label shown in the settings page.
 */
export function candidateLabel(kind, address, interfaceName) {
  return `${KIND_LABELS[kind] ?? KIND_LABELS.other} ${address} (${interfaceName})`
}

/**
 * Enumerate every non-loopback address a phone could dial.
 * @param {object} [options] - enumeration inputs.
 * @param {ReturnType<typeof networkInterfaces>} [options.interfaces] - interface table; defaults to the OS.
 * @returns {{address: string, family: 4|6, interface: string, kind: string, label: string}[]} candidates,
 *   ordered by kind preference and then by address, without duplicates.
 */
export function enumerateCandidates({ interfaces } = {}) {
  /** @type {{address: string, family: 4|6, interface: string, kind: string, label: string, private: boolean}[]} */
  const candidates = []
  const seen = new Set()
  let table = interfaces
  if (table === undefined) {
    // libuv throws ERR_SYSTEM_ERROR on some NAS kernels (a failed
    // `uv_interface_addresses`); an empty inventory is a better answer than
    // failing the management route that reports it.
    try {
      table = networkInterfaces()
    } catch {
      table = {}
    }
  }
  for (const [interfaceName, entries] of Object.entries(table ?? {})) {
    for (const entry of entries ?? []) {
      if (entry === undefined || entry === null || entry.internal === true) continue
      const family = normalizeFamily(entry.family)
      if (family === undefined) continue
      const zoneAt = typeof entry.address === 'string' ? entry.address.indexOf('%') : -1
      const address = zoneAt === -1 ? entry.address : entry.address.slice(0, zoneAt)
      if (typeof address !== 'string' || isUnreachableAddress(address)) continue
      const key = `${String(family)}:${address}`
      if (seen.has(key)) continue
      seen.add(key)
      const kind = classifyInterface(interfaceName, address)
      candidates.push({
        address,
        family,
        interface: interfaceName,
        kind,
        label: candidateLabel(kind, address, interfaceName),
        private: isPrivateLanAddress(address),
      })
    }
  }
  return candidates.sort(compareCandidates)
}

/**
 * Compare two candidates by kind preference, then IPv4 before IPv6, then text.
 * @param {{address: string, family: 4|6, kind: string}} left - first candidate.
 * @param {{address: string, family: 4|6, kind: string}} right - second candidate.
 * @returns {number} negative when the left candidate is preferred.
 */
export function compareCandidates(left, right) {
  const leftRank = ADDRESS_KINDS.indexOf(left.kind)
  const rightRank = ADDRESS_KINDS.indexOf(right.kind)
  const leftOrder = leftRank === -1 ? ADDRESS_KINDS.length : leftRank
  const rightOrder = rightRank === -1 ? ADDRESS_KINDS.length : rightRank
  if (leftOrder !== rightOrder) return leftOrder - rightOrder
  if (left.family !== right.family) return left.family - right.family
  return left.address.localeCompare(right.address)
}

/**
 * Pick the address the plugin binds when the operator has not chosen one.
 * Preference is Tailscale, LAN, ZeroTier, other, Docker, with IPv4 first.
 * @param {{address: string, family: 4|6, kind: string}[]} candidates - enumerated candidates.
 * @returns {{address: string, family: 4|6, interface: string, kind: string, label: string}|undefined} the preferred candidate.
 */
export function defaultCandidate(candidates) {
  return [...candidates].sort(compareCandidates)[0]
}

/**
 * Reduce an arbitrary host label to a single safe DNS label.
 * @param {string} value - raw hostname or label.
 * @returns {string} a lowercase label of 1–63 characters, never empty.
 */
export function sanitizeHostLabel(value) {
  const ascii = String(value ?? '').normalize('NFKD').replace(/[^\x20-\x7e]/gu, '')
  const label = ascii
    .toLowerCase()
    .replace(/[^a-z0-9-]+/gu, '-')
    .replace(/-+/gu, '-')
    .replace(/^-|-$/gu, '')
    .slice(0, 63)
    .replace(/-$/u, '')
  return label === '' ? 'dsh' : label
}

/**
 * Look for an executable on `PATH`, the way a shell would resolve it.
 * @param {string} command - executable name.
 * @param {object} [deps] - injectable environment.
 * @param {NodeJS.ProcessEnv} [deps.env] - environment supplying `PATH`.
 * @param {NodeJS.Platform} [deps.platform] - platform deciding `PATHEXT` handling.
 * @returns {boolean} true when an executable file exists on the path.
 */
export function commandInPath(command, { env = process.env, platform = process.platform } = {}) {
  const path = env.PATH ?? env.Path ?? ''
  const extensions = platform === 'win32'
    ? (env.PATHEXT ?? '.EXE;.CMD;.BAT').split(';').filter(Boolean)
    : ['']
  for (const directory of path.split(delimiter)) {
    if (directory === '') continue
    for (const extension of extensions) {
      try {
        accessSync(join(directory, `${command}${extension}`), fsConstants.X_OK)
        return true
      } catch {
        // Keep looking: an absent file is the normal case on most entries.
      }
    }
  }
  return false
}

/**
 * Decide whether this host can publish a DNS-SD service, and through which
 * provider.
 *
 * Delegation wins when a publisher CLI is installed (`avahi-publish-service` on
 * Linux and NAS distributions, `dns-sd` on macOS). The internal responder is
 * the fallback: it binds UDP 5353 itself, which fails when another responder
 * already owns the port, so a running avahi-daemon without its CLI is reported
 * as unavailable instead of silently colliding.
 * @param {object} [options] - detection inputs.
 * @param {NodeJS.Platform} [options.platform] - platform to decide the fallback.
 * @param {string} [options.hostname] - OS hostname, reduced to one DNS label.
 * @param {(command: string) => boolean} [options.which] - PATH lookup.
 * @param {(path: string) => boolean} [options.exists] - absolute-path existence check.
 * @returns {{available: boolean, provider: 'avahi'|'dns-sd'|'embedded'|null, label: string,
 *   hostname: string, reason: string|undefined}} the mDNS capability.
 */
export function detectMdns({
  platform = process.platform,
  hostname = osHostname(),
  which = (command) => commandInPath(command),
  exists = (path) => {
    try {
      accessSync(path)
      return true
    } catch {
      return false
    }
  },
} = {}) {
  const label = sanitizeHostLabel(hostname)
  const local = `${label}.local`
  if (which('avahi-publish-service')) {
    return { available: true, provider: 'avahi', label, hostname: local, reason: undefined }
  }
  if (which('dns-sd')) {
    return { available: true, provider: 'dns-sd', label, hostname: local, reason: undefined }
  }
  if (platform === 'linux' && exists('/run/avahi-daemon/socket')) {
    return {
      available: false,
      provider: null,
      label,
      hostname: local,
      reason: 'avahi-daemon owns UDP 5353 but avahi-publish-service is not on PATH; install avahi-utils',
    }
  }
  if (platform === 'darwin') {
    return {
      available: false,
      provider: null,
      label,
      hostname: local,
      reason: 'dns-sd is not on PATH (Xcode command line tools); macOS also needs Local Network permission for multicast',
    }
  }
  return { available: true, provider: 'embedded', label, hostname: local, reason: undefined }
}
