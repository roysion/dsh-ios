# Coexistence with other mobile-access plugins

Three plugins can serve the same DSH host at once. This document records what
each one owns, and the runtime check that proves they do not collide.

## Verified runtime check

A third DSH instance was booted from a scratch `DSH_HOME` with all three plugins
enabled in one profile:

```
bundles: dsh-base, dsh-web-app, dsh-mobile, dsh-ios-access, dsh-go-bridge
```

| Probe | Result |
|---|---|
| `GET /dsh-go-guard-canary` | `401` (route registered, refused by the host fence) |
| `GET /dsh-go/v1/capabilities` | `401` (same) |
| `GET /api/mobile-access/health` | `401` (same) |
| `GET /api/ios-access/health` | `401` (same) |
| `GET 127.0.0.1:3546/ios/health` | `200 {"ok":true,"protocol":"1","instanceId":"c545556b2eb2e30a",…}` |

The boot log contained no duplicate-path, parse, `EADDRINUSE`, or
"already registered" failure. Each plugin answered on its own surface and
`ios-access` kept its own listener and its own device ledger.

## What each plugin owns

| Resource | `dsh-mobile` | `dsh-go-bridge` | `dsh-ios-access` (this project) |
|---|---|---|---|
| Host route prefix | `/api/mobile-access` | `/dsh-go`, `/dsh-go-guard-canary` | `/api/ios-access` |
| Own listener | `127.0.0.1:3443` (default, off until enabled) | none (rides the DSH web server) | `127.0.0.1:3445` |
| WebSocket routes | proxies `/api/remote.mux`, `/api/events.mux`, terminal | `/dsh-go/v1/stream`, `…/exec-hosts/channel`, `…/agent-backends/channel` | proxies `/api/remote.mux` only |
| Bundle row ids | `mobile-access`, `dsh-ui-fixes`, `dsh-mobile-skill` | `dsh-go-bridge` + two presets | `ios-access-settings` |
| State directory | `<dshHome>/mobile-access/`, `mobile-push/` | `$DSH_HOME/cache/dsh-go-bridge/`, `$DSH_HOME/dsh-go/`, `$DSH_HOME/companion/` | `<dshHome>/ios-access/` |
| Cookies | `dsh_ma_*`, `__Host-dsh_ma_*` | none of its own | none of its own |
| Rewrites the DSH web UI | yes (boot graph + 5 client modules) | no | **no** |
| PWA / service worker | yes (push only) | no | no |
| Device cap | `maxDevices`, default 32, ceiling 256 | none | **none** |
| Command | `mobile` | — | — |

Because `ios-access` never rewrites the DSH SPA and never installs a client
module, it cannot race `dsh-mobile`'s boot-graph rewriter. Because it owns a
concrete listener instead of the web server's fallback seat, it cannot race
`dsh-go-bridge`'s prefix handlers.

## Running a second instance on the same host

Two instances of `ios-access` on one machine (for example a test profile beside
the live one) need their own port and their own ledger:

```yaml
- id: ios-access-settings
  name: dsh-ios-access
  config:
    stateDir: /srv/dsh-test/ios-access
    listenHost: 127.0.0.1
    listenPort: 3546
```

A patch row replaces the bundle's whole config, so restate every non-default
field you need. The listener refuses `0.0.0.0` and `::` on purpose.

## Known interaction limits

- **One controller per DSH session at a time.** Several clients may observe a
  session and any of them may answer a pending approval, but the session store
  keeps a single writer: adopting a session another process already holds fails
  with `session/writer-held`. This is DSH behaviour, not a plugin conflict.
- **`dsh-mobile`'s browser channel and a native app do not share a device
  ledger.** Pairing in one is invisible to the other; each plugin revokes only
  its own devices.
- **Ports are fixed per plugin.** `dsh-mobile` uses 3443 and `ios-access` 3445,
  so enabling both needs two free ports; a reverse proxy in front of either must
  forward `/api/remote.mux` WebSocket upgrades for the plugin it fronts.
