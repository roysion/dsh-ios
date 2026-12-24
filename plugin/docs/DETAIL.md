# iOS access

`dsh-ios-access` lets a native iOS client talk to one DeepSeek Harness host. It
adds a pairing flow, an unlimited device registry, and an authenticated reverse
proxy in front of DSH. It is one half of the `ios-access` contract; the frozen
interface for both halves is `docs/CONTRACT.md` in the repository.

## What it adds

- **Settings → iOS access** — a settings page that shows the listener and TLS
  readout, opens a pairing window with a scannable QR code, and lists paired
  devices with search, paging, last-seen time, revoke, and reset. A **Network**
  card picks the listen profile, the address the QR code carries, and shows the
  mDNS state.
- **A management API** on the DSH webserver under `/api/ios-access`, reachable
  from the loopback owner only: `pairing/open`, `devices`, `devices/revoke`,
  `devices/reset`, `health`, `network`, `network/select`.
- **Its own listener** (default `127.0.0.1:3445`) for the app: `/ios/health`,
  `/ios/auth/{pair,renew,probe,logout}`, and a reverse proxy for everything
  else, including a byte-for-byte relay of the `/api/remote.mux` WebSocket.
- **Three reachability profiles** (CONTRACT.md §8) — LAN with TLS, a
  Tailscale/ZeroTier overlay, or loopback behind the operator's own HTTPS
  reverse proxy — with DNS-SD (`_dships._tcp`) advertising when the platform
  offers it.

## Install and enable

The package is a bundle: `package.json` declares `dsh.bundle.patch` and the
patch inserts the row `ios-access-settings` for plugin name `dsh-ios-access`.
Install it through the plugin manager (`install_bundle`), then enable the
`ios-access-settings` row. There is no build step, no dependency to install, and
no script to run: the plugin is plain ESM JavaScript for Node 20 and newer.

State lives under `<dshHome>/ios-access/`:

```
ios-access/
  devices/<deviceId>.json   one file per paired device
  settings.json             the reachability selection (owner-only, 0600)
```

`pairing.json` is reserved by the contract and is not written: the pairing
window is intentionally memory-only. `settings.json` holds only the last
selection made in Settings → iOS access (`version`, `profile.mode`,
`profile.bindAddress`, `profile.publicOrigin`, `updatedAt`); it is what makes a
selection outlive the process. The row in `cordis.patch.yml` stays the source
of every other value.

## Configuration

Every value below is a field of the row's `config`. The defaults are the ones
the patch writes, except `mode`/`bindAddress`/`publicOrigin`, which are omitted
from the patch on purpose (see the paragraph after the table).

| Field | Default | Meaning |
|---|---|---|
| `stateDir` | `dshHomePath('ios-access')` | State directory; `instanceId` is its SHA-256, first 16 hex characters |
| `listenHost` | `127.0.0.1` | Concrete IPv4/IPv6 literal; `0.0.0.0` and `::` are rejected |
| `listenPort` | `3445` | Listener port; `0` asks the OS for one |
| `lanMode` | `false` | Required for a non-loopback listener; also requires `tls.mode: provided` and a named `trustedAuthorities` entry |
| `trustedAuthorities` | `[]` | The authorities a phone uses to reach the listener; the first one becomes the pairing origin in LAN mode |
| `tls` | `{ mode: 'disabled' }` | `disabled` is allowed on a loopback listener only; `provided` needs absolute `certFile` and `keyFile` |
| `mode` | `lan` | Reachability profile: `lan`, `overlay` or `reverse-proxy`; **when set, it owns the bind address and ignores `listenHost`/`lanMode`** |
| `bindAddress` | `127.0.0.1` | Concrete literal the profile binds; never `0.0.0.0`, `::`, `*` or a zoned address |
| `publicOrigin` | `null` | Reverse-proxy mode only: the `https://host[:port]` origin the phone dials |
| `mdns` | `{ enabled: false, label: null }` | Advertise `_dships._tcp`; `label: null` derives the host label from the OS hostname |
| `pairingTtlMs` | `120000` | Pairing window lifetime, 10 000–600 000 |
| `deviceTtlMs` | `7776000000` | Absolute device lifetime (90 days) |
| `sessionTtlMs` | `28800000` | Session lifetime (8 h); may not exceed `deviceTtlMs` |
| `maxDevices` | `null` | **`null` means unlimited**; a number is an operator-named cap |
| `maxSessions` | `256` | Named bound on live sessions |
| `maxConnections` | `256` | Named bound on open proxied connections and upgrades |
| `maxBodyBytes` | `167772160` | Proxied request body cap (160 MiB) |
| `requestTimeoutMs` | `120000` | Proxied request timeout |
| `rateLimitWindowMs` | `60000` | Pairing rate-limit window |
| `maxPairingAttempts` | `8` | Pairing attempts per window per source |
| `maxRateLimitKeys` | `512` | Rate-limit table size; a full table fails closed |

