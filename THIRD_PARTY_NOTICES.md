# Third-Party Notices

This project depends on, or takes design reference from, the projects below. No
source code from any copyleft project is included in this repository.

## DeepSeek Harness (DSH)

- Role: the host application this plugin and client extend.
- License: see the DSH repository.
- Usage: the plugin bundle (`plugin/`) runs inside DSH and calls DSH's own
  `/api` and `/api/remote.mux` endpoints by reverse proxy. No DSH source is
  copied into this repository.

## dsh-Go

- Role: design reference for the iOS client.
- License: **AGPL-3.0**.
- Usage: **structural reference only.** No dsh-Go source code, files, or
  substantial snippets are copied into `ios/`. The multiplexing stream protocol
  and general client shape were studied to inform the design in
  `docs/CONTRACT.md`, but the Swift implementation here is original. Because
  dsh-Go is AGPL-3.0, keeping it as reference-only (rather than linking or
  copying) is what keeps this project MIT-licensed. See README, "Why not just use
  dsh-Go".

## dsh-mobile

- Role: design reference for the plugin's management-plane approach.
- License: **Apache-2.0**.
- Usage: **structural reference only.** No dsh-mobile source is copied into
  `plugin/`. Its separation of an admin route from a listener, and its per-device
  state layout, informed the plugin design. Because Apache-2.0 is permissive,
  borrowing structure is lower-risk than with AGPL, but no code is in fact copied.

## Apple platforms and SwiftUI

- Role: the target platform for `ios/`.
- Usage: first-party Apple frameworks (SwiftUI, Foundation, URLSession). No
  third-party SPM dependencies are used; the SPM dependency graph is empty by
  design. See `ios/project.yml`.

## npm and Node.js

- Role: toolchain for `plugin/` (pure ESM JavaScript, no runtime dependencies,
  no build step) and for CI.
- Usage: the plugin declares no runtime `dependencies`. Its `devDependencies` and
  the CI toolchain are standard npm ecosystem tooling.

---

Summary of copied code: **none**. This repository contains original code only.
The two copyleft/permissive reference projects above were consulted for design,
not vendored.
