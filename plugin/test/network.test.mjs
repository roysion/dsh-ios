import assert from 'node:assert/strict'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { request as httpRequest } from 'node:http'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { test } from 'node:test'

import { resolveConfig } from '../lib/config.js'
import { SETTINGS_VERSION, createTrustedHostsAdapter, loadSettings, saveSettings } from '../lib/netcontrol.js'
import { resolveProfile } from '../lib/proxyprofile.js'
import { handleManagement } from '../lib/routes.js'
import { createListenerManager, createRuntime } from '../index.mjs'
import { fakeRequest, fakeResponse, quietLogger, startAccess } from './harness.mjs'

const OWNER = { principal: { kind: 'owner' } }

/** Logger for tests that deliberately trigger a warning. */
const silentLogger = { info: () => {}, warn: () => {}, error: () => {} }

/** Candidates a test host pretends to have: one LAN, one Tailscale, one ZeroTier. */
const CANDIDATES = [
  {
    address: '192.168.1.9', family: 4, interface: 'eth0', kind: 'lan',
    label: 'LAN 192.168.1.9 (eth0)', private: true,
  },
  {
    address: '100.101.2.3', family: 4, interface: 'tailscale0', kind: 'tailscale',
    label: 'Tailscale 100.101.2.3 (tailscale0)',
  },
  {
    address: '10.147.20.5', family: 4, interface: 'zt0', kind: 'zerotier',
    label: 'ZeroTier 10.147.20.5 (zt0)',
  },
]

/** mDNS capability a test host pretends to have. */
const MDNS = Object.freeze({ available: true, provider: 'embedded', label: 'dsh', hostname: 'dsh.local' })

/**
 * Call one management route against a running harness.
 * @param {object} harness - running harness.
 * @param {object} options - request facts.
 * @returns {Promise<any>} the recorded response.
 */
async function management(harness, options) {
  const response = fakeResponse()
  const peer = 'peer' in options ? options.peer : OWNER
  await handleManagement(harness.app, fakeRequest(options), response, peer)
  return response
}

/**
 * @param {object} harness - running harness.
 * @param {object} body - selection body.
 * @returns {Promise<any>} the recorded response.
 */
function select(harness, body) {
  return management(harness, {
    method: 'POST',
    url: '/api/ios-access/network/select',
    headers: { 'content-type': 'application/json' },
    body,
  })
}

/**
 * A publisher double that records lifecycle calls.
 * @returns {object} the factory plus its instances.
 */
function fakePublisherFactory() {
  const instances = []
  const factory = (options) => {
    const publisher = {
      options,
      started: false,
      disposed: false,
      records: () => [],
      announce: () => {},
      async start() { publisher.started = true },
      async dispose() { publisher.disposed = true },
    }
    instances.push(publisher)
    return publisher
  }
  return { factory, instances }
}

test('network state is a loopback-owner route with candidates, profile, mDNS and trust', async () => {
  const harness = await startAccess({}, { network: { interfaces: () => CANDIDATES, detect: () => MDNS } })
  try {
    const remote = await management(harness, { url: '/api/ios-access/network', remoteAddress: '192.168.1.30' })
    assert.equal(remote.status, 403)
    assert.equal(remote.json().error, 'NOT_LOOPBACK')

    const response = await management(harness, { url: '/api/ios-access/network' })
    assert.equal(response.status, 200)
    const state = response.json()
    assert.equal(state.candidates.length, 3)
    assert.equal(state.profile.mode, 'lan')
    assert.equal(state.profile.bindAddress, '127.0.0.1')
    assert.deepEqual(state.profile.tls, { mode: 'disabled' })
    assert.equal(state.origin, `http://127.0.0.1:${String(harness.app.listen.port)}`)
    assert.equal(state.mdns.enabled, false)
    assert.equal(state.mdns.running, false)
    assert.equal(state.mdns.available, true)
    assert.equal(state.mdns.hostname, 'dsh.local')
    assert.deepEqual(state.trustedHosts.required, [])
    assert.equal(state.trustedHosts.applied, true, 'a loopback profile needs no fence entry')
    assert.equal(state.trustedHosts.restartRequired, false)
    assert.equal(state.trustedHosts.note, undefined)

    const health = (await management(harness, { url: '/api/ios-access/health' })).json()
    assert.equal(health.listen.mode, 'lan')
    assert.equal(health.listen.bindAddress, '127.0.0.1')
    assert.equal(health.listen.mdns, false)
  } finally {
    await harness.close()
  }
})

