/**
 * Listen profiles: the one abstraction that lets Windows, Linux, Docker,
 * Synology DSM, fnOS and macOS share this plugin (CONTRACT.md §8).
 *
 * A profile answers three questions and nothing else:
 *  1. which concrete address the listener binds;
 *  2. which origin goes into the pairing QR code so the phone can dial it;
 *  3. which authorities DSH's `connection.trustedHosts` fence must accept.
 *
 * The three modes are the three product answers:
 *  - `lan` — the phone is on the same network. A non-loopback address needs TLS
 *    because the device token must not cross the network in clear text; a
 *    *private* address (RFC 1918 / ULA / CGNAT) may listen in plaintext, which is
 *    what a home NAS without a certificate wants and what the iOS client allows
 *    via `NSAllowsLocalNetworking`. A public address still requires TLS;
 *  - `overlay` — Tailscale/ZeroTier already encrypts the hop, so a plaintext
 *    listener on an overlay address is allowed (and refused on a LAN address);
 *  - `reverse-proxy` — the listener stays on loopback and the operator's Caddy/
 *    nginx terminates public TLS; the QR carries the public origin.
 *
 * This module is pure: no socket, no filesystem, no `process.platform`.
 */

import { isIP } from 'node:net'

import { classifyAddress, isPrivateLanAddress } from './netinfo.js'
import { isLoopbackAddress, isWildcardHost } from './util.js'

/** The three supported reachability modes. */
export const PROFILE_MODES = Object.freeze(['lan', 'overlay', 'reverse-proxy'])
/** TLS modes the profile model names; `managed` is reserved and rejected below. */
export const PROFILE_TLS_MODES = Object.freeze(['disabled', 'provided', 'managed'])

/** How many addresses one selection may listen on at once. */
export const MAX_LISTENERS = 8

/** Re-exported so a caller of this module can ask the same question. */
export { isPrivateLanAddress }

/** Safe defaults: loopback listener, no public origin. */
export const PROFILE_DEFAULTS = Object.freeze({
  mode: /** @type {const} */ ('lan'),
  bindAddress: '127.0.0.1',
  listenPort: 3445,
  publicOrigin: null,
  tls: Object.freeze({ mode: /** @type {const} */ ('disabled') }),
})

const TLS_DEFAULT_PORTS = Object.freeze({ 'http:': '80', 'https:': '443' })

/**
 * Render an authority (`host`, `host:port` or `[v6]:port`) the way WHATWG URL
 * reports it, which is also the spelling `connection.trustedHosts` validates.
 * @param {string} address - IPv4 or IPv6 literal.
 * @param {number} port - port to include.
 * @returns {string} the authority text.
 */
export function authorityText(address, port) {
  return isIP(address) === 6 ? `[${address}]:${String(port)}` : `${address}:${String(port)}`
}

/**
 * Parse and validate a public origin for reverse-proxy mode.
 * @param {unknown} value - candidate origin.
 * @returns {string} the normalized `https://host[:port]` origin, without a trailing slash.
 * @throws {Error} when the value is not an https origin a proxy could serve.
 */
export function parsePublicOrigin(value) {
  if (typeof value !== 'string' || value.trim() === '') {
    throw new Error('publicOrigin must be an absolute https origin such as https://dsh.example.com')
  }
  let url
  try {
    url = new URL(value.trim())
  } catch {
    throw new Error('publicOrigin must be an absolute https origin such as https://dsh.example.com')
  }
  if (url.protocol !== 'https:') {
    throw new Error('publicOrigin must use https: the reverse proxy terminates TLS for the phone')
  }
  if (url.username !== '' || url.password !== '') {
    throw new Error('publicOrigin must not carry credentials')
  }
  if (url.search !== '' || url.hash !== '' || (url.pathname !== '/' && url.pathname !== '')) {
    throw new Error('publicOrigin must be an origin only: no path, query or fragment')
  }
  if (url.hostname === '' || url.hostname === 'localhost' || isLoopbackAddress(url.hostname)) {
    throw new Error('publicOrigin must name the public address the phone dials, not loopback')
  }
  return url.origin
}

/**
 * Normalize a TLS block to the profile's `{mode}` shape.
 * @param {unknown} value - configured TLS block, a bare mode string, or undefined.
 * @returns {{mode: 'disabled'|'provided'}} the profile TLS block.
 * @throws {Error} for `managed`, which this version does not implement.
 */
export function resolveProfileTls(value) {
  const raw = typeof value === 'string' ? { mode: value } : value
  if (raw !== undefined && (raw === null || typeof raw !== 'object' || Array.isArray(raw))) {
    throw new Error('tls must be an object')
  }
  const mode = /** @type {Record<string, unknown>} */ (raw ?? {}).mode ?? 'disabled'
  if (mode === 'managed') {
    throw new Error('tls.mode "managed" is not implemented; provide certFile/keyFile (provided) or let the reverse proxy terminate TLS')
  }
  if (mode !== 'disabled' && mode !== 'provided') {
    throw new Error('tls.mode must be "disabled" or "provided"')
  }
  return Object.freeze({ mode })
}

/**
 * Resolve and validate one listen profile.
 * @param {object} input - profile facts.
 * @param {'lan'|'overlay'|'reverse-proxy'} [input.mode] - reachability mode.
 * @param {string} [input.bindAddress] - concrete IPv4/IPv6 literal to bind.
 * @param {number} [input.listenPort] - listener port; 0 asks the OS for one.
 * @param {string|null} [input.publicOrigin] - https origin served by the operator's proxy.
 * @param {unknown} [input.tls] - TLS block or mode.
 * @param {string} [input.trustedAuthority] - legacy `trustedAuthorities[0]` override for the pairing origin.
 * @param {string} [input.kind] - candidate kind from `netinfo`, when known.
 * @returns {Readonly<object>} the frozen profile, its origin and its trusted authorities.
 */