`maxDevices: null` is the point of the registry: there is no count check at
boot and no implicit cap. Only an explicit number is enforced, and then the
pairing answer is `409 DEVICE_CAPACITY` — never the contract's forbidden
`DEVICE_LIMIT`.

`mode`/`bindAddress`/`publicOrigin` are omitted from `cordis.patch.yml` on
purpose: a fresh install keeps the loopback default, and a selection made in the
settings page is stored in `settings.json`. A hand-written row is honoured too
and overrides that file at boot; an unusable persisted selection (for example a
LAN profile whose TLS files were removed) is logged and ignored rather than
leaving the host unreachable.

## Reachability (CONTRACT.md §8)

The plugin needs no platform-specific code: it runs identically on Windows,
Linux, Docker, Synology DSM, fnOS and macOS, and only the way the phone finds
the machine differs. That difference is one **listen profile**:

| Mode | Listener | Pairing origin | TLS |
|---|---|---|---|
| `lan` | every ticked address (default loopback) | the primary ticked address | required on a **public** address; a **private** one (RFC 1918, CGNAT, ULA, link-local) may listen in plaintext, because a home NAS usually has no certificate and the iOS client allows cleartext only for local networks (`NSAllowsLocalNetworking`) |
| `overlay` | the chosen Tailscale/ZeroTier address | that address | optional on a recognised overlay range, because the overlay encrypts the hop; required on any other address |
| `reverse-proxy` | loopback only | `publicOrigin` | terminated by the operator's proxy; the listener stays plaintext on loopback |

Several addresses may be selected at once: the settings page renders them as
checkboxes, each becomes its own listener on the shared `listenPort`, and the
pairing card lets you pick which one the QR code carries (a phone on the LAN and
a phone on the tailnet dial different origins). One address failing to bind does
not take the others down; `state().failures` names it and the page shows why.

`GET /api/ios-access/network` returns the candidate addresses (non-loopback
IPv4/IPv6, classified `lan`, `tailscale` from `100.64.0.0/10`, `zerotier` from
`10.147.0.0/16` or a `zt*` interface, `docker` from `172.17–31.*` on
`docker0`/`br-*`, else `other`), the current profile and origin, the mDNS state,
and the authorities the trusted-host fence needs. Preference order for the
default is Tailscale, LAN, ZeroTier, other, Docker, IPv4 first.

`POST /api/ios-access/network/select` with `{ mode, bindAddresses, publicOrigin? }`
(`bindAddress` is still accepted as a one-element shorthand)
validates the selection, rebinds the listener (restoring the previous bind if
the new one fails with `409 REBIND_FAILED`), persists it, updates
`connection.trustedHosts`, and restarts discovery. Every rejection is
`400 BAD_REQUEST` with a message naming the field.

DSH validates `connection.trustedHosts` at load and exposes no setter, so the
live update replaces the contents of the validated array in place: entries the
operator configured are never removed, and only the entries this plugin added
are withdrawn on the next selection. When the array is not reachable (a future
DSH that wraps it), the answer carries `trustedHosts.restartRequired: true` and
the required authorities, and the settings page shows the restart hint instead
of pretending the fence changed.

Discovery publishes `_dships._tcp` with TXT `{v:1, iid:<instanceId>,
name:<host label>}`, an SRV record to the bound address and port, and A/AAAA
records. `avahi-publish-service` (Linux, DSM, fnOS) and `dns-sd` (macOS,
Windows with Bonjour) are preferred when they are on `PATH`; otherwise a
dependency-free responder joins `224.0.0.251:5353`, answers PTR/SRV/TXT/A
questions, re-announces before the TTL lapses, and sends a TTL-0 goodbye on
disable or shutdown. `mode=reverse-proxy` publishes nothing, because there is no
LAN address a phone could use.

