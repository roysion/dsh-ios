# Architecture

One page. This project has three cooperating pieces plus the frozen interface
contract in [`docs/CONTRACT.md`](CONTRACT.md), which is the single source of
truth for the wire protocol. When the two implementation tracks (plugin and iOS
app) diverge, the contract is fixed first.

## The three pieces

1. **Plugin access layer (`plugin/`, npm name `dsh-ios-access`).** A pure-ESM
   DSH plugin bundle with no build step. It registers an admin route
   `/api/ios-access` on the DSH webserver (management plane only: pairing, device
   list, revoke, reset, health) and starts its own listener on `127.0.0.1:3445`
   by default. In LAN mode it must bind a specific address, never `0.0.0.0`, and
   record that authority in `connection.trustedHosts`. Device state lives under
   `<dshHome>/ios-access/`, one JSON file per device, so there is no central
   counter to keep consistent.

2. **DSH's own `/api` and `/api/remote.mux`.** These are DSH's endpoints, not
   ours. The plugin does not register them; it **reverse-proxies** to them on
   loopback after swapping the device's bearer token for DSH's owner identity.
   The multiplexed streaming endpoint `/api/remote.mux` is the one WebSocket
   upgrade the proxy allows; every other upgrade is refused.

3. **SwiftUI iOS client (`ios/`).** A native SwiftUI app, iOS 16+, no third-party
   dependencies (SPM is empty). It has a transport layer (`RpcTransport`) that
   wraps single-call RPC and the multiplexed event stream, and UI that depends
   only on protocol abstractions (`ChatModel`, `HostStore`), never on
   `URLSession` directly. `DshIOS/Core` does not import SwiftUI.

## Auth path

Pairing is the only human step. After that everything is machine tokens:

1. The user opens pairing in DSH and sees a QR encoding a `dshios://pair?...` URL
   that carries the origin, the `instanceId`, and a one-time pairing token.
2. The app opens that URL and calls `POST /ios/auth/pair` on the plugin listener
   with the token, a device label, platform, and client version. On success it
   receives a `deviceId`, a long-lived `deviceToken` (only its sha256 is stored
   server-side), and a short-lived in-process `sessionToken`.
3. For every subsequent request the app sends `Authorization: Bearer <sessionToken>`
   plus `X-Device-Id: <deviceId>`.
4. The proxy strips both headers and re-attaches the plugin's **owner** cookie for
   DSH. The plugin obtains that cookie by calling DSH's external-client `/connect`
   flow with the launch token, and refreshes it when it expires. The device
   never holds DSH owner credentials; it only ever holds a device token scoped to
   its own pairing.
5. A `401` from upstream triggers one silent renew. A `403` or a
   `PEER_IDENTITY_MISMATCH` is escalated to "re-pair", because it means the device
   identity no longer matches.

## Coexistence with sibling projects

This plugin deliberately does not own the routes that the other mobile projects
use. All three can run side by side in one DSH profile without route or state
collisions:

| Project | Route it owns | Port | State dir |
|---|---|---|---|
| dsh-ios-access (this) | `/api/ios-access` (admin only) | `127.0.0.1:3445` | `<dshHome>/ios-access/` |
| dsh-mobile | `/api/mobile-access` | (its own) | `<dshHome>/mobile-access/` |
| dsh-go-bridge | `/dsh-go` | (its own) | (its own) |

- **`dsh-mobile`** serves `/api/mobile-access` and keeps state in
  `<dshHome>/mobile-access/`. Its listener and state directory are entirely
  separate, so both bundles can be enabled at once. The only shared rule is that
  each bundle must keep its own row id and its own route prefix.
- **`dsh-go-bridge`** serves `/dsh-go` and proxies to a Go backend. Again, a
  distinct route and process, no overlap with ours.
- The **bundle row ids** stay unique across the profile: this project uses
  `ios-access` and `ios-access-settings`, and must not collide with
  `mobile-access` or `dsh-go-bridge`.

## The no-device-cap design

The device registry has no fixed ceiling. This is a deliberate design decision,
not an omission:

- **One file per device.** Each device is a JSON file named by its `deviceId`
  under `<dshHome>/ios-access/devices/`. There is no shared array to append to and
  no counter to read-modify-write, so concurrent pairings cannot corrupt a count.
- **`maxDevices: null`.** The setting is explicitly null in `cordis.patch.yml`.
  The code treats null as "no limit". There is no implicit constant anywhere that
  caps devices; a caller that wants a cap must set `maxDevices` to a number.
- **No boot-time count validation.** Startup does not count devices and refuses to
  run when over some threshold. The registry simply loads whatever files exist.
- **Honest counts.** `GET /api/ios-access/devices` returns the real `count` and
  never truncates the list.
- **What still applies.** The only limits are Apple's free-tier ones (3 device
  registrations per 7 days, 10 App IDs per 7 days) at signing time, and a rate
  limit of 8 pairing attempts per minute per source on the pairing endpoint. Those
  are external constraints, not a registry cap. There is deliberately no
  `DEVICE_LIMIT` error: pairing can fail with `RATE_LIMITED` or a pairing-token
  error, but never with a device-count refusal.