test('an invalid selection is refused without touching the listener', async () => {
  const harness = await startAccess({}, { network: { interfaces: () => CANDIDATES, detect: () => MDNS } })
  try {
    const port = harness.app.listen.port
    const cases = [
      [{ mode: 'overlay', bindAddress: '192.168.1.9' }, /only safe on a Tailscale or ZeroTier/u],
      [{ mode: 'lan', bindAddress: '10.99.99.99' }, /not an address of this host/u],
      [{ mode: 'lan', bindAddress: '8.8.8.8' }, /not an address of this host/u],
      [{ mode: 'lan', bindAddresses: ['127.0.0.1', '10.99.99.99'] }, /not an address of this host/u],
      [{ mode: 'lan', bindAddresses: [] }, /at least one address/u],
      [{ mode: 'lan', bindAddresses: ['127.0.0.1', '127.0.0.1', ''] }, /non-empty address literals/u],
      [{ mode: 'reverse-proxy', publicOrigin: 'http://dsh.example.com' }, /must use https/u],
      [{ mode: 'reverse-proxy' }, /requires publicOrigin/u],
      [{ mode: 'carrier-pigeon' }, /mode must be one of/u],
      [{ mode: 'lan', bindAddress: '0.0.0.0' }, /not an address of this host|one interface/u],
      [{ mode: 'lan', bindAddress: '127.0.0.1', publicOrigin: 'https://dsh.example.com' }, /only allowed in reverse-proxy/u],
    ]
    for (const [body, pattern] of cases) {
      const response = await select(harness, body)
      assert.equal(response.status, 400, JSON.stringify(body))
      assert.equal(response.json().error, 'BAD_REQUEST')
      assert.match(response.json().message, pattern)
    }
    assert.equal(harness.app.listen.port, port)
    assert.equal(harness.app.network.profile.mode, 'lan')
    assert.equal(await loadSettings(harness.app.config.settingsFile, quietLogger), undefined)
  } finally {
    await harness.close()
  }
})

test('selecting an overlay address rewrites the pairing origin and the fence', async () => {
  const harness = await startAccess({}, {
    network: { interfaces: () => CANDIDATES, detect: () => MDNS },
    rebind: async (profile) => ({ host: profile.bindAddress, port: 4002 }),
  })
  try {
    const response = await select(harness, { mode: 'overlay', bindAddress: '100.101.2.3' })
    assert.equal(response.status, 200)
    const state = response.json()
    assert.equal(state.ok, true)
    assert.equal(state.profile.mode, 'overlay')
    assert.equal(state.profile.bindAddress, '100.101.2.3')
    assert.equal(state.origin, 'http://100.101.2.3:4002')
    assert.equal(state.pairOrigin, 'http://100.101.2.3:4002')
    assert.deepEqual(state.trustedHosts.required, ['100.101.2.3:4002'])
    assert.equal(state.trustedHosts.restartRequired, true, 'the harness has no live connection service')
    assert.match(state.trustedHosts.note, /restart DSH/u)
    assert.equal(harness.app.listen.host, '100.101.2.3')

    const pairing = (await management(harness, {
      method: 'POST',
      url: '/api/ios-access/pairing/open',
      headers: { 'content-type': 'application/json' },
      body: {},
    })).json()
    assert.equal(pairing.origin, 'http://100.101.2.3:4002')
    const encoded = new URLSearchParams(pairing.pairUrl.split('?')[1]).get('o')
    assert.equal(Buffer.from(String(encoded), 'base64url').toString('utf8'), 'http://100.101.2.3:4002')

    const saved = await loadSettings(harness.app.config.settingsFile, quietLogger)
    assert.deepEqual(saved, { mode: 'overlay', bindAddresses: ['100.101.2.3'], publicOrigin: null })
    assert.deepEqual(state.listeners.map((entry) => entry.bindAddress), ['100.101.2.3'])
    assert.equal(state.listeners[0].origin, 'http://100.101.2.3:4002')
    const text = JSON.parse(await readFile(harness.app.config.settingsFile, 'utf8'))
    assert.equal(text.version, SETTINGS_VERSION)
    assert.equal(text.profile.mode, 'overlay')
    assert.equal(text.profile.listeners[0].bindAddress, '100.101.2.3')
    assert.equal(typeof text.updatedAt, 'number')
  } finally {
    await harness.close()
  }
})