## Pairing

1. In **Settings → iOS access**, choose **Open pairing window**. The page shows a
   QR code and the `dshios://pair?…` URL, and states when the window closes.
2. The app scans the QR code and posts the pairing token to `POST /ios/auth/pair`
   with a device label, platform, and client version.
3. The host answers `deviceId`, `deviceToken`, `sessionToken` and their expiry.
   The window is now closed: the token cannot be replayed.
4. The app uses `sessionToken` as `Authorization: Bearer …` plus `X-Device-Id`
   on every proxied request, and `deviceToken` on `/ios/auth/renew` to get a new
   session (also 8 h) and on `/ios/auth/probe` to check itself.

Only one pairing window exists at a time; opening another replaces it. A wrong
token answers `PAIRING_INVALID` and leaves the window open, so a typo does not
cancel pairing.

## Security model

- **Management surface.** `/api/ios-access` requires a live DSH peer *and* a
  loopback socket from an `owner` principal. Anything else, including a remote
  browser session on a LAN-bound DSH, answers `403 NOT_LOOPBACK`.
- **Pairing tokens.** 32 random bytes, base64url, one-shot, memory only; only the
  SHA-256 digest is held, and a successful pair clears it.
- **Device tokens.** 32 random bytes, returned once; the registry stores the
  SHA-256 digest only, so a copied state directory yields no usable credential.
- **Sessions.** In-process only; a host restart ends them and the device token
  renews them.
- **Proxy.** The app never holds a DSH credential. The plugin mints its own
  owner session with the DSH `authentication-token` `/connect` exchange, caches
  the signed cookie, renews it on rejection, and injects it after stripping
  `Authorization`, `X-Device-Id`, `Cookie` and `Host` from the app's request.
- **Upgrades.** Only `/api/remote.mux` may be upgraded; every other upgrade path
  answers `403`. Frames are relayed as raw bytes, never decoded or re-encoded.
- **Rate limiting.** Fixed window, 8 attempts per 60 s per source, with a
  bounded key table that fails closed: when the table is full, an unseen source
  is refused rather than admitted.
- **LAN.** A non-loopback listener is refused without `lanMode: true`, a concrete
  address, TLS, and a named authority, because the device token must not cross
  the LAN in clear text.
- **Overlay.** A plaintext listener is accepted only on an address that belongs
  to a Tailscale or ZeroTier range, where the transport is already encrypted;
  every other address needs `tls.mode: provided`. The distinction is enforced on
  the address value, so renaming an interface cannot downgrade it.
- **Reverse proxy.** The listener stays on loopback and the profile requires an
  `https` public origin without credentials, a path, a query or a fragment. The
  proxy, not the plugin, is the TLS endpoint; the plugin never trusts
  `X-Forwarded-*` headers for admission.
- **Host fence.** Every authority a profile adds to `connection.trustedHosts` is
  a bare canonical `host[:port]`; DSH validates the same spelling at load, and
  the adapter reuses it, so a typo fails loudly instead of widening the fence.

## Limitations

- **Upstream token discovery.** The plugin finds the DSH launch token through
  the public `webserver/entry-url` event, because `authentication-token` keeps
  it in a module-private map. If a host publishes no token-bearing entry, every
  proxied request answers `503 UNAUTHENTICATED`; the plugin never proxies
  unauthenticated.
- **A body-carrying request whose cookie was rejected is answered, not retried.**
  Refreshing the cookie mid-upload would mean buffering the body. The proxy
  renews the cookie and answers the app with the upstream status; the app's own
  retry then succeeds.
- **`renew` and `probe` scan the registry.** Only digests are stored, so there is
  no plaintext-token index to look up; the scan is linear in device count and
  runs only on those two endpoints.
- **No HTTPS upstream support beyond loopback self-signed material.** The
  upstream hop is this machine's own listener; a TLS upstream is dialled with
  certificate verification disabled for that loopback hop only.
- **No device-hub registration.** Paired phones are not published to DSH's
  device directory, so they do not appear in DSH's own device list.
- **One pairing window.** A second operator opening a window replaces the first;
  there is no per-operator queue.
