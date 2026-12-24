/**
 * dsh-ios-access — iOS-only access layer for DeepSeek Harness.
 *
 * Two surfaces:
 *  1. management routes on the DSH webserver under `/api/ios-access` (§1 of
 *     CONTRACT.md), reachable from the loopback owner only;
 *  2. the plugin's own listener (default `127.0.0.1:3445`) speaking `/ios/*`
 *     to a paired native app and proxying everything else to the DSH this
 *     plugin runs inside (§2 and §3).
 *
 * The listener binds one concrete address chosen by the listen profile (§8):
 * LAN direct, a Tailscale/ZeroTier overlay, or loopback behind the operator's
 * own HTTPS reverse proxy. The profile can be changed at runtime through
 * `POST /api/ios-access/network/select`, which rebinds the listener, updates
 * the trusted-host fence and restarts the mDNS advertisement.
 *
 * Nothing outside this bundle is modified, and the plugin owns no DSH route
 * beyond its management prefix: `/api/mobile-access` (dsh-mobile), `/dsh-go`
 * (dsh-go-bridge) and `/api/remote.mux` (DSH itself) stay untouched.
 */

import { hostname } from 'node:os'

import { Config, resolveConfig } from './lib/config.js'
import { DeviceStore } from './lib/devices.js'
import { createNetworkController, createTrustedHostsAdapter, loadSettings } from './lib/netcontrol.js'
import { PairingWindow } from './lib/pairing.js'
import { FixedWindowLimiter } from './lib/ratelimit.js'
import { RAW_SOCKETS, createListener } from './lib/proxy.js'
import { MANAGEMENT_PREFIX, handleManagement } from './lib/routes.js'
import { SessionRegistry } from './lib/sessions.js'
import { UpstreamClient } from './lib/upstream.js'

/** Stable plugin name; also the client module id. */
export const name = 'dsh-ios-access'
/** The plugin cannot work without the webserver: management routes and the upstream origin come from it. */
export const inject = ['webServer']

export { Config }

/** How often expired sessions and rate-limit windows are dropped. */
const SWEEP_INTERVAL_MS = 60_000

/**
 * Build the plugin's runtime state without touching the host. `apply` wires it
 * to cordis; tests build it directly.
 * @param {object} options - runtime options.
 * @param {any} options.ctx - plugin context, used for the upstream entry-URL emit.
 * @param {Readonly<object>} options.config - resolved configuration.
 * @param {any} options.logger - diagnostics sink.
 * @param {URL} options.upstreamOrigin - the DSH origin to proxy to.
 * @param {object} [options.network] - network-controller overrides for tests
 *   (`interfaces`, `detect`, `publisherFactory`, `now`).
 * @returns {Promise<any>} the runtime state the routes and proxy operate on.
 */
export async function createRuntime({ ctx, config, logger, upstreamOrigin, network }) {
  const resolved = config
  const store = new DeviceStore({
    dir: resolved.devicesDir,
    maxDevices: resolved.maxDevices,
    deviceTtlMs: resolved.deviceTtlMs,
    logger,
  })
  // Loading validates nothing about device count: a registry of any size opens.
  await store.open()

  /** @type {any} */
  const app = {
    config: resolved,
    logger,
    name: hostname(),
    store,
    pairing: new PairingWindow({ ttlMs: resolved.pairingTtlMs }),
    sessions: new SessionRegistry({ ttlMs: resolved.sessionTtlMs, maxSessions: resolved.maxSessions }),
    limiter: new FixedWindowLimiter({
      limit: resolved.maxPairingAttempts,
      windowMs: resolved.rateLimitWindowMs,
      maxKeys: resolved.maxRateLimitKeys,
    }),
    // `renew`/`probe` are unauthenticated and cheap, which made them the one place a
    // reconnect storm could arrive unmetered. A separate table keeps a busy device
    // from spending the pairing budget and vice versa.
    authLimiter: new FixedWindowLimiter({
      limit: 120,
      windowMs: resolved.rateLimitWindowMs,
      maxKeys: resolved.maxRateLimitKeys,
    }),
    upstream: new UpstreamClient({ ctx, origin: upstreamOrigin, logger }),
    connections: new Set(),
    server: undefined,
    hooks: {},
    trustedHosts: createTrustedHostsAdapter(ctx, logger),
    listen: {
      host: resolved.profile.bindAddress,
      port: resolved.listenPort,
      get origin() {
        return app.network.origin()
      },
    },
  }
  app.network = createNetworkController({ app, config: resolved, logger, ...(network ?? {}) })
  return app
}

