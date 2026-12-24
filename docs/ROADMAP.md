# Roadmap and verification ledger

Each item states what was checked and how. "Verified" means it was observed on a
real DSH instance or in CI, not merely written.

## Phase 0 — Foundations

- [x] Repository layout `plugin/`, `ios/`, `docs/`, `.github/workflows/`.
- [x] `docs/CONTRACT.md` frozen, then amended with the measured wire format (see Phase 5).
- [x] XcodeGen spec `ios/project.yml`; the committed `Info.plist` stays authoritative.
- [x] `ios-ipa.yml`: unsigned device build → IPA → SHA256 → release on `v*`, plus version derivation from the tag and an `Info.plist` contract assertion.
- [x] `plugin-ci.yml`: Node 22/24 matrix, `node --test`, syntax/packaging checks.
- [x] `plugin-publish.yml`: manual npm publish with a dry-run input (needs an `NPM_TOKEN` secret).
- [x] `docs/INSTALL.md`, `docs/ARCHITECTURE.md`, `docs/NETWORKING.md`, `docs/COEXISTENCE.md`, `README.md`, `LICENSE`, `THIRD_PARTY_NOTICES.md`.

## Phase 1 — Plugin access layer

- [x] Listener on `127.0.0.1:3445`; three reachability profiles (LAN, Tailscale/ZeroTier overlay, reverse proxy) with `0.0.0.0`/`::`/`*` refused.
- [x] Admin routes `/api/ios-access/{pairing/open,devices,devices/revoke,devices/reset,health,network,network/select}`.
- [x] QR pairing: one-shot 32-byte token, sha256-only storage, 120 s window, 8 attempts/min/source.
- [x] One JSON file per device under `<dshHome>/ios-access/devices/`; `maxDevices: null`; no boot-time count check.
- [x] Authenticated reverse proxy to DSH `/api` and `/api/remote.mux`; owner cookie from `/connect`, with a single replay of a buffered body when the cookie was revoked underneath.
- [x] WebSocket allowlist: only `/api/remote.mux` upgrades.
- [x] `node --test`: 100 tests across 9 files.

## Phase 2 — iOS core transport

- [x] `JSONValue`, `Envelope`, `HttpCarrier`, `MuxSocket`, `EventsStream`, `HostSession`, `SessionApi`, `Projection`, `DeviceAuth`.
- [x] Keychain pairing store per host origin; one silent renew on 401.
- [x] `Core` free of SwiftUI imports; every failure funnels through `DshError`.
- [x] Protocol corrected to the measured wire format: unary calls over HTTP, streams over the mux with `endpoint`, descriptor-exact `args`, `$events` ready inside `item.value`, `outcome` for waterfall answers.

## Phase 3 — SwiftUI client

- [x] Pairing (QR scan, `dshios://` deep link, manual origin), unlimited host list.
- [x] Session list; streaming chat driven only by `HostStore`/`HostChatModel`.
- [x] Approval and question cards answered in place, removed when another client answers.
- [x] Reconnect with 0.5/1/2/4/8/10 s backoff and 50–100 % jitter; `$events` reopened per generation.
- [x] In-app update: GitHub release check, progress download, SHA256 verification, automatic share sheet, Files fallback.
- [x] Settings: connection, identity, models, appearance, diagnostics, update, about.
- [x] `ios/DshIOSTests/` (8 files, 76 test methods) — executed on an iPhone
  simulator by `ios-tests.yml`: **76 tests, 0 failures**. The build host has no
  Swift toolchain, so the tests are run by GitHub's free macOS runners; see the
  Phase 5 ledger for the two failures the first real run exposed.

## Phase 4 — Hardening and release

- [x] Pairing rate limit verified live (the probe waits out `429 RATE_LIMITED`).
- [x] Body/timeout/WS-frame limits unit-tested; body replay limited to 16 MiB.
- [x] `GET /api/ios-access/devices` returns honest, untruncated counts (verified at 8 devices).
- [x] Docs pass: limits, troubleshooting, enterprise-cert warning.
- [x] `v0.1.0` released: `DshIOS-unsigned.ipa` (1,813,327 bytes) + `SHA256SUMS`, CI asserting "unsigned" and the `Info.plist` contract.
- [x] `v0.1.1` released: `DshIOS-unsigned.ipa` (1,817,790 bytes) + `SHA256SUMS`;
  the in-app update checker resolves it through `releases/latest` and the asset
  digest matches the published checksum.
- [x] `v0.1.2` released from the commit that fixed the two test expectations
  (`DshIOS-unsigned.ipa`, 1,478,553 bytes, build 11). The scheme now pins
  `gatherCoverageData: false`, so this is the first app binary built without
  coverage instrumentation: `v0.1.1` carried a 114,688-byte `__LLVM_COV` segment
  and ~1.4 MB of extra `__LINKEDIT`, which accounts for the ~340 KB IPA
  difference on an otherwise similar source tree. Two releases now exist, so the
  in-app update flow has something real to react to.
- [ ] Plugin published to npm (`plugin-publish.yml` needs an `NPM_TOKEN`).

## Phase 5 — Verification ledger

Measured with `tools/probe-client.mjs` against a real DSH instance
(scratch `DSH_HOME`, plugin on its own port and ledger):

| Check | Result |
|---|---|
| `GET /connect?token=…&interactions=answer` | 302 + owner Cookie |
| `POST /api/ios-access/pairing/open` | one-shot token, inline QR SVG, `dshios://` pair URL |
| `POST /ios/auth/pair` × 8 | all accepted; **no device cap** |
| `GET /api/ios-access/devices` | `count` matches the ledger; no token digests exposed |
| `POST /api/session/list` through the proxy | `200`, `result.ok`, `value.items[…]` |
| `POST /api/models/catalog` through the proxy | `200`, keys `default, routableProviders, groups, failures` |
| Unknown method | HTTP `404` (not an `ok:false` envelope) |
| `WS /api/remote.mux` + `$events` | first item `value` = `{type:"ready",clientId,host}` |
| `POST /api/ios-access/devices/revoke` | `200`; the revoked device then gets `401` |
| Three plugins in one profile (`dsh-mobile`, `dsh-go-bridge`, `ios-access`) | all routes registered, no duplicate-path/parse/port error — `docs/COEXISTENCE.md` |
| `ios-tests.yml` — `xcodebuild test` on an iPhone simulator | **76 tests, 0 failures** (`Executed 76 tests, with 0 failures`) |

The first real simulator run (run `50985044308`) failed two assertions, both of
which were test bugs rather than product bugs:

| Failing assertion | Cause | Fix |
|---|---|---|
| `MuxFrameTests` — raw text contains `"endpoint":"session/follow"` | `JSONEncoder` escapes `/` as `\/`, so the encoded bytes differ while the JSON value is identical | compare the decoded value instead of the raw text |
| `TranscriptTests` — `XCTAssertFalse(isStreaming)` after a durable `assistant/message` | the turn is still open at that point; `isStreaming` is cleared by `turn/end`, not by a committed message | assert `isStreaming` stays true, with the reason in the test |

The same commit also resolved a Swift 6 concurrency diagnostic the Linux
type-check surfaced: the `@Sendable` loss handlers in `HostSession` resolved
their `weak self` *inside* the `Task` hop, which is a capture of a mutable
binding in concurrently-executing code; the weak reference is now resolved
before the hop.

Because no Swift toolchain exists on the build host, the Core layer and all
eight test files are additionally type-checked off-device against a Linux Swift
5.9 toolchain, with small stand-ins for `Combine`, `Security`, `CryptoKit` and
`XCTest` (14 sources + 8 test files, **0 type errors**). Executing the tests
there is not yet reliable — the `@MainActor` `HostStore` cases stall on Linux,
which looks like a harness limitation rather than a product bug — so the harness
is used for type-checking only and `ios-tests.yml` on macOS stays the
authoritative gate for behaviour.

## Phase 6 — LAN reachability (field report)

Three defects reported from the running install, and what they turned out to be:

| Report | Cause | Fix |
|---|---|---|
| "Saving the network fails for every choice" | `lan` mode refused a plaintext listener on *any* non-loopback address, and the settings page had no way to provide TLS, so on a certificate-less NAS every address choice was rejected — loopback was the only thing that saved | plaintext is now allowed on **private** addresses (RFC 1918, CGNAT, ULA, link-local); a public address still requires TLS. The app gains `NSAllowsLocalNetworking`, which is what makes cleartext to a private address legal on iOS |
| "Can it listen on several addresses?" | one selection bound exactly one address, so LAN and tailnet could not both work | a selection now takes `bindAddresses[]` (up to 8): one listener per address on the shared port, one origin each, and the pairing card lets you pick which origin the QR carries. A per-address bind failure is reported instead of sinking the whole selection |
| "The QR code is covered by the address text" | `qrSvg` emitted a fixed `extent × 6` pixel width (222–246 px) inside a 180 px box, so the SVG overflowed the card and painted over the neighbouring column | the SVG is fluid (`width="100%"` + `preserveAspectRatio`) and the box is a fixed, non-shrinking, `box-sizing: border-box` square; a fixed pixel size is still available as an option |