test('a reverse-proxy profile puts the public origin in the QR and keeps loopback', async () => {
  const harness = await startAccess({}, {
    network: { interfaces: () => CANDIDATES, detect: () => MDNS },
    rebind: async (profile) => ({ host: profile.bindAddress, port: 4003 }),
  })
  try {
    const response = await select(harness, {
      mode: 'reverse-proxy',
      bindAddress: '127.0.0.1',
      publicOrigin: 'https://dsh.example.com',
    })
    assert.equal(response.status, 200)
    const state = response.json()
    assert.equal(state.profile.mode, 'reverse-proxy')
    assert.equal(state.profile.publicOrigin, 'https://dsh.example.com')
    assert.equal(state.profile.tls.mode, 'disabled')
    assert.equal(state.origin, 'https://dsh.example.com')
    assert.deepEqual(state.trustedHosts.required, ['dsh.example.com'])

    const pairing = (await management(harness, {
      method: 'POST',
      url: '/api/ios-access/pairing/open',
      headers: { 'content-type': 'application/json' },
      body: {},
    })).json()
    assert.equal(pairing.origin, 'https://dsh.example.com')
    const encodedOrigin = new URLSearchParams(pairing.pairUrl.split('?')[1]).get('o')
    assert.equal(Buffer.from(String(encodedOrigin), 'base64url').toString('utf8'), 'https://dsh.example.com')
  } finally {
    await harness.close()
  }
})

test('a selection rebinds the real listener and the new port reaches the API', async () => {
  const harness = await startAccess({}, { network: { interfaces: () => CANDIDATES, detect: () => MDNS } })
  try {
    const before = harness.app.listen.port
    const response = await management(harness, {
      method: 'POST',
      url: '/api/ios-access/network/select',
      headers: { 'content-type': 'application/json' },
      body: { mode: 'lan', bindAddress: '127.0.0.1' },
    })
    assert.equal(response.status, 200)
    const state = response.json()
    const bound = harness.app.server.address().port
    assert.equal(state.listen.port, bound)
    assert.equal(state.origin, `http://127.0.0.1:${String(bound)}`)
    assert.equal(harness.app.listen.port, bound)
    assert.notEqual(harness.app.server, undefined)

    const health = await fetch(`http://127.0.0.1:${String(bound)}/ios/health`)
    assert.equal(health.status, 200, 'the rebound listener answers the client API')
    assert.equal((await health.json()).ok, true)
    assert.equal(typeof before, 'number')
  } finally {
    await harness.close()
  }
})