/**
 * Bind one listener and report the socket it actually holds.
 * @param {import('node:http').Server} server - unlistened server.
 * @param {string} host - concrete address literal.
 * @param {number} port - port; 0 asks the OS for one.
 * @param {any} [logger] - diagnostics sink for errors a listening server raises later.
 * @returns {Promise<{host: string, port: number}>} the bound endpoint.
 */
function bind(server, host, port, logger) {
  return new Promise((resolve, reject) => {
    const onError = (error) => {
      server.off('error', onError)
      reject(error)
    }
    server.once('error', onError)
    server.listen(port, host, () => {
      server.off('error', onError)
      // A listening server keeps raising errors — an accept failure such as EMFILE is
      // routine under load — and with no handler Node turns one into an uncaught
      // exception, which the Host's boot layer answers by exiting the process. The
      // Host's own webserver re-arms a handler after listen for exactly this reason.
      server.on('error', (error) => { logger?.warn?.('ios-access: listener error', error) })
      const address = server.address()
      resolve({
        host,
        port: typeof address === 'object' && address !== null ? address.port : port,
      })
    })
  })
}

/**
 * Close one listener, destroying every socket it accepted.
 * @param {any} app - plugin runtime state.
 * @param {import('node:http').Server} server - listening server.
 * @returns {Promise<void>} resolves once the socket is closed.
 */
function closeListener(app, server) {
  return new Promise((resolve) => {
    for (const socket of app.connections) socket.destroy()
    // Raw sockets include connections that never completed a TLS handshake, which
    // `close()` waits for and `closeAllConnections()` cannot see.
    const raw = server[RAW_SOCKETS] ?? new Set()
    for (const socket of raw) socket.destroy()
    // A client that never finishes its handshake could still hold the accept queue;
    // never let a rebind hang on it.
    const deadline = setTimeout(() => {
      for (const socket of raw) socket.destroy()
      resolve(undefined)
    }, 5_000)
    deadline.unref?.()
    server.close(() => {
      clearTimeout(deadline)
      resolve(undefined)
    })
    server.closeAllConnections?.()
  })
}

/**
 * Own the listener's lifetime so a profile selection can rebind it (§8).
 * @param {any} app - plugin runtime state.
 * @param {Readonly<any>} config - resolved configuration.
 * @param {any} logger - diagnostics sink.
 * @returns {object} the manager `apply` activates and the network controller rebinds through.
 */
export function createListenerManager(app, config, logger) {
  /** @type {{profile: any, host: string, port: number, server: import('node:http').Server}[]} */
  let current = []

  /**
   * Bind one profile on the configured port.
   * @param {any} profile - resolved listen profile.
   * @returns {Promise<{profile: any, host: string, port: number, server: import('node:http').Server}>} the bound listener.
   */
  const startOne = async (profile, port) => {
    const server = createListener(app)
    try {
      const bound = await bind(server, profile.bindAddress, port, logger)
      return { profile, host: bound.host, port: bound.port, server }
    } catch (error) {
      try {
        server.close()
      } catch {
        // The listener never opened; closing it is best-effort.
      }
      throw error
    }
  }

  /**
   * Bind every selected address. One address failing does not take the others
   * down: it is reported so the settings page can name it.
   * @param {any[]} profiles - resolved profiles to bind.
   * @returns {Promise<{bound: any[], failures: {address: string, message: string}[], host: string, port: number}>} the outcome.
   */
  const start = async (profiles) => {
    /** @type {any[]} */
    const bound = []
    /** @type {{address: string, message: string}[]} */
    const failures = []
    // A port-0 row asks the OS for a port: the first listener learns it and the
    // rest reuse it, so one selection stays one port however it is bound.
    let port = config.listenPort
    for (const profile of profiles) {
      try {
        const listener = await startOne(profile, port)
        bound.push(listener)
        if (port === 0) port = listener.port
      } catch (error) {
        const message = error instanceof Error ? error.message : String(error)
        failures.push({ address: profile.bindAddress, message })
        logger.warn?.(`ios-access: cannot listen on ${profile.bindAddress}: ${message}`)
      }
    }
    if (bound.length === 0) {
      throw Object.assign(
        new Error(failures[0]?.message ?? 'no address could be bound'),
        { code: 'REBIND_FAILED' },
      )
    }
    current = bound
    app.servers = bound.map((entry) => entry.server)
    app.server = bound[0].server
    app.listen.host = bound[0].host
    app.listen.port = bound[0].port
    logger.info?.(`ios-access: listening on ${bound.map((entry) => `${entry.host}:${String(entry.port)}`).join(', ')}`)
    return { bound: bound.map((entry) => entry.profile), failures, host: bound[0].host, port: bound[0].port }
  }

  const stop = async () => {
    const servers = current
    current = []
    app.servers = undefined
    app.server = undefined
    await Promise.all(servers.map((entry) => closeListener(app, entry.server)))
  }

  return {
    current: () => current.map((entry) => entry.server),
    start,
    stop,
    /**
     * Move every listener to the new selection, restoring the previous set when
     * nothing can be bound so the host never becomes unreachable.
     * @param {any[]} profiles - resolved profiles to bind.
     * @returns {Promise<{bound: any[], failures: {address: string, message: string}[], host: string, port: number}>} the outcome.
     */
    async rebind(profiles) {
      const previous = current.map((entry) => entry.profile)
      await stop()
      try {
        return await start(profiles)
      } catch (error) {
        try {
          await start(previous)
        } catch (restoreError) {
          logger.warn?.('ios-access: cannot restore the previous listener', restoreError)
        }
        throw error
      }
    },
  }
}

