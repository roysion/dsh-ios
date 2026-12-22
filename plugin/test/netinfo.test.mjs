import assert from 'node:assert/strict'
import { test } from 'node:test'

import {
  ADDRESS_KINDS, classifyAddress, classifyInterface, commandInPath, compareCandidates,
  defaultCandidate, detectMdns, enumerateCandidates, inIpv4Cidr, inIpv6Cidr, ipv6Groups,
  isPrivateLanAddress, isUnreachableAddress, sanitizeHostLabel,
} from '../lib/netinfo.js'

/** A fixed interface table, so the suite never depends on the machine it runs on. */
const INTERFACES = {
  lo: [
    { address: '127.0.0.1', family: 'IPv4', internal: true },
    { address: '::1', family: 'IPv6', internal: true },
  ],
  eth0: [{ address: '192.168.1.9', family: 'IPv4', internal: false }],
  tailscale0: [{ address: '100.101.2.3', family: 'IPv4', internal: false }],
  zt0: [{ address: '10.147.20.5', family: 'IPv4', internal: false }],
  docker0: [{ address: '172.17.0.1', family: 'IPv4', internal: false }],
  'br-ab12cd34': [{ address: '172.18.0.1', family: 'IPv4', internal: false }],
  // An OpenWrt-style LAN bridge: `br-*`, but a private LAN address, not Docker.
  'br-lan': [{ address: '192.168.5.1', family: 'IPv4', internal: false }],
  en0: [{ address: 'fd00::1', family: 6, internal: false }],
  apipa0: [{ address: '169.254.3.4', family: 'IPv4', internal: false }],
  eth1: [{ address: 'fe80::1', family: 'IPv6', internal: false }],
}

/**
 * @param {string} address - address to look up.
 * @returns {object|undefined} the enumerated candidate.
 */
function candidate(address) {
  return enumerateCandidates({ interfaces: INTERFACES }).find((entry) => entry.address === address)
}

test('candidates exclude loopback and wildcard addresses', () => {
  const addresses = enumerateCandidates({ interfaces: INTERFACES }).map((entry) => entry.address)
  assert.equal(addresses.includes('127.0.0.1'), false)
  assert.equal(addresses.includes('::1'), false)
  assert.equal(addresses.includes('0.0.0.0'), false)
  assert.equal(addresses.includes('fe80::1'), false, 'IPv6 link-local needs a zone a phone cannot carry')
  assert.equal(addresses.length, 8)
  assert.deepEqual(enumerateCandidates({ interfaces: {} }), [])
})

test('address ranges and interface names classify the three deployment styles', () => {
  assert.equal(candidate('192.168.1.9').kind, 'lan')
  assert.equal(candidate('192.168.5.1').kind, 'lan', 'a br-lan bridge is LAN, not Docker')
  assert.equal(candidate('100.101.2.3').kind, 'tailscale')
  assert.equal(candidate('10.147.20.5').kind, 'zerotier')
  assert.equal(candidate('172.17.0.1').kind, 'docker')
  assert.equal(candidate('172.18.0.1').kind, 'docker')
  assert.equal(candidate('fd00::1').kind, 'lan')
  assert.equal(candidate('169.254.3.4').kind, 'other')
  assert.equal(candidate('fe80::1'), undefined)

  assert.equal(classifyAddress('100.63.255.255'), 'other')
  assert.equal(classifyAddress('100.64.0.0'), 'tailscale')
  assert.equal(classifyAddress('100.127.255.255'), 'tailscale')
  assert.equal(classifyAddress('100.128.0.0'), 'other')
  assert.equal(classifyAddress('10.147.1.1'), 'zerotier')
  assert.equal(classifyAddress('10.148.1.1'), 'lan')
  assert.equal(classifyAddress('172.16.5.5'), 'lan')
  assert.equal(classifyAddress('172.31.255.255'), 'docker')
  assert.equal(classifyAddress('172.32.0.1'), 'other')
  assert.equal(classifyAddress('192.168.0.1'), 'lan')
  assert.equal(classifyAddress('10.0.0.1'), 'lan')
  assert.equal(classifyAddress('fd7a:115c:a1e0::1'), 'tailscale')
  assert.equal(classifyAddress('fd00::1'), 'lan')
  assert.equal(classifyAddress('2001:db8::1'), 'other')
  assert.equal(classifyAddress('not-an-address'), 'other')

  assert.equal(classifyInterface('tailscale0', '10.0.0.9'), 'tailscale')
  assert.equal(classifyInterface('zt1234abcd', '192.168.9.9'), 'zerotier')
  assert.equal(classifyInterface('docker0', '192.168.9.9'), 'docker')
  assert.equal(classifyInterface('eth0', '192.168.9.9'), 'lan')
})