test('mDNS restarts on selection and stays off for reverse-proxy', async () => {
  const { factory, instances } = fakePublisherFactory()
  const harness = await startAccess({ mdns: { enabled: true } }, {
    network: { interfaces: () => CANDIDATES, detect: () => MDNS, publisherFactory: factory },
    rebind: async (profile) => ({ host: profile.bindAddress, port: 4004 }),
  })
  try {
    await harness.app.network.start()
    assert.equal(instances.length, 0, 'a loopback profile has nothing to advertise')
    const initial = (await management(harness, { url: '/api/ios-access/network' })).json()
    assert.equal(initial.mdns.enabled, true)
    assert.equal(initial.mdns.selected, false)
    assert.match(initial.mdns.reason, /loopback profile/u)

    const overlay = await select(harness, { mode: 'overlay', bindAddress: '100.101.2.3' })
    assert.equal(overlay.status, 200)
    assert.equal(instances.length, 1)
    assert.equal(instances[0].started, true)
    const advertisement = instances[0].options.advertisement()
    assert.deepEqual(advertisement.txt, { v: 1, iid: harness.app.config.instanceId, name: 'dsh' })
    assert.equal(advertisement.port, 4004)
    assert.equal(advertisement.address, '100.101.2.3')
    const advertised = (await management(harness, { url: '/api/ios-access/network' })).json()
    assert.equal(advertised.mdns.selected, true)
    assert.equal(advertised.mdns.running, true)

    const reverse = await select(harness, { mode: 'reverse-proxy', publicOrigin: 'https://dsh.example.com' })
    assert.equal(reverse.status, 200)
    const reverseState = reverse.json()
    assert.equal(reverseState.mdns.selected, false)
    assert.equal(reverseState.mdns.running, false)
    assert.match(reverseState.mdns.reason, /public origin/u)
    assert.equal(instances[0].disposed, true, 'the overlay advertisement is withdrawn')
    assert.equal(instances.length, 1, 'reverse-proxy mode publishes nothing')
  } finally {
    await harness.app.network.dispose()
    await harness.close()
  }
})

test('a rebind failure restores the profile and reports REBIND_FAILED', async () => {
  const harness = await startAccess({}, {
    network: { interfaces: () => CANDIDATES, detect: () => MDNS },
    rebind: async () => {
      throw new Error('EADDRINUSE: address already in use')
    },
  })
  try {
    const response = await select(harness, { mode: 'overlay', bindAddress: '100.101.2.3' })
    assert.equal(response.status, 409)
    assert.equal(response.json().error, 'REBIND_FAILED')
    assert.match(response.json().message, /EADDRINUSE/u)
    assert.equal(harness.app.network.profile.mode, 'lan')
    assert.equal(harness.app.network.profile.bindAddress, '127.0.0.1')
  } finally {
    await harness.close()
  }
})

test('several addresses can be listened on at once', async () => {
  const harness = await startAccess({}, {
    network: { interfaces: () => CANDIDATES, detect: () => MDNS },
    rebind: async (profile) => ({ host: profile.bindAddress, port: 4100 }),
  })
  try {
    const response = await select(harness, { mode: 'lan', bindAddresses: ['192.168.1.9', '127.0.0.1'] })
    assert.equal(response.status, 200)
    const state = response.json()
    assert.deepEqual(state.listeners.map((entry) => entry.bindAddress), ['192.168.1.9', '127.0.0.1'])
    assert.deepEqual(
      state.listeners.map((entry) => entry.origin),
      ['http://192.168.1.9:4100', 'http://127.0.0.1:4100'],
    )
    // The primary is the first dialable address, so that is what the QR carries
    // by default.
    assert.equal(state.profile.bindAddress, '192.168.1.9')
    assert.equal(state.origin, 'http://192.168.1.9:4100')

    // The page may ask for a specific origin; every other listener stays offered.
    const pairing = (await management(harness, {
      method: 'POST',
      url: '/api/ios-access/pairing/open',
      headers: { 'content-type': 'application/json' },
      body: { address: '127.0.0.1' },
    })).json()
    assert.equal(pairing.origin, 'http://127.0.0.1:4100')
    assert.equal(pairing.address, '127.0.0.1')
    assert.deepEqual(pairing.origins.map((entry) => entry.address), ['192.168.1.9', '127.0.0.1'])

    const saved = await loadSettings(harness.app.config.settingsFile, quietLogger)
    assert.deepEqual(saved.bindAddresses, ['192.168.1.9', '127.0.0.1'])
  } finally {
    await harness.close()
  }
})

