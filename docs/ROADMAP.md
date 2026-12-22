# Roadmap

Phased delivery plan. Each phase has a checkbox list; check items off as they land.
The frozen interface contract in `docs/CONTRACT.md` does not change mid-phase
without an explicit amendment.

## Phase 0 - Foundations (scaffolding, CI, docs)

- [x] Repository layout: `plugin/`, `ios/`, `docs/`, `.github/workflows/`.
- [x] `docs/CONTRACT.md` frozen (provided).
- [x] XcodeGen spec `ios/project.yml` (target `DshIOS`, test target `DshIOSTests`).
- [x] `ios-ipa.yml` workflow: unsigned device build, IPA packaging, SHA256, release on `v*` tag.
- [x] `plugin-ci.yml` workflow: Node 22/24 matrix, `node --test`, syntax/packaging checks.
- [x] `plugin-publish.yml` workflow: manual npm publish with dry-run input.
- [x] `docs/INSTALL.md` (self-signing routes + free Apple ID limits).
- [x] `docs/ARCHITECTURE.md` (three pieces, auth path, coexistence, no-cap design).
- [x] `README.md`, `LICENSE` (MIT), `THIRD_PARTY_NOTICES.md`, `.gitignore`, `.gitattributes`.

## Phase 1 - Plugin access layer (`plugin/`)

- [ ] Listener on `127.0.0.1:3445`, loopback-only by default, LAN mode binds a specific address.
- [ ] Admin route `/api/ios-access`: pairing open, device list, revoke, reset, health.
- [ ] QR pairing with one-time token; sha256-only storage of device and pairing tokens.
- [ ] Per-device JSON files under `<dshHome>/ios-access/devices/`; `maxDevices: null`, no boot-time count check.
- [ ] Authenticated reverse proxy to DSH `/api` and `/api/remote.mux`; owner-cookie swap via DSH `/connect`.
- [ ] WebSocket upgrade allowlist: only `/api/remote.mux`.
- [ ] Unit tests under `plugin/test/` (`node --test`).

## Phase 2 - iOS core transport (`ios/DshIOS/Core`)

- [ ] `RpcTransport` implementing single-call RPC and the multiplexed event stream.
- [ ] `JSONValue` custom Codable enum (no `Any`).
- [ ] Pairing store in Keychain (`dev.dshios.host.<origin>`); 401 triggers one silent renew.
- [ ] `DshIOS/Core` free of SwiftUI imports; errors funneled through `DshError`.

## Phase 3 - SwiftUI client (`ios/DshIOS/Features`)

- [ ] Pairing screen (scan QR / open `dshios://pair` URL).
- [ ] Session list and chat view driven only by `ChatModel` / `HostStore`.
- [ ] Approval and agent-question cards with in-place answer and cross-socket cancel.
- [ ] Reconnect with backoff + jitter; `$events` reopened each generation.
- [ ] Unit tests under `ios/DshIOSTests/` for view models and transport decoding.

## Phase 4 - Hardening and release

- [ ] Rate limiting (8 pairing attempts/min/source) verified.
- [ ] Body/timeout/WS-frame limits on the proxy verified.
- [ ] `GET /api/ios-access/devices` returns honest, untruncated counts.
- [ ] Documentation pass: limits, troubleshooting, and the enterprise-cert warning reviewed.
- [ ] First tagged release `v0.1.0` producing a signed-checksum IPA on GitHub Releases.
- [ ] Plugin published to the npm registry; `install_bundle dsh-ios-access` verified end to end.
