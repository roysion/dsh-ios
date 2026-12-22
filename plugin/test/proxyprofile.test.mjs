import assert from 'node:assert/strict'
import { test } from 'node:test'

import {
  PROFILE_DEFAULTS, PROFILE_MODES, PROFILE_TLS_MODES, authoritiesFor, isPrivateLanAddress, originWithPort,
  parsePublicOrigin, resolveProfile, sameListener,
} from '../lib/proxyprofile.js'

const TLS = { mode: 'provided', certFile: '/etc/dsh/cert.pem', keyFile: '/etc/dsh/key.pem' }

test('the default profile is a loopback listener with no public origin', () => {
  const profile = resolveProfile()
  assert.equal(profile.mode, 'lan')
  assert.equal(profile.bindAddress, '127.0.0.1')
  assert.equal(profile.listenPort, 3445)
  assert.equal(profile.publicOrigin, null)
  assert.equal(profile.loopback, true)
  assert.equal(profile.tls.mode, 'disabled')
  assert.equal(profile.origin, 'http://127.0.0.1:3445')
  assert.deepEqual([...profile.authorities], [], 'loopback needs no trusted-host entry')
  assert.deepEqual(PROFILE_DEFAULTS, {
    mode: 'lan', bindAddress: '127.0.0.1', listenPort: 3445, publicOrigin: null, tls: { mode: 'disabled' },
  })
  assert.deepEqual([...PROFILE_MODES], ['lan', 'overlay', 'reverse-proxy'])
  assert.deepEqual([...PROFILE_TLS_MODES], ['disabled', 'provided', 'managed'])
  assert.equal(Object.isFrozen(profile), true)
})

test('a bind address must be one concrete literal, never a wildcard', () => {
  assert.throws(() => resolveProfile({ bindAddress: '0.0.0.0' }), /one interface/u)
  assert.throws(() => resolveProfile({ bindAddress: '::' }), /one interface/u)
  assert.throws(() => resolveProfile({ bindAddress: '*' }), /one interface/u)
  assert.throws(() => resolveProfile({ bindAddress: 'dsh.local' }), /concrete IPv4 or IPv6/u)
  assert.throws(() => resolveProfile({ bindAddress: '' }), /concrete IPv4 or IPv6/u)
  assert.throws(() => resolveProfile({ bindAddress: 'fe80::1%eth0' }), /zone index/u)
  assert.equal(resolveProfile({ bindAddress: 'fd00::1', mode: 'overlay', tls: { mode: 'provided', certFile: '/c', keyFile: '/k' } }).origin, 'https://[fd00::1]:3445')
})

test('LAN mode allows plaintext on a private address and needs TLS on a public one', () => {
  // Private (RFC 1918) addresses may run without a certificate: this is the
  // home-NAS case, and the iOS client allows it through NSAllowsLocalNetworking.
  const plaintext = resolveProfile({ mode: 'lan', bindAddress: '192.168.1.9' })
  assert.equal(plaintext.tls.mode, 'disabled')
  assert.equal(plaintext.origin, 'http://192.168.1.9:3445')
  assert.equal(isPrivateLanAddress('192.168.1.9'), true)
  assert.equal(isPrivateLanAddress('10.1.2.3'), true)
  assert.equal(isPrivateLanAddress('100.64.0.7'), true)
  assert.equal(isPrivateLanAddress('fd00::1'), true)
  assert.equal(isPrivateLanAddress('8.8.8.8'), false)
  assert.equal(isPrivateLanAddress('2001:4860:4860::8888'), false)
  assert.throws(
    () => resolveProfile({ mode: 'lan', bindAddress: '8.8.8.8' }),
    /device token must not cross the network in clear text/u,
  )
  const secured = resolveProfile({ mode: 'lan', bindAddress: '192.168.1.9', tls: TLS })
  assert.equal(secured.tls.mode, 'provided')
  assert.equal(secured.origin, 'https://192.168.1.9:3445')
  assert.deepEqual([...secured.authorities], ['192.168.1.9:3445'])
  assert.equal(secured.loopback, false)
})

test('overlay mode allows plaintext only on an overlay address', () => {
  const tailscale = resolveProfile({ mode: 'overlay', bindAddress: '100.101.2.3' })
  assert.equal(tailscale.origin, 'http://100.101.2.3:3445')
  assert.equal(tailscale.tls.mode, 'disabled')
  const zerotier = resolveProfile({ mode: 'overlay', bindAddress: '10.147.20.5' })
  assert.equal(zerotier.origin, 'http://10.147.20.5:3445')
  assert.throws(
    () => resolveProfile({ mode: 'overlay', bindAddress: '192.168.1.9' }),
    /only safe on a Tailscale or ZeroTier address/u,
  )
  assert.throws(() => resolveProfile({ mode: 'overlay', bindAddress: '127.0.0.1' }), /non-loopback/u)
  // An unusual overlay range is accepted once TLS carries the hop.
  const wireguard = resolveProfile({ mode: 'overlay', bindAddress: '10.99.0.2', tls: TLS })
  assert.equal(wireguard.origin, 'https://10.99.0.2:3445')
  // A known overlay kind from the candidate list decides without re-parsing.
  assert.throws(
    () => resolveProfile({ mode: 'overlay', bindAddress: '192.168.1.9', kind: 'lan' }),
    /only safe/u,
  )
  assert.equal(resolveProfile({ mode: 'overlay', bindAddress: '10.0.0.8', kind: 'tailscale' }).mode, 'overlay')
})