/**
 * Activate the plugin.
 * @param {any} ctx - plugin context with `webServer` injected.
 * @param {unknown} config - row configuration from `cordis.patch.yml`.
 */
export async function apply(ctx, config) {
  const logger = ctx.logger
  let resolved = resolveConfig(config)
  // A selection made in the settings page outlives the process; it overrides the
  // row's own profile fields at boot. An unusable persisted selection (for
  // example TLS material that was removed) falls back to the row instead of
  // leaving the host unreachable.
  const persisted = await loadSettings(resolved.settingsFile, logger)
  if (persisted !== undefined) {
    try {
      resolved = resolveConfig({ .../** @type {Record<string, unknown>} */ (config), ...persisted })
    } catch (error) {
      logger.warn('ios-access: ignoring the persisted network selection', error)
    }
  }
  const app = await createRuntime({
    ctx,
    config: resolved,
    logger,
    upstreamOrigin: new URL(ctx.webServer.getOrigin()),
  })
  const listeners = createListenerManager(app, resolved, logger)
  app.hooks.rebind = (profiles) => listeners.rebind(profiles)

  ctx.effect(() => ctx.webServer.register({
    kind: 'prefix',
    path: MANAGEMENT_PREFIX,
    // The DSH peer admission runs first; the handler then narrows it to the
    // loopback owner, which is what CONTRACT.md §1 requires.
    auth: 'required',
    handler: (request, response, peer) => handleManagement(app, request, response, peer),
  }), 'ios-access: management routes')

  // One listener per selected address; the row (or the persisted selection that
  // overrides it) may name several.
  const bootProfiles = Array.isArray(resolved.profiles) && resolved.profiles.length > 0
    ? resolved.profiles
    : [resolved.profile]
  app.network.begin(bootProfiles)
  ctx.effect(() => listeners.start(bootProfiles)
    .then((result) => {
      // Hand the controller what actually bound. Booting with the *requested*
      // profiles left a LAN address that failed to bind still "selected", so the
      // pairing QR and the trusted-host fence named an address nothing was listening
      // on — the phone paired successfully and then could never connect.
      const bound = Array.isArray(result?.bound) ? result.bound : []
      if (bound.length > 0) app.network.begin(bound)
      return app.network.start()
    })
    .then(() => async () => {
      await app.network.dispose()
      await listeners.stop()
    }), 'ios-access: listener')

  ctx.effect(() => {
    const timer = setInterval(() => {
      app.limiter.sweep()
      app.authLimiter.sweep()
      app.sessions.sweep()
    }, SWEEP_INTERVAL_MS)
    timer.unref?.()
    return () => clearInterval(timer)
  }, 'ios-access: sweeps')
}