export function resolveProfile(input = {}) {
  const mode = input.mode ?? PROFILE_DEFAULTS.mode
  if (!PROFILE_MODES.includes(mode)) {
    throw new Error(`mode must be one of ${PROFILE_MODES.map((entry) => `"${entry}"`).join(', ')}`)
  }
  const bindAddress = input.bindAddress ?? PROFILE_DEFAULTS.bindAddress
  if (bindAddress === '*') {
    throw new Error('bindAddress must name one interface; 0.0.0.0, :: and * would expose the listener on every interface')
  }
  if (typeof bindAddress !== 'string' || isIP(bindAddress) === 0) {
    throw new Error('bindAddress must be one concrete IPv4 or IPv6 address literal')
  }
  if (bindAddress.includes('%')) {
    throw new Error('bindAddress must not carry a zone index; choose the address without %interface')
  }
  if (isWildcardHost(bindAddress)) {
    throw new Error('bindAddress must name one interface; 0.0.0.0, :: and * would expose the listener on every interface')
  }
  const listenPort = input.listenPort ?? PROFILE_DEFAULTS.listenPort
  if (typeof listenPort !== 'number' || !Number.isSafeInteger(listenPort) || listenPort < 0 || listenPort > 65_535) {
    throw new Error('listenPort must be an integer from 0 through 65535')
  }
  const tls = resolveProfileTls(input.tls)
  const loopback = isLoopbackAddress(bindAddress)

  let publicOrigin = null
  if (mode === 'reverse-proxy') {
    if (!loopback) {
      throw new Error('reverse-proxy mode keeps the listener on loopback; bindAddress must be 127.0.0.1 or ::1')
    }
    if (tls.mode !== 'disabled') {
      throw new Error('reverse-proxy mode terminates TLS in the operator\'s proxy; tls.mode must stay "disabled"')
    }
    if (input.publicOrigin === undefined || input.publicOrigin === null) {
      throw new Error('reverse-proxy mode requires publicOrigin: the https origin the phone dials')
    }
    publicOrigin = parsePublicOrigin(input.publicOrigin)
  } else if (input.publicOrigin !== undefined && input.publicOrigin !== null) {
    throw new Error('publicOrigin is only allowed in reverse-proxy mode')
  }

  if (mode === 'overlay') {
    if (loopback) {
      throw new Error('overlay mode requires a non-loopback bindAddress; use lan mode for a loopback listener')
    }
    if (tls.mode === 'disabled') {
      const kind = input.kind ?? classifyAddress(bindAddress)
      if (kind !== 'tailscale' && kind !== 'zerotier') {
        throw new Error('a plaintext overlay listener is only safe on a Tailscale or ZeroTier address; provide TLS for any other address')
      }
    }
  }
  if (mode === 'lan' && !loopback && tls.mode === 'disabled') {
    if (!isPrivateLanAddress(bindAddress)) {
      throw new Error('tls.mode "provided" is required for a public address; the device token must not cross the network in clear text. A plaintext listener is allowed only on a private address such as 192.168.x.x or 10.x.x.x')
    }
  }

  const pairAuthority = typeof input.trustedAuthority === 'string' && input.trustedAuthority !== ''
    ? input.trustedAuthority
    : undefined
  const origin = originWithPort({ mode, bindAddress, listenPort, publicOrigin, tls, pairAuthority }, listenPort)
  const authorities = []
  if (mode === 'reverse-proxy' && publicOrigin !== null) {
    const url = new URL(publicOrigin)
    const defaultPort = TLS_DEFAULT_PORTS[url.protocol] ?? ''
    authorities.push(url.port === '' || url.port === defaultPort ? url.hostname : `${url.hostname}:${url.port}`)
  } else if (!loopback) {
    authorities.push(authorityText(bindAddress, listenPort))
    if (pairAuthority !== undefined) {
      const pairHost = pairAuthority.replace(/:\d+$/u, '')
      if (pairHost !== bindAddress && pairHost !== `[${bindAddress}]`) authorities.push(pairAuthority)
    }
  }

  return Object.freeze({
    mode,
    bindAddress,
    listenPort,
    publicOrigin,
    tls,
    loopback,
    pairAuthority,
    origin,
    authorities: Object.freeze(authorities),
  })
}

/**
 * The origin a phone uses for a profile. Reverse-proxy mode answers the public
 * origin; every other mode answers the scheme plus the bound address, so a
 * loopback profile yields a loopback origin (only the host itself can dial it).
 * @param {object} profile - resolved profile.
 * @param {number} port - the port the listener actually holds.
 * @returns {string} `scheme://authority`, never with a trailing slash.
 */
export function originWithPort(profile, port) {
  if (profile.mode === 'reverse-proxy') return profile.publicOrigin
  const scheme = profile.tls.mode === 'provided' ? 'https:' : 'http:'
  const authority = profile.pairAuthority ?? authorityText(profile.bindAddress, port)
  return `${scheme}//${authority}`
}

/**
 * The authority list a selection adds to DSH's trusted-host fence.
 * @param {object} profile - resolved profile.
 * @returns {readonly string[]} bare `host[:port]` authorities.
 */
export function authoritiesFor(profile) {
  return profile.authorities
}

/**
 * Whether two profiles describe the same listener socket.
 * @param {object|undefined} left - first profile.
 * @param {object|undefined} right - second profile.
 * @returns {boolean} true when address, port and TLS material are unchanged.
 */
export function sameListener(left, right) {
  return left !== undefined && right !== undefined
    && left.bindAddress === right.bindAddress
    && left.listenPort === right.listenPort
    && left.tls.mode === right.tls.mode
}