The page also stopped letting a doomed selection reach the server: it now names
the requirement it cannot meet (public address without TLS, overlay address that
is not Tailscale/ZeroTier, missing public origin, nothing ticked) and disables
the button, instead of showing the same generic failure for every choice.

Plugin version 0.2.0; client `v0.1.3` (1,478,598 bytes, build 12, ATS
`NSAllowsLocalNetworking` asserted in CI). `SETTINGS_VERSION` is 2 — a
version-1 `settings.json` (a single `bindAddress`) still loads as a
one-listener selection. Verified against a real DSH instance booted with the new
plugin (scratch `DSH_HOME`, port 3547): the selection
`{mode: lan, bindAddresses: [192.168.88.225, 127.0.0.1]}` returned two listeners,
both answered `/ios/health`, `/pairing/open` produced a different origin per
address, and the choice persisted in the version-2 shape.

## Phase 7 — Session list parity and a full sweep (field report 2)

The second field report had three parts: the phone's session list does not look
like DSH's; the update card should be a floating card with progress and an
automatic share sheet; and "查修 bug" everywhere.

### Workspace grouping (this is why the list looked flat)

The phone only knew `session/list` + `$events`, and neither carries a workspace:
`SessionSummary` has no `workspaceId`, and (measured) **no `archived` field
either**, so the old "已归档" badge and the archived filter could never fire.
Membership, pins and the archive set live in `workspace/follow` — an endpoint the
client never opened.

Now measured against a live Host and implemented:

| Fact | Wire |
|---|---|
| Workspace, its manual session order | `{type:"baseline", value:{items:[{workspaceId,path,title,sessionIds,…}], archivedSessionIds, pinnedSessionIds}}` |
| Session created in a workspace | `session/create {request:{workspaceId}}` → id appears in that workspace's `sessionIds` |
| Session created with `cwd` only | belongs to **no** workspace → ungrouped bucket |
| Pin / archive | `workspace/pinSession`, `unpinSession`, `archiveSession{stopActivity?}`, `unarchiveSession` |

`SessionGrouping` reproduces the desktop derivation from
`packages/client/ui-workspace/src/client/tree.ts`: sections in the Host's
workspace order with an ungrouped bucket last; inside a section the blank
placeholder leads, then pinned rows in their existing order, then the rest in
the Host's order; the ungrouped bucket sorts by recency first. The list renders
collapsible sections (persisted per host), a per-workspace "new session" button,
pin/unpin, archive/restore (archiving a running session offers "停止并归档") and a
greyed archived state. `GET`ting the list before the baseline arrives still
renders the old flat layout, so an older Host keeps working.

### Bugs found and fixed by the sweep

| Where | Defect | Fix |
|---|---|---|
| `Components.swift` `MonoBlock` | capped height but only scrolled horizontally, so long commands/JSON were clipped with no way to read the rest (worse at large Dynamic Type) | two-axis scroll |
| `Components.swift` `RelativeTime` | formatters followed the device locale, so a non-Chinese phone read "刚刚" next to "3 min ago" | pin `zh_Hans` |
| `ios-tests.yml` | the failure summary grepped `test.log` from the repo root while the test step wrote `ios/test.log`, so it always printed nothing | `working-directory: ios` |
| `ios-ipa.yml` | a manual dispatch without `marketing_version` built with `project.yml`'s 0.1.0 and skipped the version assert — a release could ship a wrong version | fail closed |
| `project.yml` | `ONLY_ACTIVE_ARCH=NO` applied to Debug too, slowing every simulator build | Release only |
| `SettingsView` | "协议与安装文档" linked the upstream README; force-unwrapped URLs; a failed reconnect only reported when the state was `.offline` | correct links, no force unwrap, report every non-connected outcome |
| `ios-tests.yml` | a `v*` tag push queued a **second** simulator run: path filters are not applied to tag events, so the tag rebuilt the tree that had just passed on `main`, competing with the IPA build in the same scarce macOS arm64 pool | `push` is restricted to `branches: [main]`; a tag is a build request, not a test request |

### The update card

The flow already existed (check → download with byte progress → SHA-256 gate →
automatic `UIActivityViewController`), but three things kept the user from
seeing it work:

| Problem | Fix |
|---|---|
| The card was an overlay at the *bottom* of the root view, exactly where the tab bar and the keyboard live | it floats at the top now, above the content, with the card chrome it already had |
| The feed was polled **once per launch**, so a release published while the app was backgrounded was never offered | the app re-checks when it returns to the foreground (the checker's 30-minute throttle still gates the request) |
| A dismissal hid the banner for good, because nothing reset it | a *different* release on offer clears the dismissal; the same one stays hidden until 稍后/跳过 is undone in settings |
| Swiping the share sheet or the pairing sheet away left its `item` binding non-nil | both sheets clear it `onDismiss` |

### Core defects found by the deep sweep

The transport sweep went through `Core/` against the Host's TypeScript and found
these; each is fixed in the same round.

| Severity | Defect | Fix |
|---|---|---|
| blocker | every non-image attachment (PDF, zip, text) was refused: `uploadFile` always sent `mediaType`, which selects the Host's *image* branch, and that branch accepts only png/jpeg/webp/gif | only a type the Host accepts is sent; anything else goes through the stream branch with no type at all |
| blocker | normal camera-roll photos are HEIC, which the same branch rejects — it would only ever fail on a real phone | non-accepted photos are re-encoded to JPEG before queueing |
| blocker | two concurrent `connect()` calls opened two `$events` generations and the loser's ready-waiter was never resolved, so `connectIfNeeded()` could hang forever (list + chat, or pull-to-refresh during the first connect) | `connect()` is single-flight; a superseded `$events` generation fails its waiter instead of orphaning it |
| major | a superseded `$events` pump reported its loss against the *current* generation, tearing down the fresh one on every reconnect | the pump reports against the generation it was opened for |
| major | the approval card could never show the command: the Host's approval event has no `command`, and the desktop resolves it from the log | the tool call's `arguments` are matched by `callId` and shown |
| major | the chat title was read from `projections.title`, but the Host nests it at `projections.values.title` | read the nested path (flat shape still accepted) |
| major | re-pairing or revoking left open chats bound to the dead `HostSession`, so they kept failing with `needsPairing` | pairing, revoke and remove all drop that host's chat models |
| minor | a hard 401 was marked retryable, so a revoked device burned six retries before reporting | 401 is not retryable |
| minor | a `session/list` row without a `sessionId` decoded to an empty id and collided in `ForEach` | empty ids are dropped |

Still open (deliberately, with reasons in the next section): subagent-raised
approvals are filtered out of the parent chat and there is no child-session
screen; chat models and their `session/follow` streams are not released when a
chat is closed; `workspace/follow` has no test coverage of a reconnect mid-stream.

Not yet verified, and why:

- **Anything on a real iPhone.** The client compiles in CI but has never been
  launched on a device; the message/approval round trip is the first thing to
  exercise after installing.
- **The in-app update flow end to end.** Three releases now exist, so a v0.1.1
  install has something newer to find; the download path is still unexercised.
- **`session/follow` transcript assembly.** Needs a live model turn.
- **mDNS discovery in the client.** The plugin advertises `_dships._tcp` and
  `Info.plist` declares `NSBonjourServices`, but the iOS app has no `NWBrowser`
  yet, so a host is still added by QR or by typing the address. Declaring the
  key without browsing is inert, not broken.
- **mDNS discovery, Windows/Docker/DSM/fnOS networking.** No such hardware here;
  see `docs/NETWORKING.md` for the assumptions.

## Release ledger

Older tags are recorded in Phase 4; everything from `v0.1.3` on is listed here.

| Tag | Build | `DshIOS-unsigned.ipa` | SHA-256 | How it was verified |
|---|---|---|---|---|
| `v0.1.3` | 12 | 1,478,598 B | `0c010fa7…01ef` | `releases/latest` resolves it and the asset digest matches `SHA256SUMS` |
| `v0.1.4` | 14 | 1,561,267 B | `68fea64e…cbfd` | 76 simulator tests green on `1c1fa65` (run `51079075704`, second attempt); the packaged `Info.plist` was re-read from the *downloaded* IPA — 0.1.4, `NSAllowsLocalNetworking`, `_dships._tcp`, min iOS 16.0 — and a local `sha256sum` of that download equals the published `SHA256SUMS` and GitHub's own asset digest |
| `v0.1.5` | 15 | 1,979,430 B | `c0ae7ba2…546e` | **76 simulator tests, 0 failures** on `db4c318` (run `51108226181`, attempt 8 — see below); the IPA was built and packaged by tag run `51111365734`, re-hashed here to the published `SHA256SUMS` and GitHub's asset digest, and its `Info.plist` re-read: 0.1.5, display name **DSH-IOS**, `NSAllowsLocalNetworking`, plus `AppIcon60x60@2x.png` and a populated `CFBundleIcons` — i.e. the generated icon really shipped |
| `v0.1.6` | 17 | 2,004,928 B | `ec35fca9…8ee3` | **76 simulator tests, 0 failures** on `830e3fd` (run `51230151328`, first attempt) *and* the IPA built + packaged by tag run `51230266501` on the same commit; the downloaded IPA re-hashed here to the published `SHA256SUMS` and GitHub's asset digest, plist re-read: 0.1.6, display name **DSH-IOS**, `NSAllowsLocalNetworking`, both `AppIcon*.png` present. The four Linux-runnable suites (`Transcript` 6, `EventsStream` 5, `MuxFrame` 6, `Envelope` 11) also pass locally |
| `v0.1.7` | 18 | 2,049,648 B | `07f9fd06…9fa4` | **76 simulator tests, 0 failures** on `f4143fc` (run `51237314713`, first attempt) and the IPA built + packaged by tag run `51237458649` on the same commit; the downloaded IPA re-hashed here to the published `SHA256SUMS` and GitHub's asset digest, plist re-read: 0.1.7, display name **DSH-IOS** |
| `v0.1.8` | 19 | 2,066,802 B | `bb5893d5…1ac6` | **76 simulator tests, 0 failures** on `ecfef42` (run `51256197548`, first attempt) and the IPA built + packaged by tag run `51256310304` on the same commit; the downloaded IPA re-hashed here to the published `SHA256SUMS` and GitHub's asset digest, plist re-read: 0.1.8, **DSH-IOS**, min iOS 16.0 |
| `v0.1.9` | 21 | 2,100,202 B | `5f416115…630b8` | **76 simulator tests, 0 failures** on `ff257849` (run `51374170634`, `Executed 76 tests, with 0 failures`, `** TEST SUCCEEDED **`) and the IPA built + packaged by tag run `51376605226` on the same commit — every step green including the Info.plist contract and the "no `_CodeSignature`" assertions. The downloaded IPA was re-hashed here to the published `SHA256SUMS` and GitHub's asset digest, and its plist re-read: 0.1.9, **DSH-IOS**, `dev.dshios.client`, min iOS 16.0, `NSAppTransportSecurity:NSAllowsLocalNetworking=true` (so a plaintext LAN host still connects), `NSBonjourServices: _dships._tcp`, both `AppIcon*.png` present, and no `_CodeSignature` (unsigned, as the workflow requires) |
| `v0.1.10` | 22 | 2,114,306 B | `4d10b24a…b741` | **86 simulator tests, 0 failures** on `230fa388` (run `51506967269`: `Executed 86 tests, with 0 failures`, `** TEST SUCCEEDED **`) and the IPA built + packaged by tag run `51508434225` on the same commit — every step green, including the Info.plist contract and the "no `_CodeSignature`" assertion. The downloaded IPA was re-hashed here to the published `SHA256SUMS` (identical) and its plist re-read: 0.1.10, build 22, **DSH-IOS**, `dev.dshios.client`, min iOS 16.0, `NSAppTransportSecurity:NSAllowsLocalNetworking=true`, `NSBonjourServices: _dships._tcp`, no `_CodeSignature`. Ships the Phase 13 fixes; the plugin they need is `plugin-v0.2.1` |
| `v0.1.11` | 23 | 2,113,898 B | `48b1dd3c…4cb2` | **87 simulator tests, 0 failures** on `81bf50eb` (run `51517961285`, attempt 2: `Executed 87 tests, with 0 failures`, `** TEST SUCCEEDED **`) and the IPA built + packaged by tag run `51515464787` on the same commit — every step green, including the Info.plist contract and the "no `_CodeSignature`" assertion. The downloaded IPA was re-hashed here to the published `SHA256SUMS` (identical) and its `Info.plist` re-read out of the archive: 0.1.11, build 23, **DSH-IOS**, `dev.dshios.client`, min iOS 16.0, `NSAppTransportSecurity:NSAllowsLocalNetworking=true`, `NSBonjourServices: _dships._tcp`, `CFBundleURLTypes: dshios`, `UIFileSharingEnabled`, both `AppIcon*.png`, 8 archive entries and neither `_CodeSignature` nor `embedded.mobileprovision`. Ships the Phase 13 second and third passes; the plugin they need is `plugin-v0.2.2` |
| `v0.1.12` | 24 | 2,135,327 B | `be1f87b3…5fa28` | **90 simulator tests, 0 failures** on `6737da03` (run `51543389763`: `Executed 90 tests, with 0 failures`, `** TEST SUCCEEDED **`) and the IPA built + packaged by tag run `51545038989` on the same commit — every step green, including the Info.plist contract and the "no `_CodeSignature`" assertion. The downloaded IPA was re-hashed here to the published `SHA256SUMS` (identical) and its `Info.plist` re-read out of the archive: 0.1.12, build 24, **DSH-IOS**, `dev.dshios.client`, min iOS 16.0, `NSAppTransportSecurity:NSAllowsLocalNetworking=true`, `NSBonjourServices: _dships._tcp`, `CFBundleURLTypes: dshios`, `UIFileSharingEnabled`, both `AppIcon*.png`, 8 archive entries and neither `_CodeSignature` nor `embedded.mobileprovision`. Ships Phase 14; the plugin this needs is `plugin-v0.2.3` |
| `v0.1.13` | 25 | 2,137,074 B | `44ee2055…759f2` | **90 simulator tests, 0 failures** on `6737da03` (run `51543389763`) and the IPA built by tag run `51563047525` (attempt 2 — attempt 1 was cancelled with `The job was not acquired by Runner of type hosted`); the downloaded IPA re-hashed here to the published `SHA256SUMS` (identical) and its plist re-read: 0.1.13, build 25, **DSH-IOS**, `dev.dshios.client`, min iOS 16.0, ATS local networking, `_dships._tcp`, 8 entries, no `_CodeSignature`. Ships the `/releases/latest` fix from Phase 14's addendum |
| `v0.1.14` | 26 | 2,144,577 B | `bd8e957b…10194` | **93 simulator tests, 0 failures** on `b4fec425` (run `51589052037`: `Executed 93 tests, with 0 failures`, `** TEST SUCCEEDED **`) and the IPA built by tag run `51589531628` (attempt 2, the first cancelled for runner capacity) on the same commit — every step green. The downloaded IPA re-hashed here to the published `SHA256SUMS` (identical) and its `Info.plist` re-read: 0.1.14, build 26, **DSH-IOS**, `dev.dshios.client`, min iOS 16.0, `NSAllowsLocalNetworking=true`, `_dships._tcp`, `UIFileSharingEnabled`, both `AppIcon*.png`, 8 archive entries, neither `_CodeSignature` nor `embedded.mobileprovision`. Ships Phase 15; the plugin it needs is `plugin-v0.2.4` |
| `v0.1.15` | 27 | 2,153,611 B | `72fc7232…710b` | **93 simulator tests, 0 failures** on `4035794e` (run `51604359307`: `Executed 93 tests, with 0 failures`, `** TEST SUCCEEDED **`) and the IPA built by tag run `51604461841` (attempt 3 — the first two were cancelled with `The job was not acquired by Runner of type hosted`). The downloaded IPA re-hashed here to the published `SHA256SUMS` and GitHub's own asset digest (identical) and its `Info.plist` re-read: 0.1.15, build 27, **DSH-IOS**, `dev.dshios.client`, min iOS 16.0, `NSAllowsLocalNetworking=true`, `_dships._tcp`, `UIFileSharingEnabled`, both `AppIcon*.png`, 8 archive entries, no `_CodeSignature`. Ships Phase 16 (the document picker); the plugin stays at `plugin-v0.2.4` |

`v0.1.4` took a detour worth recording, because it changes what a red build
means. Its tag-triggered run never reached a runner: `The job was not acquired
by Runner of type hosted even after multiple attempts`, with GitHub's own
annotation blaming macOS arm64 capacity. That is an infrastructure failure, not
a code failure — and it is why an earlier run of a *different* commit also
showed "failure" with no steps. A `workflow_dispatch` build with
`marketing_version=0.1.4` did get a runner; a dispatch build uploads to a
**draft** release named after the ref, so the assets were downloaded, hashed and
their `Info.plist` re-read on this host, and the draft was then promoted to
`v0.1.4` (`PATCH /releases/{id}`, `draft: false`, release notes attached). The
published tag therefore points at the commit whose artifacts were verified.

`v0.1.5` needed **eight** attempts for its simulator run. Seven were cancelled
after ~15 minutes in the queue with `The job was not acquired by Runner of type
hosted`, while the IPA build of the same commit — same runner pool — was picked
up within a minute. The eighth attempt actually ran: **76 tests, 0 failures** on
`db4c318`, with no `error:` lines in the log. The lesson is worth keeping: a red
macOS job can mean *nothing was executed at all*, and only the job's annotations
(`not acquired by Runner` vs. a real step failure) tell the two apart.

`v0.1.11` hit the same queue three times: run `51513302458` and run
`51517961285` attempt 1 each waited out the ~15-minute acquisition window and
were cancelled with the same annotation, before attempt 2 of the second run got
a runner and executed all 87 tests. `v0.1.11` is also the first tag whose
plugin-side fixes actually reached this NAS. The profile links `dsh-ios-access`
straight from the checkout, so the bundle's files were current while the
**running fiber still served the code it had loaded at boot** — `/ios/health`
answered `version: "0.2.0"` even though `plugin/lib/util.js` said `0.2.2`.
Reloading that one entry (`plugin_manager` disable → enable) moved the live
listener to `0.2.2` with the pairing state intact: same `instanceId`, and
`~/.dsh/ios-access/devices/` untouched, so no phone had to pair again. Without
that step a phone keeps talking to pre-`0.2.1` auth code no matter which app
build is installed.

## Phase 8 — Field report 3: the composer, the icon, another DSH

### "After sending a message the screen freezes, taps do nothing"

Three separate cliffs, all on the main thread, plus one way to get stuck for good:

| Cause | Where | Fix |
|---|---|---|
| Every streamed chunk re-published `items`, SwiftUI re-evaluated the reply row, and the Markdown layer parsed from scratch each time: `MarkdownParser.blocks` was a **computed property** and `InlineMarkdown.attributed` rebuilt an `AttributedString` for every block — a long answer was re-parsed dozens of times a second | `MarkdownText.swift` | a bounded memo (`MarkdownMemo`) for both parse steps; the paced streaming redraw drops from 20 Hz to 10 Hz, and past 2 000 characters the live draft is drawn as plain text |
| Each chunk also asked the `ScrollView` to re-stick to the tail | `ChatView` `.onChange(of: model.streamingText)` | non-animated tail follows are throttled to one per 80 ms |
| A burst of frames — a reconnect replaying `$events`, a `session/follow` snapshot — was drained by `for await` **without ever suspending**, because `AsyncStream` hands back buffered elements immediately; the main actor had no chance to draw until the burst ended | both pumps in `Projection.swift` | `await Task.yield()` every 16 items |
| `send` cleared `isSending` in a `defer`, so a prompt whose `await` never returned left the composer disabled with no way out but force-quitting the app | `HostChatModel.send` | a 30 s composer watchdog calls `abortStuckSend()`, turning a stuck send into an ordinary retryable error |

### The three things asked for in the same report

- **Quick model switch next to the input.** A chip above the field shows the live
  model (the catalog's display name when it is known, the id otherwise) and opens
  a picker grouped by provider, with the not-ready providers listed at the bottom.
  It switches *this session* through `session/selectModel` — a different thing
  from the client-wide default in Settings, which still exists and still applies
  only when the Host has restored no selection.
- **Host remark.** 备注主机名 sits in the chat overflow menu and in the session
  screen's menu; the name is local (`HostStore.rename`, the Host never sees it),
  and both screens read the store's copy of the host so the remark and the
  navigation title update immediately instead of after re-navigation.
- **App icon and name.** A generated 1024 px icon (full-bleed RGB, no alpha —
  iOS rejects icons with transparency) of a speech bubble carrying a `>_`
  prompt; `ASSETCATALOG_COMPILER_APPICON_NAME` is pinned in `project.yml`; the
  home-screen name is **DSH-IOS**. `ios/tools/make-app-icon.mjs` regenerates it
  with the standard library only, so the icon is reproducible rather than a
  mystery binary.

### Installing the plugin on another DSH

Measured against this DSH version's sources: **there is no bundle auto-update.**
Nothing re-resolves an installed bundle at profile start, at DSH upgrade, or in
the background — a profile keeps its pnpm lockfile until the user acts, and the
agent tool has no `update_bundle` action.

| Form | Install | How a newer version arrives |
|---|---|---|
| tarball (attached to the `plugin-v0.2.0` release) | `dsh plugin --profile web add <tgz or URL>` | install the newer tarball |
| pinned git commit | `dsh plugin --profile web add "git+https://github.com/roysion/dsh-ios.git#<sha>&path:/plugin"` | install the newer commit (or a plugin-market entry pinning it) |
| local checkout | `dsh plugin --profile web add /abs/path/to/dsh-ios/plugin` | `git pull`, restart the profile |
| npm registry (not published yet) | `dsh plugin --profile web add dsh-ios-access@^0.2.0` | Web GUI → Plugins → Versions → **Update**, the only one-click path |

A CLI install into a running profile needs a profile restart afterwards; an
install made from the Web GUI's Plugins page applies immediately. `pnpm` must be
on the host's `PATH`, and `engines.dsh: ^0.3.0-rc.2` is checked before install.
`tools/make-plugin-tgz.py` builds the tarball with nothing but the standard
library (this host has no npm), and `docs/PLUGIN-INSTALL.md` is the long form.

## Phase 9 — Field report 4: the freeze was the transcript rebuild

The third field report's fix (memoised Markdown, throttled tail-follow, pump
yields) did not stop the freeze, so this round went looking for what those fixes
never touched. Two independent read-only audits of the chat path and of the rest
of the app ran over the whole client; the top finding is below.

### The defect

`rebuildItems()` walks **every durable event** in the session, decodes each one,
builds a fresh `ChatItem` (joining content arrays into strings) and assigns the
whole array to the published `items`. It ran on **every streamed chunk**. On a
real conversation (hundreds of events, big tool results) that is Θ(events) of
main-thread work per token, and `items` changing re-evaluates the whole chat
body, so the main thread never got a long enough window to draw or to route a
touch: "after sending a message the screen is frozen, taps do nothing", and it
gets worse the longer the session.

| Fix | Where |
|---|---|
| a chunk now updates **only** the trailing draft row in place (`updateLiveDraft()`); the published `streamingText`/`streamingReasoning` became stored state | `Core/Projection.swift` |
| a full rebuild is left to durable events, snapshots, stream start/end, approvals and errors — and to the rare case where streamed tool calls add a row | same |

### Streams that died and never came back

Found while tracing the same path; each one produces a screen that simply stops
updating, with no error:

| Defect | Fix |
|---|---|
| `session/follow` returned for good on `.closed` — which is what every host disconnect throws at every sink — and also on any non-retryable failure | `.closed` is treated as a plain disconnect (the outer loop waits for the next generation); other failures retry with backoff instead of ending the loop; only `needsPairing` gives up |
| the `$events` pump never cleared `eventTask` when its `for await` ended, and `EventBus.finish()` is permanent — so after `disconnect()` the model was deaf forever (no `.ready`, therefore no new follow generation) | the pump clears its task when the loop ends, and `EventsStream.open()` replaces a finished bus with a fresh one |
| `performConnect` cancelled the reconnect supervisor *before* the attempt and did not restart it on failure | the supervisor is restarted in the failure path, so one failed manual connect no longer leaves the app at "主机离线" until the screen is reopened |

### Everything else this round

| Area | Defect | Fix |
|---|---|---|
| attachments | `Data(contentsOf:)` **and** `base64EncodedString()` ran on the main actor inside `send` — a photo can be ~27 MB of base64, a multi-second freeze exactly when the user taps send | the read and the encode happen in `Task.detached` |
| attachments | every file ever sent stayed in `tmp/` forever (iOS never reclaims app temp) | `AttachmentStaging` deletes the staged copy on removal and after a send, and sweeps leftovers at launch |
| send | `guard !isSending else { return }` made a send that lost the race look like success, so the composer was cleared for a prompt that was never sent | it throws `send/busy` instead |
| transcript | a long conversation opened at the top: `.onAppear`'s scroll runs before the `LazyVStack` lays anything out, and on a **re-entry** the model is cached so nothing asked to scroll at all | the first layout pass whose content is taller than the viewport pins to the tail, deferred out of the layout pass |
| diagnostics | the log was in-memory only, and the failures worth diagnosing end in a force-quit | the log is appended to `Application Support/DshIOS/diagnostics.log` (256 KB, rotated) and replayed at launch |
| diagnostics | nothing recorded the chat path, and a frozen screen cannot export anything | `load`, `connect`, `follow open/snapshot/error`, `send start/ok/failed`, `snapshot`, `stream start` are recorded; a **main-thread watchdog** appends `main thread unresponsive since …` and `recovered after Ns` from a background queue |
| updates | two overlapping `check()` calls (launch + foreground + settings) could let the slower response overwrite the newer phase | `.checking` short-circuits |
| updates | the share sheet could hand out a file iOS had already purged from Caches | existence check with an explanation and a re-offer |
| settings | 显示思考过程: on by default, off hides the reasoning disclosure everywhere | new toggle in 通知与外观 |
| store | an unreadable host list decoded to `[]` and was then persisted over the real one | the raw blob is left untouched and the failure is recorded |
| store | `revoke` left `activeHost` pointing at the now-unpaired host | repaired like `remove` |
| UI | `DshBadge(filled:)` was white on `systemOrange` (~2:1) | dark text on the same fill (~8:1) |
| UI | attachment remove/add controls were 28 pt and 36 pt | 44 pt |
| UI | the diagnostics report was rebuilt (four regex passes over 400 lines) several times per Settings body | memoised on the inputs that change it |

Local verification: `swiftc -parse` over all sources, the off-device Core
type-check, and the four suites that can run on Linux (`Transcript` 6,
`EventsStream` 5, `MuxFrame` 6, `Envelope` 11 — all pass).

Still open from the two audits, deliberately, with the reason:

- **Keychain reads on the render path.** `HostStore.status(for:)` loads the
  credential from the Keychain, and the host list calls it twice per row per
  render while a chat streams. It wants an in-memory credential cache; it is a
  jank source, not a freeze, and it touches the auth path, so it gets its own
  round.
- **`chatModels` is never evicted** (one model, with its whole log, per session
  opened) and **`MuxSocket.sendChain` is not reset on reconnect**.
- **The update checksum gate is skipped when no digest was published** — the
  banner only warns when *both* sources are missing. The `.ready` state should
  carry a `verified` flag.
- Four settings RPCs share one `do/catch`; one missing endpoint empties the whole
  model section. Swipe actions can overflow a narrow row. Id-less questions from
  the Host share one selection state.

## Phase 10 — Field report 5: collapsed tool calls, a still composer, a real settings screen

| Report | Cause | Fix |
|---|---|---|
| "bash 执行过程需要收缩，点击才展开" | the tool card was already collapsed, but its header printed the whole command line as a one-line preview, so a bash call still took a full row of screen before the user asked for anything | the preview moved behind the tap: a collapsed row is now tool name + status + chevron, and the command, arguments and output all appear when expanded |
| "点输入框会滚动历史，有时候变成空白" | `.onChange(of: composerFocused)` forced a scroll to the tail while the keyboard was animating in; the `LazyVStack` had not re-realised its rows at that point, so the transcript could come back blank | the focus handler is gone — the composer moves with the keyboard on its own and the scroll position stays where the user left it |
| "左上角放设置按钮，旁边放版本号，点版本号检测升级" | there was no app-wide settings screen; appearance and the reasoning toggle lived inside a *host-scoped* screen, and the version was only visible there | a top-left gear opens the new `GeneralSettingsView` (appearance, 显示思考过程, update, diagnostics, about); the version label next to it **is** the update button and answers in words — 已是最新版本 / 发现新版本 x.y.z / 失败原因 |

Two performance defects from the Phase 9 audit are fixed in the same round:

| Defect | Fix |
|---|---|
| `HostStore.status(for:)` reads the credential from the Keychain — synchronous IPC — and the host list calls it twice per row per render, i.e. during every streamed chunk | credentials are cached per origin in memory and the cache is invalidated on pair / revoke / remove |
| every conversation ever opened kept its whole transcript alive for the life of the process | `chatModels` keeps a working set of 6 (recency-ordered), so a long-lived app no longer grows without bound; a screen that needs an evicted model asks for it again |

Plugin side: `plugin/docs/DETAIL.md` now documents that DSH has no bundle
auto-update and what "new version" means for each install form (registry, pinned
commit, `link:` checkout, tarball), which is the question the bundle's own detail
page should answer.

Still open from the Phase 9 audits (unchanged this round, all recorded above):
the update checksum gate is skipped when no digest is published (`.ready` should
carry a `verified` flag); four settings RPCs share one `do/catch`; swipe actions
can overflow a narrow row; a Host question without an `id` shares one selection
state; long host names and session titles still truncate at accessibility text
sizes.

## Phase 11 — Field report 6: one row per run of tool calls

| Report | What was actually wrong | Fix |
|---|---|---|
| "bash 阶段的多条缩成一条，不是只收缩 bash 内容" | Phase 10 collapsed each call, but a turn that runs twelve bash commands still produced twelve cards — one step of work spread over a dozen rows | consecutive `.tool` items are folded into **one** `ChatToolGroupRow`: a single line saying "12 个工具调用 · bash ×10 · read ×2 · 完成"; tapping it opens every call, each with its command and output (a single call still renders as an ordinary row) |
| "全量查修 bug，优化使用体验" | the remaining items from the Phase 9/10 audits | below |

| Area | Defect | Fix |
|---|---|---|
| update | a `SHA256SUMS` that exists but does not name this asset (or a digest GitHub cannot parse) looked exactly like a verified download, so the ready card offered an unverified file to a signing tool | `UpdateChecker.Verification` records what was actually compared; the ready card warns whenever nothing was |
| settings | four RPCs shared one `do/catch`, so one endpoint a Host does not expose emptied the whole model section and reported the entire screen as broken | each call fails on its own and the failure names that surface |
| session list | four swipe actions × 84 pt overflow a 320 pt row, putting 删除 partially outside the clip | 72 pt each (4 × 72 = 288) |
| questions | two id-less questions shared one selection state in the card, and the answer could not be routed back | an id-less question gets a stable synthetic `q<index>` |
| Dynamic Type | host names truncated to a few glyphs while the origin was truncated in the middle, so two hosts on one LAN looked identical | two lines for the name, three for a session title |

## Phase 12 — Field report 7: the freeze after send, and the four faults behind it

| Report | What was actually wrong | Fix |
|---|---|---|
| 「手机端会话里点发送后界面冻结：光标还在闪，点任何按钮、任何地方都没反应」 | the live draft was a row **inside `items`**, and every streamed chunk republished `items` *and* `streamingText`. `ChatView.body` reads `items`, so one chunk re-evaluated the whole screen: the transcript grouping pass over every event, a `LazyVStack` diff of every realised row, the Markdown memo (keyed on a growing prefix, so always a miss → a full re-parse), the 10 Hz text pacer and a `scrollTo` every 80 ms. The main actor's queue grew faster than it drained, so tap events were never delivered — while Core Animation kept running, which is exactly the reported "the caret still blinks, nothing responds" | ``StreamingDraftStore``: the live attempt left `items` entirely. A chunk publishes only to that store, and the one row that renders it (`ChatLiveDraftRow`) is its only observer. `isStreaming` is now set through a change-guarded setter — `@Published` fires on *every* assignment, so `isStreaming = true` on the chunk path was itself a whole-screen invalidation. Tail-following became a 5 Hz tick instead of a per-chunk scroll |
| "sometimes it never comes back" | the reconnect supervisor was **edge-triggered**: it parked on a continuation and `handleLoss` resumed whoever was parked. A loss that arrived while `reconnectUntilReady()` was already running resumed nobody, so the supervisor parked for good with a dead socket: `session/follow` never reopened and the transcript stopped updating | a level-triggered `pendingLosses` counter: a loss is *kept* until the supervisor consumes it, so no wake-up can be lost |
| "reconnects in a loop, and the messages stay missing" | `MuxSocket.sendChain` was process-wide. `Task.value` cannot be cancelled and `URLSessionWebSocketTask.send` on a dead socket does not fail fast, so after a reconnect the new socket's `open` frame queued behind a send that would never return — `$events` never became ready, the 15 s ready deadline fired, and every generation died the same way | the write chain is per socket: a chain belonging to a socket that is gone is dropped, not awaited |
| "one bad frame kills the connection" | `protocolFailure` tore the whole socket down on any frame this build did not recognise (a proxy's plain-text notice, a frame kind added by a newer Host) | unknown frames are logged and dropped; only a genuine transport failure starts a reconnect |

The rest of the sweep, from the same two audits:

| Area | Defect | Fix |
|---|---|---|
| transcript memory | an evicted chat model kept its `session/follow` loop and its `$events` subscription alive for the life of the process, so every conversation ever visited kept re-applying frames on the main actor | `HostChatModel.shutdown()` cancels both tasks and clears the draft store; the LRU eviction and `dropChatModels` call it |
| `$events` bursts | a reconnect replays a buffered burst; consuming it without a suspension point starved the main actor | `$events` and `workspace/follow` `await Task.yield()` every 16 items, and the chat model resubscribes instead of going permanently deaf when a bus finishes |
| workspace decode | two `ISO8601DateFormatter`s were built per workspace per baseline frame | two cached parsers (main-actor only, which is where every projection decode runs) |
| huge payloads | `MonoBlock` and `CodeBlockView` laid out the whole string with `fixedSize(horizontal: true)`, so a multi-MB `tool/result` or code block stalled layout for seconds | a 20 000-character render budget plus a 内容过长 note; the copy button still carries the full text |
| download | `URLSessionDownloadDelegate` published progress per network chunk, repainting the update screen hundreds of times a second | coalesced to 10 Hz, with the 100 % sample always landing |
| diagnostics | two producers (`DiagnosticsLog`'s queue and the stall watchdog's) appended to one `FileHandle` — lines could interleave or vanish, i.e. exactly the records that matter after a freeze; the shared `ISO8601DateFormatter` is not thread-safe; the export cache key was `entries.count`, which stops changing once the ring is full, so the report could stay stale forever; startup read the whole 256 KB; the category was parsed from the *last* `]`, cutting a message that contains brackets | one serial queue owns the file, lock-protected timestamp accessors, a monotonic `sequence` in the cache key, a 64 KB tail read, and the first `"] "` closes the category |
| watchdog | a backgrounded app looked like a multi-hour freeze, so the first tick after returning wrote a phantom stall that buried the real one | `MainThreadWatchdog.reset()` on `scenePhase == .active` |
| host list | the update-check `.alert` was attached inside a `ToolbarItem`, where it silently fails to present; `isCheckingUpdates` could be stranded true; each row resolved `status(for:)` twice per frame | the alert moved to the body top level, `defer` for the flag, one status lookup per row |
| pairing | if `store.pair` never returned, `isPairing` stayed true — the spinner ran forever and `interactiveDismissDisabled` trapped the sheet, which reads as "nothing responds" | a 60 s watchdog via `.task(id: isPairing)` that clears the flag and says so |
| settings | `isLoading` and `isChecking` were cleared only on the success path; 已复制 never reset; an empty session/host name was silently ignored | `defer` for both flags, a 1.6 s reset, and a visible 不能为空 message |

Verification: the Linux type-check harness compiles `Core/` plus the update and
diagnostics code, and all **76 tests pass, 0 failures** after these changes —
`TranscriptTests` now asserts the new contract (a streamed draft leaves `items`
empty and lives in `stream`, and the durable message clears it). Every touched
SwiftUI file was also parse-checked with `swiftc -parse`, and every design token
and Core member those files reference was resolved by a script against the
declarations. The real compile of the app target (`ios-tests.yml`) then went
green — **run `51374170634`: `Executed 76 tests, with 0 failures`, `** TEST
SUCCEEDED **`** — which is the gate that had never run for this phase.

The gate was blocked for ~9 hours by GitHub, not by this code: 18 runs between
13:36 and 21:39 UTC ended in `startup_failure` with no jobs and no logs, i.e.
the "job was not acquired by Runner of type hosted" condition recorded in Phase
4. Two unrelated account problems had to be cleared first — a profile with no
verified email (which made the Git data API refuse every blob upload) and an
exhausted Actions quota. `push_api.py` gained a contents-API fallback for the
first, and `tools/push_api.py` now names the committer explicitly.

Deliberately still open:

- `UpdateCoordinator` still forwards `UpdateChecker.objectWillChange`; because
  `UpdatePhase.downloading` carries the progress value, the update card still
  re-renders per sample. Throttling the *source* (10 Hz) is what makes that
  harmless; coalescing it further needs a phase snapshot and is its own round.
- The diagnostics export renders the in-memory ring only. The on-disk tail is
  replayed *at launch*, not merged at export time, so a session that stays open
  for days exports a shorter window than the file holds.
- The update checksum gate is still skipped when no digest was published, four
  settings RPCs still share one `do/catch`, and swipe actions can still overflow
  a narrow row (all recorded in Phase 9/10).

## Phase 13 — Field report 8: pairing on Windows, renew timeouts, DSH parity, typing

| Report | What was actually wrong | Fix |
|---|---|---|
| 「Windows 一直显示须配对」 (issue #1) | `writeFileAtomic` fsynced the *directory* after the rename, and Windows answers `EPERM` for that. The pairing route therefore returned 500 INTERNAL **after** the device record had been written: the phone never got a token and every retry left another dead record behind | the directory fsync is best effort (a durability nuance, not a reason to fail the write), `rename` retries the transient `EPERM/EBUSY/EACCES` a scanner causes, `create()` rolls the file back when persisting fails, and `instanceId` normalizes the path so a Windows spelling change is not「主机身份已变化」 |
| 「首页经常提示 操作失败 /ios/auth/renew: time out」 | renewal had a 30 s timeout, no retry and no cooldown, and it gates the first request after a cold start **and** every reconnect step (0.5/1/2/4/8/10 s) — so a sleeping host produced a timeout per tap. Worse, any 401 was read as "the user must pair again" (`UNAUTHENTICATED` was in `needsPairing`), and a refused WebSocket upgrade (401/403) did the same **without** trying to renew, so one lost race after a plugin restart pinned the host to 配对 | a 401 is now `auth/session-expired` and retryable; only `/ios/auth/renew` upgrades a 401 to a pairing error, using the plugin's new `DEVICE_UNKNOWN` / `DEVICE_REVOKED` / `DEVICE_EXPIRED`; the upgrade refusal stays retryable (the supervisor reconnects and renews); renew has an 8 s timeout, one transient retry, a 2 s cooldown between failed attempts, and every error code gained a Chinese headline instead of「操作失败」 |
| 「后台结束再打开经常提示需配对」 | a Keychain read that failed (device still locked right after launch) was cached as "this host has no credential" for the rest of the process, and `HostSession` kept the `nil` it was created with | a failed read is no longer cached as a miss, and the session re-reads the credential on every connect (`credentialProvider`) instead of demanding a re-pair |
| 「同一阶段的 bash 要全部收缩成一条」 | DSH's agent loop runs **one model step per tool batch**, so a step's `assistant/message` lands between two `bash` calls. The phone appended a row for every such message — even when it had nothing to show — which broke the run of consecutive tool rows, so each call stayed its own row | the transcript is now a projection of what DSH shows: only append-surface events become rows, an assistant message with no visible block is dropped, a retried attempt replaces its `${turn}:${step}` row, and a run of tool calls is keyed by turn. Three bash calls in one turn now render as one row |
| 「dsh 上没显示的条目手机上也会显示」 | the phone rendered every event it received: injected context (`user/message` with `source.kind != user` — skill bodies, AGENTS.md, file-change notices, retry triggers), compaction checkpoints, replacement-surface rewrites, empty assistant bubbles, and a notice row for `blocked` and for a plain user stop | all of those are gone; `turn/end` now matches DSH (`error`, `interrupted`, `max-tokens` and a sign-out aborted turn keep a row; `completed`/`blocked`/`forked`/user-stop do not) |
| 「输入框打字就卡死，发信息就卡死」 | the draft text, the focus and the send state lived in `ChatView`, so **every keystroke re-evaluated the whole screen**: the transcript fold over every item plus a `LazyVStack` diff over every realised row. The fold itself was a computed property, so it ran per body pass even when nothing in the transcript had changed | the composer is its own view owning the draft, focus, send state and watchdog; the fold is computed once per `items` rebuild (`ChatRow`) and published; a streamed tool call leaves the draft as soon as its durable row lands, and a replayed stream chunk can no longer revive a committed reply |

Verification: **83 Swift tests, 0 failures** on the Linux harness (7 new: one row
per turn's tool run, adjacent steps folding, turns not folding together, the
committed call leaving the draft, DSH's hidden entries, DSH's turn notices, a
retried attempt replacing its row) and **107 plugin tests, 0 failures**. The macOS
gate (`ios-tests.yml`, run `51499002570`) compiled the whole app target and passed
on commit `05dcab40`, and `Plugin CI` (`51499002561`) passed on the same commit.

Deliberately still open after this round:

- DSH also folds a turn's tool run behind a one-line header that counts what ran
  ("3 个命令 · 运行命令"); the phone's collapsed row says the same thing, but the
  single-call case is still a plain row rather than a one-line fold header.
- The transcript is a flat list: DSH's "process area" also hides *reasoning* inside
  the fold. Reasoning stays on the assistant rows here (collapsed behind a
  disclosure), because that is what users asked for in Phase 8.
- `UpdateCoordinator`'s per-sample re-render and the in-memory-only diagnostics
  export from Phase 12 are still open.

### Phase 13 — sweep, second pass

The full Core audit produced 13 findings with evidence; four are fixed here:

| Defect | Fix |
|---|---|
| `session/follow` pages its opening snapshot (50 messages) and reports `hasMore`, and the phone ignored **both** — a conversation longer than 50 messages looked like it simply started there, and `session/page` had no caller at all | the model records `hasMore`, `loadOlderMessages()` pages backwards through `session/page`, older events merge by `seq` (idempotent against a resync), and the transcript shows a 「载入更早的消息」 row |
| `EventsStream.open()` created its pump outside the lock, so a pull-to-refresh landing while a reconnect was establishing could overwrite the newer pump with an older, never-cancelled one: old-generation `emit`/`waterfall` reached the new bus (duplicate approvals, duplicate emits) | the pump is bound to the generation that opened it, a superseded pump is cancelled instead of stored, and items from a superseded generation are dropped |
| `uploadFile` recorded capability under the HTTP path (`/api/session/uploadFileBinary`) while `isAvailable(.uploadFileBinary)` read the RPC name, so a Host without the raw-byte route answered one 404 **per upload** | both sides use the capability name, and the probe honours it |
| every response body was copied into a `String` although only error paths read it | the preview is capped at 64 KB, and only built for the failure path |

### Phase 13 — sweep, third pass

Five more findings are fixed:

| Defect | Fix |
|---|---|
| `rebuildItems()` rebuilt the whole transcript for **every** durable event, and `log` kept every event the Host sent — including `step/start`, `step/end`, `todo/*` and `assistant/attempt`, none of which can become a row | only the five types that produce a row are stored, and only those trigger a rebuild; a test (`storedEventCount`) pins it. A burst of step/todo events no longer costs a transcript rebuild each |
| `SessionRegistry.issue` appended a session on every renew and evicted the **oldest session in the table**, which could belong to another device: a phone renewing after every reconnect could push a tablet out, and the tablet then renewed in a loop of its own | one live session per device (`endDevice` before `issue`), so the table follows the device count and eviction only matters past `maxSessions` devices |
| `/ios/auth/renew` and `/ios/auth/probe` were the only unauthenticated endpoints without a limiter | a separate bounded `authLimiter` (120 per window per source) meters them and is swept with the others |
| boot called `network.begin(requestedProfiles)` *before* binding and never reported the outcome, so a LAN address that failed to bind stayed "selected" and the pairing QR named an address nothing was listening on | the boot path re-begins with the profiles that actually bound |
| an upgrade refusal answered a bare `403` with no body, and a failing `ensureCookie()` escaped into a socket destroy | the refusal names `UPGRADE_NOT_ALLOWED`, and a failed cookie answers `503 UPSTREAM_UNAVAILABLE` instead of resetting the connection |

Still open (2), with the reason each needs a decision rather than a patch:

- **A bare 404 is still read as "this Host lacks the endpoint".** A reverse proxy
  with the wrong path therefore disables a feature quietly instead of failing
  loudly. Telling the two apart needs a signal the response does not carry, and
  `EnvelopeTests` pins the current reading.
- **`maxResponseBytes` is checked after `URLSession.data(for:)` buffered the body.**
  iOS 16 has no chunked response reader (`URLSession.bytes` yields one byte at a
  time), so cancelling mid-body would cost far more than the guard saves; as it
  stands the guard bounds what is parsed.

## Phase 14 — Field report 9: one turn on screen, and a keyboard that would not leave

### Why the phone showed nothing but bash

`session/follow` pages its opening snapshot by **messages**, not by events:
`DEFAULT_MAX_MESSAGES = 50`, counting only `user/message` and `assistant/message`
that are append-surface (`packages/api/session-controller/src/history.ts:26-27`,
`132-167`). The agent loop settles one `assistant/message` per model step, so a
single tool-heavy turn is about fifty messages on its own. Replaying the reported
session here (`session-53d4c7e6…`, 8615 events at the time) through the same
paging produced a window of 50 messages with **zero** human prompts and **zero**
assistant messages carrying text: every row of it was a tool call or a
`"\n\n"`-only step. The transcript on the phone could only ever be bash.

DSH's own web client does not live with that: it opens with
`{maxMessages: 500, turnWindow: {minMessages: 50, minTurns: 2}}`
(`client/sessions/session.ts:55`) so the page cut lands on a turn boundary and the
newest prompt is always inside it. The client now sends exactly that on
`session/follow` and on `session/page`.

The second half was the fold. A settled step whose text is `"\n\n"` counts as
visible to DSH (its `blockIsVisible` lets reasoning count), but DSH draws it inside
the turn's process run. Here it became a row of its own: an invisible bubble *and*
a break in the run of tool calls, which is why one turn showed as a stack of
one-call folds. `ChatRow.process` now folds a turn's tool calls together with those
reasoning-only steps, and the group's expanded body shows each step's reasoning.

### The keyboard

SwiftUI has no "tap outside to end editing", and the composer owned its
`@FocusState`, so a tap on the transcript left first responder where it was. The
transcript now carries a simultaneous `TapGesture` that clears the composer's
focus; it is attached to the rows and not to the `ScrollView`, because the question
card's answer field scrolls inside the same view and a global resign would have
taken the keyboard away from the field the tap had just entered. Resigning the
responder as well is what reaches that card's field.

### Defects found by the audit that came with it

| Defect | Fix |
|---|---|
| the reconnect snapshot's `assistantStream.activeAttempt.stream` is a **compact** stream (`{type:"chunk"}`, `text-chunks`, `reasoning-chunks`, `tool-call-chunks` with `texts`/`args` arrays); the draft only understood plain deltas, so every record was dropped and a reply under way vanished until it committed | `expandedChunks(_:)` mirrors the Host's `expandAssistantStream` |
| one socket loss arrives twice (the mux fails its sinks, then reports), and only `session-expired` was deduplicated: a transport loss bumped `pendingLosses` twice and the supervisor ran a **second** full reconnect, resyncing every stream | `handleLoss` counts one loss per generation |
| no keepalive anywhere: a half-open socket (Wi-Fi change, NAT timeout, Host gone without a close frame) left the app "connected" with a transcript that could never update again | a 15 s idle ping with a 10 s pong deadline in `MuxSocket`, failing the socket when the peer stops answering |
| paging used `log.keys.min()` as its cursor, so a window with no renderable row hid 「载入更早的消息」 along with the history it fetched; `mergeHistory` also refilled `log` with every non-renderable event | a `historyFloor` of seen seqs, and `mergeHistory` keeps the same five types as `applyDurable` |
| an assistant row was keyed by its event seq, and a retry replaces the row of its step with a different seq — so the row (and the process group it led) changed identity, dropping state and jumping the scroll | keyed by `${turn}:${step}` when the Host sends them |
| a lone tool call rendered as `.item` and became `.process` when the next call arrived: delete + insert, losing the group's expanded state | both shapes share the `process:` id |
| loading older pages pushed the text being read down by the height of everything that loaded, and required a tap DSH does not require | the reader's top row is re-anchored after a page, and reaching the top loads it |
| `api-session/activity` set `running = true`, though the Host sends it for list ordering (a queued prompt counts) | only `updatedAt` is updated; `api-session/status` owns the running bit |
| 取消 during the checksum pass did nothing: `cancelAfterDownload` was only checked after the transfer, and the card turned "ready" anyway | the flag is checked again after the verify |
| a `tool/result` rewrites a row in place, so `items.count` never changed and the tail did not follow | `transcriptRevision` bumps on every rebuild and drives the tail |

Still open (kept on purpose, with the reason):

- `rebuildItems()` is still O(transcript) per durable event (plus one
  `log.keys.sorted()`). The window is bounded now (500 messages ≈ 750 renderable
  events), a rebuild measures well under a millisecond, and making it incremental
  is the kind of change that breaks the resync path — not worth it until a real
  device shows the cost.
- `startFollow` polls `session.state` every 200 ms while disconnected. At most six
  cached chats do it, so it is a few wakeups a second during an outage; making it
  event-driven needs an awaitable on `HostSession`.
- `session/list` decodes each row through `JSONValue` → `Data` → `JSONDecoder`.
  Noticeable only with thousands of sessions on the Host.
- `refresh()` assigns the whole `sessions` array, so an increment that lands during
  the `await` is overwritten by the older list.

### Verification for Phase 14

- **90 simulator tests, 0 failures** on `6737da03` (run `51543389763`, `** TEST SUCCEEDED **`); the suite grew from
  87 to 90 with a tool-heavy-turn fold test, a follow-window request test, and a compact-stream expansion test.
- The Linux harness (which compiles the Core layer and runs the pure suites) reports `90 passed, 0 failed`.
- The window change was proven against the real session, not a fixture: paging `session-53d4c7e6…` (8615 events) the
  way the Host does produced `cut=8791, 2733 records, 261 messages` with the turn window versus `50 messages, 0 human
  prompts, 0 assistant messages with text` without it. Replaying that snapshot through the client's own pipeline
  gave, before the fold change, 93 rows of which every one was a tool row (and the one user row was an injected
  `time-context` step, correctly hidden); after it, `rows = [turn 8's final answer, the human prompt, one process
  group of turn 9 (102 tool calls + 97 reasoning-only steps)]` — what DSH's own desktop shows.
- The first CI run on `f902cc96` failed to build (`only one result builder attribute can be attached to a
  declaration`, a duplicated `@ViewBuilder`), which the Linux harness cannot see because it only parse-checks the
  SwiftUI files; `6737da03` fixed it and is the commit the tag points at.

### The access layer's own audit

Six defects, each reproduced against a fake upstream before it was fixed:

| Defect | Fix |
|---|---|
| `/api/ios-access/*` was proxied like any other path, carrying the plugin's owner Cookie on the way out — so the Host's "loopback peer + owner principal" gate accepted a **paired phone**: it could open a pairing token, list or revoke every device, or rebind the listener to an origin it controls | the listener answers `404 NOT_FOUND` for the management prefix and logs the attempt |
| an upgrade socket carried no `'error'` listener until the upstream's 101, one `await` later: a client that reset the connection became an uncaught exception, and the Host's boot layer exits on those — a phone losing Wi-Fi killed DSH | the handler goes on first, before any await; `bind()` also re-arms a permanent listener error handler instead of removing it (an accept `EMFILE` was the same crash) |
| `closeListener` could not reach connections that never finished a TLS handshake, so a rebind (`network/select`) never returned | a listener tracks the raw sockets it accepted and the close destroys them, with a 5 s deadline |
| a `touch` whose atomic rename landed after `revoke`'s unlink put the device file back: the revoked device was usable again after a restart | after the write, a record that is no longer in the store takes its file with it |
| the deadline destroyed the request *before* writing the answer, so the app saw a reset instead of `UPSTREAM_TIMEOUT` | answer first, then cancel the in-flight upstream request and the request |
| a socket closed during `ensureCookie()` missed its own `close` event and stayed in `app.connections`; a couple of those made every later upgrade answer 503 | the socket joins the set before the first await, with a `destroyed` guard |

`plugin-v0.2.3` ships it: **111 plugin tests** (109 → 111 — the management prefix
must 404 for a paired device, and a revoked device must stay revoked across a
restart).

### Two release lines share one `latest`

This repository publishes two things: the app (`v0.1.12`) and the access plugin
(`plugin-v0.2.3`). GitHub's `GET /releases/latest` answers with the newest release
of the *repository*, so publishing `plugin-v0.2.3` an hour after `v0.1.12` made the
phone's update card say 「该版本没有附带可安装的 ipa 文件」 — it was reading a
tarball release. Both ends are fixed:

- plugin releases are now published as **pre-releases**, so `latest` stays the app;
- `UpdateChecker` stopped trusting `latest`: when the answer is not a non-draft
  `v*` release carrying an `.ipa` asset, it reads `/releases?per_page=20` and takes
  the newest release that is (`UpdateFeed.isAppTag` keeps the two tag families
  apart). `UpdateCheckerTests` covers the fallback, the no-second-request path, and
  the tag split.

The plugin's own update channel is a separate matter, and it is a DSH rule rather
than a bug: the plugin manager only lists versions for a bundle installed from a
registry (`update: 'registry'`) or from a pinned git commit (`update: 'git'`) —
this profile installs it from a `link:`, so there is nothing to compare a version
against and the GUI shows no Update. `docs/PLUGIN-INSTALL.md` §D records the two
steps that change that (publish `dsh-ios-access` to npm, then install it by name).

## Phase 15 — Field report 10: a Windows Host that never stops reconnecting

### What the exported log actually said

The report is one host (`surfacebook`, `10.126.126.8:3445`, plugin 0.2.3) and the
`chat` lines repeat a two-line pattern every second and a half for twenty minutes:

```
10:14:52.372 [chat] follow open
10:14:52.563 [chat] follow error transport/failed
```

with `load connect=connected gen=15` in between. Three conclusions:

1. **The socket generation is fine; one session stream is not.** `follow open`
   happens only once `$events` is ready (`session.state == .connected`), so pairing,
   HTTP and the mux upgrade all worked. What fails is `session/follow` *on* that mux,
   which is why the mux itself keeps counting generations.
2. **`transport/failed` is a non-URLSession error** (`DshError.transport` maps only
   `NSURLErrorDomain` codes; a POSIX reset falls through). So the mux socket is torn
   down underneath the app rather than answering an error frame — the app cannot see
   *why*, and retried blind.
3. **Three chats loop at once** (`seq=3495`, `seq=615`, `seq=12365` — the cache holds
   six), which tripled the lines and made one failure look like three.

Two `[stall] main thread unresponsive` entries (10.9 s each) sit right after a failing
`load` (`sessions=99` / `sessions=103` at the second one). Those are the app's own
main-thread cost, not the loop.

### What is fixed on both sides

| Side | Change |
|---|---|
| app | the follow loop backs off 0.5 → 1 → 2 → 4 → 8 → 15 s instead of retrying every half second for ever |
| app | an opening that dies before its snapshot halves the page (500 → 250 → 125 → 62 → 50) and retries, so a Host that cannot deliver a multi-megabyte opening still gets a usable session |
| app | diagnostics lines carry the session (`follow open #c7e6a1 window=500`), so an export attributes each line to a conversation |
| app | the snapshot line now carries `apply=<ms>`, the one measurement that turns a reported freeze into a number |
| app | a mux answer of `502`/`503` is named `UPSTREAM_UNAVAILABLE` instead of a generic transport failure |
| plugin 0.2.4 | an upstream upgrade failure answers `502 UPSTREAM_UNAVAILABLE` *before* the 101 instead of destroying the socket silently, and a relay that closes after the 101 logs `upstream mux closed` on the Host |

What is still unknown is the *Host-side* reason on Windows: the plugin now prints it
(`ios-access: upstream mux closed`) in whatever log window DSH itself logs to, which
is the next thing to read if the loop survives 0.2.4.

### The diagnostics export is a file now

`ShareLink(item: String)` handed the sheet a bare string: Files saved it without an
extension and AirDrop peers saw a generic text item. Both settings screens now write
`dsh-ios-diagnostics-<yyyyMMdd-HHmmss>.txt` to the temporary directory and share that
URL, so the report arrives as a named `.txt` document.

Verification: `93` Swift checks and `111` plugin tests pass; `node --check` clean; the
NAS profile reloaded the bundle in place to `0.2.4` (`/ios/health` answers `"0.2.4"`,
the management prefix still answers `404`).

The plugin line has its own ledger: `plugin-v0.2.1` (auth renew/pairing), `plugin-v0.2.2` (one session per
device, auth limiter, boot bind), `plugin-v0.2.3` (management API off the device listener, upgrade-socket crash,
TLS rebind hang, revoke resurrection, 504 delivery, connection leak) and `plugin-v0.2.4` (502 before the 101,
`upstream mux closed` logging). Every plugin release is published as a **pre-release** so `releases/latest` keeps
answering with the app — see Phase 14's addendum.

## Phase 16 — Field report 11: the file picker that picked nothing

The "+" menu offered 「从文件选择」, the system picker opened, the reader selected a
document and tapped 打开 — and the composer stayed empty. No chip, no error, nothing
to report.

The picker was `.fileImporter(isPresented:)` driven by a **`Menu` action**. SwiftUI
tears a menu's view hierarchy down the instant its action runs, and the modifier
that owns the completion closure goes with it. UIKit had already presented the
document picker, so it still appeared and still returned a URL — to a closure that
no longer existed. (The photo path was unaffected because `PhotosPicker` is itself
a view inside the menu, not a presentation requested from its action.)

`AttachmentPicker` now uses a `confirmationDialog` for the two choices and presents
a `UIDocumentPickerViewController` through a small representable
(`Features/Chat/DocumentPicker.swift`) whose coordinator owns the delegate, so the
callback lives exactly as long as the sheet. Both presentations are requested one
runloop turn after the dialog action, because iOS 16 drops a sheet asked for while
a dialog is still dismissing.

Two things came with it:

- staging — copying the picked documents into the app's temp directory under a UUID
  name — moved **off the main actor**. A document picker can hand over hundreds of
  megabytes, and the copy used to block the main thread.
- the picker's cancel callback clears the sheet flag, so backing out no longer
  leaves an empty sheet on screen.

Verification: `swiftc -parse` clean on both files, the 93-check suite still passes,
and the native picker is what the next build's device test exercises.
