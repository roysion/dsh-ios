/**
 * Runtime controller for the listen profile: load/persist the operator's
 * selection, rebind the listener, keep DSH's trusted-host fence and the mDNS
 * advertisement in step with it.
 *
 * `GET /api/ios-access/network` and `POST /api/ios-access/network/select` are
 * thin wrappers over `state()` and `select()`; the settings page reads the same
 * shapes. Selection is serialized: two concurrent requests cannot interleave a
 * rebind.
 */

import { readFile } from 'node:fs/promises'
import { hostname as osHostname } from 'node:os'

import { createPublisher } from './mdns.js'
import { defaultCandidate, detectMdns, enumerateCandidates } from './netinfo.js'
import { MAX_LISTENERS, originWithPort, resolveProfile } from './proxyprofile.js'
import { isLoopbackAddress, writeFileAtomic } from './util.js'

/**
 * Version of the `settings.json` payload this release writes.
 * 2 added `profile.listeners` so one selection can bind several addresses;
 * version 1 files (a single `bindAddress`) still load.
 */
export const SETTINGS_VERSION = 2

/**
 * Read the persisted network selection.
 * @param {string} file - absolute `settings.json` path.
 * @param {any} logger - diagnostics sink.
 * @returns {Promise<{mode?: string, bindAddresses?: string[], publicOrigin?: string|null}|undefined>} the saved selection, when present and readable.
 */
export async function loadSettings(file, logger) {
  let text
  try {
    text = await readFile(file, 'utf8')
  } catch (error) {
    if (/** @type {NodeJS.ErrnoException} */ (error).code === 'ENOENT') return undefined
    logger?.warn?.('ios-access: cannot read the network settings file', error)
    return undefined
  }
  let parsed
  try {
    parsed = JSON.parse(text)
  } catch (error) {
    logger?.warn?.('ios-access: the network settings file is not valid JSON', error)
    return undefined
  }
  const profile = parsed?.profile
  if (profile === null || typeof profile !== 'object' || Array.isArray(profile)) return undefined
  const selection = {}
  if (typeof profile.mode === 'string') selection.mode = profile.mode
  // Version 2 records `listeners` (several addresses at once); version 1 recorded
  // a single `bindAddress`, which is exactly one listener.
  const named = Array.isArray(profile.listeners) && profile.listeners.length > 0
    ? profile.listeners.map(entry => (entry !== null && typeof entry === 'object' ? entry.bindAddress : undefined))
    : [typeof profile.bindAddress === 'string' ? profile.bindAddress : undefined]
  const addresses = named.filter(address => typeof address === 'string' && address !== '')
  if (addresses.length > 0) selection.bindAddresses = addresses
  if (typeof profile.publicOrigin === 'string') selection.publicOrigin = profile.publicOrigin
  else if (profile.publicOrigin === null) selection.publicOrigin = null
  return selection
}

/**
 * Persist the network selection atomically, owner-only.
 * @param {string} file - absolute `settings.json` path.
 * @param {{mode: string, bindAddresses: string[], publicOrigin: string|null}} selection - selection to persist.
 * @param {() => number} [now] - clock, for tests.
 * @returns {Promise<void>} resolves once the file is durable.
 */
export async function saveSettings(file, selection, now = Date.now) {
  const payload = {
    version: SETTINGS_VERSION,
    profile: {
      mode: selection.mode,
      publicOrigin: selection.publicOrigin ?? null,
      // Every listener shares the mode and the public origin; only the address
      // differs, so the file stays readable by a human.
      listeners: selection.bindAddresses.map(bindAddress => ({
        bindAddress,
        mode: selection.mode,
        publicOrigin: selection.publicOrigin ?? null,
      })),
    },
    updatedAt: now(),
  }
  await writeFileAtomic(file, `${JSON.stringify(payload, null, 2)}\n`)
}