test('settings survive an unreadable file and a corrupt payload', async () => {
  const stateDir = await mkdtemp(join(tmpdir(), 'ios-access-network-'))
  const file = join(stateDir, 'settings.json')
  try {
    assert.equal(await loadSettings(file, quietLogger), undefined, 'an absent file is not an error')
    await saveSettings(file, { mode: 'overlay', bindAddresses: ['100.101.2.3'], publicOrigin: null }, () => 42)
    assert.deepEqual(await loadSettings(file, quietLogger), {
      mode: 'overlay', bindAddresses: ['100.101.2.3'], publicOrigin: null,
    })
    // Several addresses persist together.
    await saveSettings(file, { mode: 'lan', bindAddresses: ['192.168.1.9', '127.0.0.1'], publicOrigin: null }, () => 43)
    assert.deepEqual(await loadSettings(file, quietLogger), {
      mode: 'lan', bindAddresses: ['192.168.1.9', '127.0.0.1'], publicOrigin: null,
    })
    // A version-1 file still loads as one listener.
    await writeFile(file, JSON.stringify({ version: 1, profile: { mode: 'overlay', bindAddress: '100.101.2.3' } }), 'utf8')
    assert.deepEqual(await loadSettings(file, quietLogger), { mode: 'overlay', bindAddresses: ['100.101.2.3'] })
    await writeFile(file, '{not json', 'utf8')
    assert.equal(await loadSettings(file, silentLogger), undefined)
    await writeFile(file, JSON.stringify({ version: 1, profile: { mode: 'lan' } }), 'utf8')
    assert.deepEqual(await loadSettings(file, quietLogger), { mode: 'lan' })
  } finally {
    await rm(stateDir, { recursive: true, force: true })
  }
})

test('a persisted selection overrides the row profile at boot', () => {
  const stateDir = '/var/lib/dsh/ios-access'
  const row = { stateDir, listenHost: '127.0.0.1', listenPort: 3445 }
  const resolved = resolveConfig({ ...row, ...{ mode: 'overlay', bindAddress: '100.101.2.3' } })
  assert.equal(resolved.profile.mode, 'overlay')
  assert.equal(resolved.profile.bindAddress, '100.101.2.3')
  assert.equal(resolved.listenHost, '100.101.2.3')
  assert.equal(resolved.mode, 'overlay')
  assert.equal(resolved.bindAddress, '100.101.2.3')
  assert.equal(resolved.profile.origin, 'http://100.101.2.3:3445')
  assert.equal(resolved.lanMode, false)
})

test('re-resolving an already-resolved config is idempotent', () => {
  const once = resolveConfig({
    stateDir: '/var/lib/dsh/ios-access',
    listenHost: '192.168.1.9',
    lanMode: true,
    trustedAuthorities: ['nas.local:3445'],
    tls: { mode: 'provided', certFile: '/c', keyFile: '/k' },
  })
  const twice = resolveConfig(once)
  assert.equal(twice.profile.origin, 'https://nas.local:3445')
  assert.equal(twice.profile.origin, once.profile.origin)
  assert.deepEqual([...twice.profile.authorities], [...once.profile.authorities])
  assert.equal(twice.profile.bindAddress, '192.168.1.9')
  assert.equal(twice.listenHost, '192.168.1.9')
  assert.equal(twice.lanMode, true)
  assert.equal(twice.instanceId, once.instanceId)
})