test('reverse-proxy mode keeps loopback and carries the public https origin', () => {
  const profile = resolveProfile({
    mode: 'reverse-proxy',
    bindAddress: '127.0.0.1',
    publicOrigin: 'https://dsh.example.com/',
  })
  assert.equal(profile.origin, 'https://dsh.example.com')
  assert.equal(profile.publicOrigin, 'https://dsh.example.com')
  assert.deepEqual([...authoritiesFor(profile)], ['dsh.example.com'])
  assert.equal(originWithPort(profile, 3445), 'https://dsh.example.com')
  assert.equal(
    resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://dsh.example.com:8443' }).origin,
    'https://dsh.example.com:8443',
  )
  assert.deepEqual(
    [...authoritiesFor(resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://dsh.example.com:8443' }))],
    ['dsh.example.com:8443'],
  )
  assert.equal(
    resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://DSH.Example.com' }).origin,
    'https://dsh.example.com',
    'the origin is normalized through WHATWG parsing',
  )
})

test('invalid public origins are refused', () => {
  assert.throws(() => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'http://dsh.example.com' }), /must use https/u)
  assert.throws(() => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://dsh.example.com/app' }), /origin only/u)
  assert.throws(() => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://dsh.example.com?x=1' }), /origin only/u)
  assert.throws(() => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://user:pw@dsh.example.com' }), /credentials/u)
  assert.throws(() => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://127.0.0.1' }), /not loopback/u)
  assert.throws(() => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'not a url' }), /absolute https origin/u)
  assert.throws(() => resolveProfile({ mode: 'reverse-proxy' }), /requires publicOrigin/u)
  assert.throws(() => parsePublicOrigin(undefined), /absolute https origin/u)
})

test('the profile mode decides which fields are legal', () => {
  assert.throws(() => resolveProfile({ mode: 'lan', bindAddress: '192.168.1.9', publicOrigin: 'https://x.example.com' }), /only allowed in reverse-proxy/u)
  assert.throws(() => resolveProfile({ mode: 'carrier-pigeon' }), /mode must be one of/u)
  assert.throws(
    () => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://x.example.com', bindAddress: '192.168.1.9' }),
    /loopback/u,
  )
  assert.throws(
    () => resolveProfile({ mode: 'reverse-proxy', publicOrigin: 'https://x.example.com', tls: TLS }),
    /tls\.mode must stay "disabled"/u,
  )
  assert.throws(() => resolveProfile({ mode: 'lan', tls: { mode: 'managed' } }), /not implemented/u)
  assert.throws(() => resolveProfile({ tls: { mode: 'weird' } }), /tls\.mode must be/u)
  assert.throws(() => resolveProfile({ mode: 'lan', listenPort: 70_000 }), /listenPort/u)
  assert.throws(() => resolveProfile({ mode: 'lan', listenPort: 1.5 }), /listenPort/u)
})

test('a legacy trusted authority becomes the pairing authority', () => {
  const profile = resolveProfile({
    mode: 'lan',
    bindAddress: '192.168.1.9',
    publicOrigin: null,
    tls: TLS,
    trustedAuthority: 'nas.local:3445',
  })
  assert.equal(profile.origin, 'https://nas.local:3445')
  assert.deepEqual([...profile.authorities], ['192.168.1.9:3445', 'nas.local:3445'])
  assert.equal(originWithPort(profile, 4000), 'https://nas.local:3445')
})

test('port 0 is kept for the caller to replace with the bound port', () => {
  const profile = resolveProfile({ listenPort: 0 })
  assert.equal(profile.listenPort, 0)
  assert.equal(originWithPort(profile, 4001), 'http://127.0.0.1:4001')
})

test('sameListener compares the socket, not the reachability story', () => {
  const a = resolveProfile({ mode: 'lan', bindAddress: '192.168.1.9', listenPort: 3445, tls: TLS })
  const b = resolveProfile({ mode: 'lan', bindAddress: '192.168.1.9', listenPort: 3445, tls: TLS })
  assert.equal(sameListener(a, b), true)
  assert.equal(sameListener(a, resolveProfile({ mode: 'lan', bindAddress: '127.0.0.1', listenPort: 3445 })), false)
  assert.equal(sameListener(undefined, a), false)
})
