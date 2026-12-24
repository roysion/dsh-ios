# Installing the `ios-access` plugin on another DSH

The plugin lives in [`plugin/`](../plugin) and is packaged as `dsh-ios-access`.
It is a **Host-side bundle**: one package, no build step, no runtime
dependencies, so it installs in seconds on any machine that already runs DSH.

Everything below is for a machine that is **not** this NAS. The NAS itself
installs it in-place with a `link:` dependency, which is why editing
[`plugin/`](../plugin) there takes effect after a profile restart.

## What you need on that machine

- DSH `0.3.0-rc.2` or newer. The manifest declares
  `engines.dsh: ^0.3.0-rc.2`, and the installer checks it **before** installing.
- `pnpm` on `PATH` (the DSH launcher already manages one; a system pnpm works
  too). DSH installs bundles by running pnpm inside the profile directory.
- The profile name you want it in — `web` for the browser UI, `tui` for the
  terminal client. `desktop` is managed by the Electron app and only accepts
  installs from its own Plugins page.

> Every `dsh plugin …` command below is plain pnpm forwarded into the profile:
> `add`, `remove`, `update`, `why` all behave as you would expect. A CLI install
> into a **running** profile needs a restart of that profile before the bundle
> loads; an install made from the Web GUI's Plugins page activates immediately.

## Install

### Option A — the packaged tarball (no npm account, no git)

Download `dsh-ios-access-0.2.3.tgz` from the
[`plugin-v0.2.3` release](https://github.com/roysion/dsh-ios/releases/tag/plugin-v0.2.3)
and install it from the file you saved:

```sh
dsh plugin --profile web add /path/to/dsh-ios-access-0.2.3.tgz
```

Or straight from the release URL, if that machine has network access:

```sh
dsh plugin --profile web add \
  https://github.com/roysion/dsh-ios/releases/download/plugin-v0.2.3/dsh-ios-access-0.2.3.tgz
```

`https://github.com/roysion/dsh-ios/releases/latest/download/dsh-ios-access-0.2.3.tgz`
is not a stable alias, and now resolves to nothing at all: plugin releases are
published as pre-releases (see below), so `latest` is the *app* release. A tarball
install pins exactly what you fetched — use the versioned URL and re-install to
move to a newer one.

Plugin releases are published as **pre-releases** on purpose: this repository also
publishes the app (`v0.1.12`), and GitHub's `releases/latest` — which the app's
update card reads — is the newest release of the *repository*, not of the app line.
Before that convention a `plugin-v0.2.3` published after `v0.1.12` made the phone
report that its update had no installable IPA.

### Option B — a pinned git commit (needs git + network)

```sh
dsh plugin --profile web add \
  "git+https://github.com/roysion/dsh-ios.git#<40-hex-commit-sha>&path:/plugin"
```

`path:/plugin` matters: the package sits in a subdirectory of the repository, and
pnpm needs the subdirectory spelled out. Pin a full 40-character commit — a
branch or tag name installs whatever it points at *right now*, and DSH cannot
show an Update button for it afterwards.

### Option C — a checkout on that machine

```sh
git clone https://github.com/roysion/dsh-ios.git
dsh plugin --profile web add /absolute/path/to/dsh-ios/plugin
```

pnpm records this as `link:…`, so the profile reads the checkout directly and a
`git pull` there is all a "new version" needs — followed by a profile restart.

### Option D — npm (not published yet)

The package is `private: false` and already has the `files`, `exports` and
`dsh.bundle` fields a registry install needs, but no release has been pushed to
npm. Once one is:

```sh
dsh plugin --profile web add dsh-ios-access@^0.2.3
```

That is the only form DSH can update from its own UI (see below), so it is the
form worth publishing for.

Two steps enable it, and only the first needs an npm account:

1. publish once — either from a machine already logged in
   (`cd plugin && npm publish`) or from CI: store an npm automation token as the
   repository secret `NPM_TOKEN`, then run **Publish Plugin to npm**
   (`plugin-publish.yml`, dispatch input `dry_run` first) on the `plugin-v*` tag;
2. re-install the bundle from the registry so the profile holds a registry spec
   instead of the local link:

   ```sh
   dsh plugin --profile web add dsh-ios-access@0.2.3
   ```

The Web GUI then lists this bundle's versions and offers **Update** for each new
`npm publish`. Until both steps are done, the tarball and checkout installs below
stay the only way to get a new version — DSH has no way to compare a `link:` or a
tarball to anything published.

## Updating: DSH has no auto-update

Verified against this DSH version's source: **nothing re-resolves, upgrades, or
re-checks an installed bundle on start, on a DSH upgrade, or in the background.**
There is no `dsh update` for bundles and no `update_bundle` agent action. A
profile holds a pnpm lockfile, so it keeps what it resolved until you act.

How a new version actually arrives:

| Installed as | How to update | Notes |
|---|---|---|
| npm registry spec under its own name | Web GUI → Plugins → the bundle → **Versions → Update**, or `dsh plugin --profile web update dsh-ios-access` | the GUI writes the newest version **exactly** (`0.2.3`, not `^0.2.3`); it is the only form with an Update button |
| git commit (`git+…#sha&path:`) | install the newer commit spec again, or update from a plugin-market entry that pins a newer commit | one click only through the market's Versions view |
| tarball URL or local `.tgz` | `dsh plugin --profile web add <new tarball>` | no update path; this is a deliberate re-install |
| local directory (`link:`) | `git pull` in the checkout, then restart the profile | the profile reads the working tree |

After a **CLI** install or update, restart the profile:

```sh
dsh plugin --profile web add dsh-ios-access-0.2.3.tgz   # or `update dsh-ios-access`
# then restart the `web` profile (or the whole DSH service)
```

Then confirm the bundle is live:

```sh
dsh plugin --profile web why dsh-ios-access
curl -s http://127.0.0.1:3445/ios/health     # {"ok":true,…,"version":"0.2.3"}
```

The settings page is **Settings → iOS access** in the Web GUI; it appears once
the bundle has loaded.

## Coexisting with `dsh-mobile` and `dsh-go-bridge`

No conflict: the three register different row ids, different settings
namespaces and different listeners (this one defaults to `127.0.0.1:3445`).
[`COEXISTENCE.md`](COEXISTENCE.md) has the measured details, including what to do
if two of them are configured for the same port.

## Uninstall

```sh
dsh plugin --profile web remove dsh-ios-access
```

Device tokens, the device ledger and `settings.json` live under
`<dshHome>/ios-access/`; delete that directory to forget every paired device.
