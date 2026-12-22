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
import { createListener } from './lib/proxy.js'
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
 * @returns {Promise<{host: string, port: number}>} the bound endpoint.
 */
function bind(server, host, port) {
  return new Promise((resolve, reject) => {
    const onError = (error) => {
      server.off('error', onError)
      reject(error)
    }
    server.once('error', onError)
    server.listen(port, host, () => {
      server.off('error', onError)
      const address = server.address()
      resolve({
        host,
        port: typeof address === 'object' && address !== null ? address.port : port,
      })
    })
  })
}

/**
 * Close one listener, destroying upgraded sockets it does not reach itself.
 * @param {any} app - plugin runtime state.
 * @param {import('node:http').Server} server - listening server.
 * @returns {Promise<void>} resolves once the socket is closed.
 */
function closeListener(app, server) {
  return new Promise((resolve) => {
    for (const socket of app.connections) socket.destroy()
    server.close(() => { resolve(undefined) })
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
  /** @type {import('node:http').Server|undefined} */
  let current

  /**
   * @param {string} host - address literal to bind.
   * @param {number} port - port to bind.
   * @returns {Promise<{host: string, port: number}>} the bound endpoint.
   */
  const start = async (host, port) => {
    const server = createListener(app)
    let bound
    try {
      bound = await bind(server, host, port)
    } catch (error) {
      try {
        server.close()
      } catch {
        // The listener never opened; closing it is best-effort.
      }
      throw error
    }
    app.server = server
    current = server
    app.listen.host = bound.host
    app.listen.port = bound.port
    logger.info?.(`ios-access: listening on ${app.network.origin()}`)
    return bound
  }

  const stop = async () => {
    const server = current
    current = undefined
    app.server = undefined
    if (server === undefined) return
    await closeListener(app, server)
  }

  return {
    current: () => current,
    start,
    stop,
    /**
     * Move the listener to the profile's address, restoring the previous bind
     * when the new one fails so the host never becomes unreachable.
     * @param {{bindAddress: string}} profile - profile to bind.
     * @returns {Promise<{host: string, port: number}>} the newly bound endpoint.
     */
    async rebind(profile) {
      const previous = { host: app.listen.host, port: app.listen.port }
      await stop()
      try {
        return await start(profile.bindAddress, config.listenPort)
      } catch (error) {
        try {
          await start(previous.host, previous.port)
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
  app.hooks.rebind = (profile) => listeners.rebind(profile)

  ctx.effect(() => ctx.webServer.register({
    kind: 'prefix',
    path: MANAGEMENT_PREFIX,
    // The DSH peer admission runs first; the handler then narrows it to the
    // loopback owner, which is what CONTRACT.md §1 requires.
    auth: 'required',
    handler: (request, response, peer) => handleManagement(app, request, response, peer),
  }), 'ios-access: management routes')

  ctx.effect(() => listeners.start(resolved.profile.bindAddress, resolved.listenPort)
    .then(() => app.network.start())
    .then(() => async () => {
      await app.network.dispose()
      await listeners.stop()
    }), 'ios-access: listener')

  ctx.effect(() => {
    const timer = setInterval(() => {
      app.limiter.sweep()
      app.sessions.sweep()
    }, SWEEP_INTERVAL_MS)
    timer.unref?.()
    return () => clearInterval(timer)
  }, 'ios-access: sweeps')
}