test('CIDR helpers match the documented ranges', () => {
  assert.equal(inIpv4Cidr('100.64.0.0', '100.64.0.0', 10), true)
  assert.equal(inIpv4Cidr('100.63.0.0', '100.64.0.0', 10), false)
  assert.equal(inIpv4Cidr('0.0.0.0', '10.0.0.0', 0), true)
  assert.equal(inIpv4Cidr('10.0.0.1', '10.0.0.0', 33), false)
  assert.equal(inIpv6Cidr('fd7a:115c:a1e0::1', 'fd7a:115c:a1e0::', 48), true)
  assert.equal(inIpv6Cidr('fd7a:115c:a1e1::1', 'fd7a:115c:a1e0::', 48), false)
  assert.deepEqual(ipv6Groups('::1'), [0, 0, 0, 0, 0, 0, 0, 1])
  assert.deepEqual(ipv6Groups('fd7a:115c:a1e0::1'), [0xfd7a, 0x115c, 0xa1e0, 0, 0, 0, 0, 1])
  assert.equal(ipv6Groups('::ffff:192.168.1.9')[6], 0xc0a8)
  assert.equal(ipv6Groups('nope'), undefined)
})

test('kind preference orders Tailscale, LAN, ZeroTier, other, Docker with IPv4 first', () => {
  const candidates = enumerateCandidates({ interfaces: INTERFACES })
  assert.deepEqual(candidates.map((entry) => entry.address), [
    '100.101.2.3',
    '192.168.1.9',
    '192.168.5.1',
    'fd00::1',
    '10.147.20.5',
    '169.254.3.4',
    '172.17.0.1',
    '172.18.0.1',
  ])
  assert.equal(new Set(candidates.map((entry) => entry.kind)).size, 5)
  assert.deepEqual([...new Set(candidates.map((entry) => entry.kind))].sort(), [...ADDRESS_KINDS].sort())
  assert.equal(defaultCandidate(candidates).address, '100.101.2.3')
  assert.equal(defaultCandidate([]), undefined)
  assert.equal(candidate('fd00::1').family, 6)
  assert.equal(candidate('fd00::1').kind, 'lan')
  assert.equal(
    compareCandidates({ kind: 'lan', family: 4, address: 'b' }, { kind: 'lan', family: 6, address: 'a' }),
    -2,
  )
})

test('candidates carry a readable label and the interface they belong to', () => {
  assert.deepEqual(candidate('100.101.2.3'), {
    address: '100.101.2.3',
    family: 4,
    interface: 'tailscale0',
    kind: 'tailscale',
    label: 'Tailscale 100.101.2.3 (tailscale0)',
    // CGNAT is a private range, so a plaintext listener is allowed there.
    private: true,
  })
  assert.equal(candidate('fd00::1').label, 'LAN fd00::1 (en0)')
  assert.equal(candidate('fd00::1').private, true)
  // A public address may not listen in plaintext.
  assert.equal(isPrivateLanAddress('8.8.8.8'), false)
  assert.equal(isPrivateLanAddress('2001:4860:4860::8888'), false)
  assert.equal(isPrivateLanAddress('127.0.0.1'), true)
  assert.equal(isPrivateLanAddress('169.254.3.4'), true)
})