/**
 * Reach DSH's live trusted-host fence.
 *
 * DSH validates `connection.trustedHosts` once at load and exposes no setter,
 * so a profile selected at runtime cannot be written back through configuration.
 * The service does keep the validated array and reads it on every request, so
 * this adapter replaces that array's contents in place: entries the operator
 * configured are never removed, only entries this plugin added for a previous
 * profile. When the array is not reachable (a future DSH that wraps it), the
 * selection still persists and the API answers `restartRequired: true` instead
 * of pretending the fence changed.
 * @param {any} ctx - plugin context.
 * @param {any} logger - diagnostics sink.
 * @returns {{live: boolean, current: () => string[], apply: (authorities: readonly string[]) => {applied: boolean, restartRequired: boolean}}} the adapter.
 */
export function createTrustedHostsAdapter(ctx, logger) {
  let service
  try {
    service = typeof ctx.get === 'function' ? ctx.get('connection') : ctx.connection
  } catch {
    service = undefined
  }
  let live
  try {
    live = service !== undefined && service !== null && Array.isArray(service.trustedHosts)
      ? service.trustedHosts
      : undefined
  } catch {
    live = undefined
  }
  /** Authorities this plugin added, so a later selection can withdraw them. */
  const owned = new Set()
  return {
    live: live !== undefined,
    current: () => (live === undefined ? [] : [...live]),
    /**
     * @param {readonly string[]} authorities - bare `host[:port]` entries the profile requires.
     * @returns {{applied: boolean, restartRequired: boolean}} whether the live fence took them.
     */
    apply(authorities) {
      if (live === undefined) {
        if (authorities.length === 0) return { applied: false, restartRequired: false }
        logger?.warn?.(
          'ios-access: connection.trustedHosts is not reachable at runtime; '
          + `add ${authorities.join(', ') || '(nothing)'} to the connection row and restart DSH`,
        )
        return { applied: false, restartRequired: true }
      }
      for (const entry of [...owned]) {
        const index = live.indexOf(entry)
        if (index !== -1) live.splice(index, 1)
        owned.delete(entry)
      }
      for (const entry of authorities) {
        if (!live.includes(entry)) {
          live.push(entry)
          owned.add(entry)
        }
      }
      return { applied: true, restartRequired: false }
    },
  }
}

/**
 * Create the network controller for one runtime.
 * @param {object} options - controller options.
 * @param {any} options.app - the plugin runtime state (listener, config, logger).
 * @param {Readonly<any>} options.config - resolved plugin configuration.
 * @param {any} options.logger - diagnostics sink.
 * @param {() => ReturnType<typeof enumerateCandidates>} [options.interfaces] - candidate source, for tests.
 * @param {(options?: object) => ReturnType<typeof detectMdns>} [options.detect] - mDNS capability detection, for tests.
 * @param {(options: object) => ReturnType<typeof createPublisher>} [options.publisherFactory] - publisher factory, for tests.
 * @param {() => number} [options.now] - clock, for tests.
 * @returns {object} the controller.
 */