test('the trusted-host adapter adds and withdraws only its own entries', () => {
  const live = ['operator.example.com']
  const ctx = { get: () => ({ trustedHosts: live }) }
  const adapter = createTrustedHostsAdapter(ctx, quietLogger)
  assert.equal(adapter.live, true)
  assert.deepEqual(adapter.current(), ['operator.example.com'])
  assert.deepEqual(adapter.apply(['192.168.1.9:3445']), { applied: true, restartRequired: false })
  assert.deepEqual(live, ['operator.example.com', '192.168.1.9:3445'])
  adapter.apply(['100.101.2.3:3445'])
  assert.deepEqual(live, ['operator.example.com', '100.101.2.3:3445'])

  const unavailable = createTrustedHostsAdapter({}, silentLogger)
  assert.equal(unavailable.live, false)
  assert.deepEqual(unavailable.apply(['100.101.2.3:3445']), { applied: false, restartRequired: true })
})

test('the listener manager moves the socket, restores it after a failed bind, and stops', async () => {
  const stateDir = await mkdtemp(join(tmpdir(), 'ios-access-rebind-'))
  const config = resolveConfig({ stateDir, listenPort: 0 })
  const ctx = { logger: quietLogger, webServer: { getOrigin: () => 'http://127.0.0.1:1' }, emit: () => {} }
  const app = await createRuntime({
    ctx,
    config,
    logger: quietLogger,
    upstreamOrigin: new URL('http://127.0.0.1:1'),
  })
  const manager = createListenerManager(app, config, quietLogger)
  /**
   * Probe one URL without a pooled socket, so a closed listener shows up as a
   * rejection instead of an undici keep-alive error.
   * @param {string} url - URL to request.
   * @returns {Promise<number>} the HTTP status.
   */
  const probe = (url) => new Promise((resolve, reject) => {
    const request = httpRequest(url, { agent: false, headers: { connection: 'close' } }, (response) => {
      response.resume()
      resolve(response.statusCode ?? 0)
    })
    request.once('error', reject)
    request.end()
  })
  try {
    const started = await manager.start([config.profile])
    assert.deepEqual(started.bound.map((entry) => entry.bindAddress), ['127.0.0.1'])
    assert.deepEqual(started.failures, [])
    const first = app.listen.port
    assert.ok(first > 0)
    assert.equal(await probe(`http://127.0.0.1:${String(first)}/ios/health`), 200)

    const moved = await manager.rebind([config.profile])
    assert.equal(app.listen.port, moved.port)
    assert.equal(await probe(`http://127.0.0.1:${String(moved.port)}/ios/health`), 200)
    await assert.rejects(
      () => probe(`http://127.0.0.1:${String(first)}/ios/health`),
      undefined,
      'the previous socket is closed',
    )

    const before = app.listen.port
    await assert.rejects(
      () => manager.rebind([resolveProfile({ mode: 'lan', bindAddress: '10.99.99.99' })]),
      /EADDRNOTAVAIL|cannot|listen/u,
      'an address this host does not own cannot be bound',
    )
    assert.ok(app.listen.port > 0, 'the previous bind was restored')
    assert.equal(
      await probe(`http://127.0.0.1:${String(app.listen.port)}/ios/health`),
      200,
      'the host stays reachable after a failed rebind',
    )
    assert.equal(typeof before, 'number')

    // One port for the whole selection: with a port-0 row the first listener
    // learns the port and the others must land on it, not on their own.
    const pair = await manager.rebind([
      resolveProfile({ mode: 'lan', bindAddress: '127.0.0.1' }),
      resolveProfile({ mode: 'lan', bindAddress: '127.0.0.2' }),
    ])
    assert.equal(pair.bound.length, 2)
    assert.equal(new Set(pair.bound.map((entry) => entry.port)).size, 1, 'every listener shares the port')
    assert.equal(await probe(`http://127.0.0.1:${String(pair.port)}/ios/health`), 200)
    assert.equal(await probe(`http://127.0.0.2:${String(pair.port)}/ios/health`), 200)

    await manager.stop()
    assert.equal(app.server, undefined)
    assert.equal(app.servers, undefined)
    await assert.rejects(() => probe(`http://127.0.0.1:${String(app.listen.port)}/ios/health`))
  } finally {
    await manager.stop()
    await rm(stateDir, { recursive: true, force: true })
  }
})