test('a duplicated address is listed once', () => {
  const candidates = enumerateCandidates({
    interfaces: {
      eth0: [{ address: '192.168.1.9', family: 'IPv4' }],
      eth1: [{ address: '192.168.1.9', family: 'IPv4' }],
    },
  })
  assert.equal(candidates.length, 1)
  assert.equal(candidates[0].interface, 'eth0')
})

test('unreachable bind literals are recognised before enumeration', () => {
  assert.equal(isUnreachableAddress('127.0.0.1'), true)
  assert.equal(isUnreachableAddress('127.9.9.9'), true)
  assert.equal(isUnreachableAddress('0.0.0.0'), true)
  assert.equal(isUnreachableAddress('::'), true)
  assert.equal(isUnreachableAddress('::1'), true)
  assert.equal(isUnreachableAddress('fe80::1%eth0'), true)
  assert.equal(isUnreachableAddress('192.168.1.9'), false)
  assert.equal(isUnreachableAddress('fd00::1'), false)
  assert.equal(isUnreachableAddress('hostname'), true)
})

test('host labels are reduced to one safe DNS label', () => {
  assert.equal(sanitizeHostLabel('My NAS.local'), 'my-nas-local')
  assert.equal(sanitizeHostLabel('ds-★-01'), 'ds-01')
  assert.equal(sanitizeHostLabel(''), 'dsh')
  assert.equal(sanitizeHostLabel('-'.repeat(4)), 'dsh')
  assert.equal(sanitizeHostLabel('a'.repeat(120)).length, 63)
  assert.match(sanitizeHostLabel('Synology DiskStation 920+'), /^[a-z0-9-]+$/u)
})

test('mDNS detection prefers a publisher CLI and explains the fallback', () => {
  const available = detectMdns({
    platform: 'linux',
    hostname: 'NAS',
    which: (command) => command === 'avahi-publish-service',
    exists: () => false,
  })
  assert.deepEqual(available, { available: true, provider: 'avahi', label: 'nas', hostname: 'nas.local', reason: undefined })

  const mac = detectMdns({
    platform: 'darwin',
    hostname: 'MacBook-Pro',
    which: (command) => command === 'dns-sd',
    exists: () => false,
  })
  assert.equal(mac.provider, 'dns-sd')
  assert.equal(mac.hostname, 'macbook-pro.local')

  const avahiDaemonOnly = detectMdns({
    platform: 'linux',
    hostname: 'nas',
    which: () => false,
    exists: (path) => path === '/run/avahi-daemon/socket',
  })
  assert.equal(avahiDaemonOnly.available, false)
  assert.match(avahiDaemonOnly.reason, /avahi-utils/u)

  const macWithoutCli = detectMdns({ platform: 'darwin', hostname: 'mac', which: () => false, exists: () => false })
  assert.equal(macWithoutCli.available, false)
  assert.match(macWithoutCli.reason, /Local Network/u)

  const plainLinux = detectMdns({ platform: 'linux', hostname: 'host', which: () => false, exists: () => false })
  assert.equal(plainLinux.available, true)
  assert.equal(plainLinux.provider, 'embedded')

  const windows = detectMdns({ platform: 'win32', hostname: 'DESKTOP-1', which: () => false, exists: () => false })
  assert.equal(windows.provider, 'embedded')
  assert.equal(windows.hostname, 'desktop-1.local')
})

test('PATH lookup is injectable and platform aware', () => {
  assert.equal(commandInPath('node', { env: { PATH: process.env.PATH ?? '' }, platform: 'linux' }), true)
  assert.equal(commandInPath('definitely-not-a-command', { env: { PATH: '/nonexistent' }, platform: 'linux' }), false)
  assert.equal(commandInPath('x', { env: { PATH: '' }, platform: 'win32' }), false)
})