- **`tls.mode: managed` is reserved, not implemented.** A fresh certificate is
  never provisioned or renewed; `provided` (your PEM files) and a reverse proxy
  that terminates TLS are the two supported answers.
- **The trusted-host update is a best-effort live patch.** DSH 0.3.0-rc.2 reads
  the validated `connection.trustedHosts` array on every request but offers no
  setter; the plugin replaces that array's contents. A DSH release that hides
  the array degrades to `trustedHosts.restartRequired: true` plus the list to
  paste into the connection row — never a silent allow.
- **mDNS is platform-dependent.** The internal responder needs one external IPv4
  interface, a free UDP 5353 and multicast on that link; IPv6-only hosts fall
  back to a manual address. On macOS the app's Local Network permission and on
  Windows an installed Bonjour determine whether discovery works at all. None of
  that is observable from the plugin, so `GET /network` reports the detected
  provider and the reason discovery is off instead of guessing.
- **Unverified at runtime.** The browser rendering of the settings page and the
  `/connect` exchange against a live DSH were not exercised here; see the test
  suite for what is verified. The same holds for a real Avahi/Bonjour
  publication, Windows/DSM/fnOS firewalls, Docker networking modes, macOS Local
  Network permission, Tailscale/ZeroTier transports and certificates; the
  platform procedures are documented in `docs/NETWORKING.md`.

## Coexistence

The plugin owns no route it does not register: `/api/ios-access` and its own
listener. It does not touch `/api/mobile-access` (dsh-mobile), `/dsh-go`
(dsh-go-bridge), or `/api/remote.mux` (DSH itself, which this plugin only
proxies). Running all three side by side is expected: dsh-mobile serves the
browser, dsh-go-bridge serves the dsh-Go client, and this plugin serves the
native iOS app. Only this plugin's listener and state directory are new; a
different `listenPort` is the one thing to change if another plugin already
holds 3445.

## Tests

`node --test test/` in the package runs the suite: configuration resolution
(including `maxDevices: null`), the device registry (unlimited count, corrupt
quarantine, atomic 0600 writes, digest-only storage), the pairing window,
the rate limiter's fail-closed table, QR structural invariants plus a
module-for-module reference vector, the proxy's header handling and upgrade
allowlist, the management and client endpoints end to end against a fake DSH,
the address inventory and mDNS detection with injected interface tables and a
PATH lookup double, profile validation and origin/trust derivation, the DNS-SD
encoder against a hand-derived byte vector (PTR/SRV/TXT/A, compression, query
answers, TTL-0 goodbye, publisher-CLI delegation), the network routes including
a real listener rebind and a failed-rebind restore, `settings.json` persistence
and corruption handling, and the client module's slot registration and
dictionary parity with `locale/*.json`.

## 升级

DSH 本身**不会自动更新已安装的 bundle**：启动 profile、升级 DSH、后台检查，都不会重新解析已安装的版本，profile 里的 pnpm lockfile 才是当前版本。所以「有新版本」一定是一次显式操作：

| 当初的安装方式 | 升级方式 |
|---|---|
| npm 包名（`dsh-ios-access@^0.2.3`） | Web 界面 → Plugins → 本 bundle → **Versions → Update**，或 `dsh plugin --profile web update dsh-ios-access` |
| 固定 commit（`git+…#<sha>&path:/plugin`） | 用新 commit 的 spec 再装一次 |
| 本地目录（`link:`） | 在 checkout 里 `git pull`，然后重启 profile |
| tarball（`…/releases/download/plugin-v0.2.3/dsh-ios-access-0.2.3.tgz`） | 装新版本的 tarball |

命令行安装或升级之后要**重启该 profile**（从 Web 界面的 Plugins 页安装则立即生效）。装完确认：

```sh
dsh plugin --profile web why dsh-ios-access
curl -s http://127.0.0.1:3445/ios/health     # {"ok":true,…,"version":"0.2.1"}
```

`engines.dsh: ^0.3.0-rc.2` 会在安装前校验；主机上的 DSH 版本不匹配时安装会被直接拒绝，而不是装上一个跑不起来的包。iOS 客户端的升级走另一条路：App 内「检查更新」从 GitHub Release 取未签名 IPA，见仓库的 `docs/INSTALL.md`。