export function createNetworkController({
  app,
  config,
  logger,
  interfaces = () => enumerateCandidates(),
  detect = (options) => detectMdns(options),
  publisherFactory = (options) => createPublisher(options),
  now = Date.now,
}) {
  /** @type {any} */
  let listeners = [config.profile]
  /** @type {any} */
  let profile = config.profile
  /** Addresses the last selection asked for but could not bind. */
  /** @type {{address: string, message: string}[]} */
  let failures = []

  /**
   * The listener whose origin goes into the QR code and the pair link: the first
   * non-loopback address, because a loopback origin is only dialable here.
   * @param {any[]} list - resolved profiles, in selection order.
   * @returns {any} the primary profile.
   */
  const primaryOf = (list) => list.find((entry) => !entry.loopback) ?? list[0]
  let publisher
  /** @type {ReturnType<typeof detectMdns>|undefined} */
  let capability
  /** @type {Promise<unknown>} */
  let queue = Promise.resolve()

  const port = () => {
    // The manager and the test harness record the bound port here; the socket
    // address is only a fallback, because a rebind may have moved the listener
    // behind a stand-in that no longer owns `app.server`.
    const recorded = app.listen?.port
    if (typeof recorded === 'number' && recorded > 0) return recorded
    const address = app.server?.address?.()
    if (typeof address === 'object' && address !== null && typeof address.port === 'number' && address.port !== 0) {
      return address.port
    }
    return app.listen.port ?? profile.listenPort
  }

  const candidates = () => interfaces()

  const detectCapability = () => {
    if (capability === undefined) {
      const hostname = config.mdns.label ?? osHostname()
      capability = detect({ hostname })
    }
    return capability
  }

  const hostLabel = () => detectCapability().label

  const mdnsState = () => {
    const capabilityNow = detectCapability()
    const blocked = profile.mode === 'reverse-proxy'
      ? 'reverse-proxy mode has no LAN address to advertise; the phone uses the public origin'
      : profile.loopback
        ? 'the loopback profile has no address a phone could reach; select a LAN or overlay address'
        : undefined
    const selected = config.mdns.enabled && blocked === undefined
    return {
      enabled: config.mdns.enabled,
      selected,
      running: publisher !== undefined,
      available: capabilityNow.available,
      provider: capabilityNow.provider,
      label: hostLabel(),
      hostname: capabilityNow.hostname,
      reason: publisher !== undefined ? undefined : (blocked ?? capabilityNow.reason),
    }
  }

  /**
   * @param {string} reason - why mDNS is not running.
   */
  const markMdnsFailure = (reason) => {
    if (capability !== undefined) capability = { ...capability, available: false, reason }
  }

  const stopMdns = async () => {
    const running = publisher
    publisher = undefined
    if (running === undefined) return
    try {
      await running.dispose()
    } catch (error) {
      logger?.warn?.('ios-access: cannot stop the mDNS publisher', error)
    }
  }

  const startMdns = async () => {
    await stopMdns()
    if (!config.mdns.enabled || profile.mode === 'reverse-proxy' || profile.loopback) return
    const capabilityNow = detectCapability()
    if (!capabilityNow.available || capabilityNow.provider === null) return
    const address = profile.bindAddress
    const family = address.includes(':') ? 6 : 4
    const created = publisherFactory({
      advertisement: () => ({
        instance: hostLabel(),
        host: hostLabel(),
        address,
        family,
        port: port(),
        txt: { v: 1, iid: config.instanceId, name: hostLabel() },
      }),
      provider: capabilityNow.provider,
      interfaces: candidates(),
      logger,
    })
    try {
      await created.start()
      publisher = created
    } catch (error) {
      markMdnsFailure(error instanceof Error ? error.message : String(error))
      logger?.warn?.('ios-access: mDNS advertisement failed', error)
    }
  }

  const trustedHostsState = () => {
    const adapter = app.trustedHosts
    const required = [...profile.authorities]
    const live = adapter?.current?.() ?? []
    const applied = required.every((entry) => live.includes(entry))
    const restartRequired = required.length > 0 && !applied
    return {
      required,
      applied,
      restartRequired,
      live,
      note: restartRequired
        ? 'DSH reads connection.trustedHosts at load; add the required authorities to that row and restart DSH'
        : undefined,
    }
  }

  const syncTrustedHosts = () => {
    app.trustedHosts?.apply?.(profile.authorities)
    return trustedHostsState()
  }

  const profileState = () => ({
    mode: profile.mode,
    bindAddress: profile.bindAddress,
    listenPort: profile.listenPort,
    publicOrigin: profile.publicOrigin,
    tls: { mode: profile.tls.mode },
  })

  /**
   * One listener as the settings page needs it: the address a phone dials and
   * the origin that goes into its pairing link.
   * @param {any} listener - resolved profile of that listener.
   * @returns {object} the per-listener view.
   */
  const listenerState = (listener) => ({
    mode: listener.mode,
    bindAddress: listener.bindAddress,
    origin: originWithPort(listener, port()),
    tls: { mode: listener.tls.mode },
    loopback: listener.loopback,
    publicOrigin: listener.publicOrigin,
  })

  /**
   * @returns {object} the management-facing network state.
   */
  const state = () => ({
    candidates: candidates(),
    // `profile` stays the primary listener so an older page keeps working;
    // `listeners` is the full set, in selection order.
    profile: profileState(),
    listeners: listeners.map(listenerState),
    failures,
    origin: originWithPort(profile, port()),
    pairOrigin: originWithPort(profile, port()),
    listen: { host: app.listen.host, port: port() },
    mdns: mdnsState(),
    trustedHosts: trustedHostsState(),
  })

  /**
   * Validate, apply and persist one selection.
   * @param {object} body - `{mode, bindAddress, publicOrigin?}`.
   * @returns {Promise<object>} the new network state.
   */
  /**
   * Resolve one selection into its listener set. Every address is validated so
   * the reply names the field that is wrong, and duplicates collapse.
   * @param {object} body - `{mode, bindAddresses | bindAddress, publicOrigin?}`.
   * @returns {any[]} one resolved profile per address.
   */
  const resolveSelection = (body) => {
    const mode = body.mode === undefined ? profile.mode : body.mode
    const available = candidates()
    const requested = Array.isArray(body.bindAddresses)
      ? body.bindAddresses
      : (body.bindAddress === undefined
        ? [mode === 'reverse-proxy'
          ? '127.0.0.1'
          : (defaultCandidate(available)?.address ?? profile.bindAddress)]
        : [body.bindAddress])
    if (requested.length === 0) {
      throw Object.assign(new Error('bindAddresses must name at least one address'), { code: 'BAD_REQUEST' })
    }
    /** @type {string[]} */
    const addresses = []
    for (const entry of requested) {
      if (typeof entry !== 'string' || entry === '') {
        throw Object.assign(new Error('bindAddresses must contain non-empty address literals'), { code: 'BAD_REQUEST' })
      }
      if (addresses.includes(entry)) continue
      if (!isLoopbackAddress(entry) && !available.some((candidate) => candidate.address === entry)) {
        throw Object.assign(
          new Error(`bindAddress ${entry} is not an address of this host; choose one from the candidate list`),
          { code: 'BAD_REQUEST' },
        )
      }
      addresses.push(entry)
    }
    if (addresses.length > MAX_LISTENERS) {
      throw Object.assign(
        new Error(`at most ${String(MAX_LISTENERS)} addresses can be listened on at once`),
        { code: 'BAD_REQUEST' },
      )
    }
    let publicOrigin = body.publicOrigin
    if (publicOrigin === undefined) {
      // Carrying the current origin forward lets a caller change only the mode.
      publicOrigin = mode === 'reverse-proxy' ? profile.publicOrigin : null
    }
    return addresses.map((bindAddress, index) => resolveProfile({
      mode,
      bindAddress,
      listenPort: config.listenPort,
      publicOrigin,
      tls: config.tls,
      kind: available.find((candidate) => candidate.address === bindAddress)?.kind,
      // The operator's `trustedAuthorities[0]` override belongs to the primary.
      trustedAuthority: index === 0 ? config.profile.pairAuthority : undefined,
    }))
  }

  /**
   * Validate, apply and persist one selection. Several addresses may be selected
   * at once: each becomes its own listener, all on the configured port.
   * @param {object} body - `{mode, bindAddresses, publicOrigin?}`.
   * @returns {Promise<object>} the new network state.
   */
  const select = async (body) => {
    if (body === null || typeof body !== 'object' || Array.isArray(body)) {
      throw Object.assign(new Error('the selection must be a JSON object'), { code: 'BAD_REQUEST' })
    }
    const next = resolveSelection(body)
    const previous = { profile, listeners, failures }
    let result
    if (typeof app.hooks?.rebind === 'function') {
      try {
        result = await app.hooks.rebind(next)
      } catch (error) {
        profile = previous.profile
        listeners = previous.listeners
        failures = previous.failures
        throw Object.assign(
          new Error(`cannot listen on ${next.map((entry) => entry.bindAddress).join(', ')}: ${error instanceof Error ? error.message : String(error)}`),
          { code: 'REBIND_FAILED' },
        )
      }
    }
    const bound = Array.isArray(result?.bound) ? result.bound : next
    if (bound.length === 0) {
      profile = previous.profile
      listeners = previous.listeners
      failures = previous.failures
      throw Object.assign(new Error('no listener could be bound'), { code: 'REBIND_FAILED' })
    }
    // A port-0 row asks the OS for a port, so the authority only exists after the
    // bind; rebuilding the profiles keeps trustedHosts and the QR in step with
    // the port the listeners actually hold.
    const effectivePort = config.listenPort === 0 ? (result?.port ?? port()) : config.listenPort
    const resolved = effectivePort === bound[0].listenPort
      ? bound
      : bound.map((entry) => resolveProfile({
        mode: entry.mode,
        bindAddress: entry.bindAddress,
        listenPort: effectivePort,
        publicOrigin: entry.publicOrigin,
        tls: config.tls,
        kind: candidates().find((candidate) => candidate.address === entry.bindAddress)?.kind,
        trustedAuthority: entry.pairAuthority,
      }))
    listeners = resolved
    profile = primaryOf(resolved)
    failures = Array.isArray(result?.failures) ? result.failures : []
    // The listener manager already records the primary socket; doing it here as
    // well keeps a stand-in rebind (tests, embedded hosts) consistent.
    if (typeof result?.host === 'string') app.listen.host = result.host
    if (typeof result?.port === 'number' && result.port > 0) app.listen.port = result.port
    try {
      await saveSettings(config.settingsFile, {
        mode: profile.mode,
        bindAddresses: resolved.map((entry) => entry.bindAddress),
        publicOrigin: profile.publicOrigin,
      }, now)
    } catch (error) {
      logger?.warn?.('ios-access: cannot persist the network selection', error)
    }
    syncTrustedHosts()
    await startMdns()
    return state()
  }

  return {
    /** The current frozen profile. */
    get profile() { return profile },
    /** The origin the phone is told to dial (public for reverse-proxy mode). */
    origin: () => originWithPort(profile, port()),
    /** Alias used by the pairing reply; identical to {@link origin}. */
    pairOrigin: () => originWithPort(profile, port()),
    /** Every bound listener, in selection order. */
    listeners: () => listeners,
    /**
     * The origin of one bound address, falling back to the primary.
     * @param {string} [address] - a `bindAddress` from `state().listeners`.
     * @returns {string} the origin that address serves.
     */
    originFor(address) {
      const found = typeof address === 'string' && address !== ''
        ? listeners.find((entry) => entry.bindAddress === address)
        : undefined
      return originWithPort(found ?? profile, port())
    },
    /**
     * Record the listener set the boot path is about to bind, so `state()`
     * answers with the configured selection before the first selection request.
     * @param {any[]} list - resolved profiles from the boot configuration.
     */
    begin(list) {
      if (!Array.isArray(list) || list.length === 0) return
      listeners = list
      profile = primaryOf(list)
    },
    candidates,
    state,
    syncTrustedHosts,
    trustedHostsState,
    /**
     * Serialize selections so two requests cannot interleave a rebind.
     * @param {object} body - selection facts.
     * @returns {Promise<object>} the new network state.
     */
    select(body) {
      const run = queue.then(() => select(body))
      queue = run.catch(() => {})
      return run
    },
    /** Apply the initial fence and start the advertisement. */
    async start() {
      syncTrustedHosts()
      await startMdns()
    },
    /** Send a goodbye and stop the advertisement. */
    dispose: stopMdns,
  }
}
