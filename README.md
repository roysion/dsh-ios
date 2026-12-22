# dsh-ios

A native iOS companion for [DeepSeek Harness](https://github.com/deepseek-ai/DSH) (DSH). It lets you run a DSH agent and chat with it from an iPhone, over your LAN, without any cloud hop.

This repository ships two things:

- **`plugin/`** - `dsh-ios-access`, a pure-ESM DSH plugin bundle. It runs the listener your phone connects to (one per selected address: a LAN address in plaintext, a tailnet address, or loopback behind your own HTTPS proxy), does QR-code device pairing, keeps an unlimited device registry, and reverse-proxies the app's requests into DSH's own API with the right owner identity.
- **`ios/`** - DshIOS, a SwiftUI iOS client (iOS 16+, no third-party dependencies). It pairs by scanning a QR code and then streams chat, approvals, and questions over an authenticated WebSocket.

The exact wire protocol is frozen in [`docs/CONTRACT.md`](docs/CONTRACT.md). That file is the single source of truth; if the plugin and the app disagree, the contract is fixed first.

## Why not just use dsh-Go

[**dsh-Go**](https://github.com/) is the existing cross-platform client. It is a Flutter app licensed under AGPL-3.0. Choosing it would mean taking on a Flutter toolchain and a cross-platform UI codebase, and it would make the whole project copyleft. This project takes the opposite trade on purpose: **iOS only**, built natively in SwiftUI, MIT-licensed, with no framework dependency and no runtime packages. The cost is that we maintain a second, smaller client and do not share its code; the benefit is a tightly scoped, permissively licensed app that does exactly one thing well on one platform. dsh-Go remains the better choice if you want Android or desktop from a single codebase.

## Install

### 1. Add the plugin to your DSH host

`dsh-ios-access` is a Host-side bundle: one package, no build step and no runtime
dependencies, so it installs in seconds with the profile's own pnpm — the same
command works on any machine that runs DSH:

```sh
# the packaged tarball attached to the plugin release
dsh plugin --profile web add \
  https://github.com/roysion/dsh-ios/releases/download/plugin-v0.2.0/dsh-ios-access-0.2.0.tgz

# or a checkout that already exists on that machine
dsh plugin --profile web add /absolute/path/to/dsh-ios/plugin
```

Restart the profile if it was already running, then open **Settings → iOS
access**. The package is **not on npm yet** — the
[publish workflow](.github/workflows/plugin-publish.yml) needs an `NPM_TOKEN`
secret — so the registry one-liner `dsh plugin --profile web add dsh-ios-access`
does not work today.

DSH has **no auto-update for bundles**: nothing re-resolves an installed bundle
on start, on a DSH upgrade, or in the background. A new version is an explicit
re-install for a tarball or a checkout, and only a registry install gets the
Plugins page's *Versions → Update*. [`docs/PLUGIN-INSTALL.md`](docs/PLUGIN-INSTALL.md)
lists every mechanism, the exact commands, and what updating each kind requires.

### 2. Install the app on your iPhone

CI builds an **unsigned** IPA and attaches it to each GitHub Release. You sign it
yourself with your own free Apple ID. Three self-signing routes are documented in
[`docs/INSTALL.md`](docs/INSTALL.md): SideStore + LiveContainer (phone-only),
AltStore Classic + AltServer, and an Xcode personal team. The short version: you
re-sign and reinstall about once a week, because free Apple provisioning profiles
expire after 7 days.

## Quick start

1. On the DSH host, enable the `dsh-ios-access` bundle.
2. Open the iOS access settings in the DSH web UI and start pairing. A QR code
   and a `dshios://pair?...` URL appear.
3. On the iPhone, open DshIOS, choose **Pair a host**, and scan the QR code.
4. Pick the host and start chatting. Approvals and agent questions surface in the
   app and can be answered there.

## The no-device-cap promise

The device registry has no fixed ceiling. Each device is one JSON file, the
`maxDevices` setting is explicitly `null`, and there is no boot-time count
validation and no `DEVICE_LIMIT` error anywhere. Pair as many devices as you like;
the only limits are Apple's own free-tier signing limits on your phone. See
[`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## Documentation

- [`docs/CONTRACT.md`](docs/CONTRACT.md) - frozen wire protocol (single source of truth).
- [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) - the three pieces, auth path, coexistence, no-cap design.
- [`docs/INSTALL.md`](docs/INSTALL.md) - self-signing routes and free-Apple-ID limits.
- [`docs/PLUGIN-INSTALL.md`](docs/PLUGIN-INSTALL.md) - installing the plugin on another DSH, and how updating works (there is no auto-update).
- [`docs/ROADMAP.md`](docs/ROADMAP.md) - phased plan.

## License

MIT. See [`LICENSE`](LICENSE). Third-party attributions are in
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md).
