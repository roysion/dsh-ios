# Install the iOS client

This guide covers installing the DshIOS iOS app on a real iPhone. The app is
shipped as an **unsigned** IPA from the GitHub Releases page. Because no Apple
signing identity ever touches CI (the build is produced without a certificate),
you sign the IPA yourself, on your own device, with your own free Apple ID.

> **The app is unsigned on purpose.** CI builds it with every signing knob
> disabled and asserts there is no `_CodeSignature` in the product. This keeps
> the signing identity, and your Apple credentials, entirely off the build
> machine and out of the repository. The tradeoff is that you re-sign and
> re-install periodically (see limits below).

## Hard limits of a free Apple ID

These are Apple's Personal Team limits, not project choices. They apply to every
route below:

- **Provisioning profiles expire after 7 days.** The app stops launching until
  you re-sign and reinstall it. Set a weekly reminder.
- **3 device registrations per rolling 7 days.** Each physical device you sign
  with consumes one registration slot. Registrations expire after 7 days, and the
  only fix for "too many devices" is to wait.
- **10 App IDs per 7 days.** Each unique bundle identifier you sign consumes one
  slot. Signing the same bundle ID repeatedly does not add new App IDs, so pick
  one bundle ID and reuse it.
- **3 apps per device.** A single free Apple ID can have at most 3 sideloaded
  apps installed on one device at a time. SideStore's LiveContainer lifts this
  cap (see route 1).
- **One Apple ID per person.** Never share a single Apple ID across multiple
  users or devices. Sharing burns the 7-day device and App-ID budget fast and can
  lock the account.
- **No push (APNs), and possibly no App Group.** A free Personal Team cannot
  carry push entitlement or App Group containers. The app is designed to need
  neither: it talks to the DSH plugin's own listener with a bearer token. If a
  signing tool warns that an entitlement was stripped, that is expected and safe
  for this app.
- **Bundle ID may be rewritten.** SideStore, AltStore, and Xcode may rewrite the
  bundle identifier (for example to add a suffix). This is normal. Pairing binds
  to the instance, not the bundle ID, so a rewritten ID still pairs; just do not
  expect the exact `dev.dshios.client` string to survive.

### Do not use an enterprise certificate

Do not distribute this app through an enterprise (in-house) certificate, a shared
or leaked signing service, or any paid "install without a computer" service that
runs on someone else's certificate. Apple's Developer Enterprise Program is
licensed only for proprietary in-house apps distributed to your own employees.
Distributing a public app on an enterprise certificate violates that agreement:
Apple revokes the certificate (every installed copy dies instantly) and can
terminate the account. Self-sign with your own free Apple ID instead.

## Get the IPA

1. Open the repository's **Releases** page on GitHub.
2. Download `DshIOS-unsigned.ipa` and `SHA256SUMS` from the latest release.
3. Verify the checksum:

   ```
   shasum -a 256 DshIOS-unsigned.ipa
   # compare against the value in SHA256SUMS
   ```

The IPA is rebuilt and re-released by the `Build & Release iOS IPA` workflow on
every `v*` tag. To produce a build without releasing, run that workflow from the
**Actions** tab with the `release` input set to false.

## Route 1: SideStore + LiveContainer (phone-only)

Best when you only have the iPhone and no computer. Stays installed by refreshing
over your phone's network.

1. Install **SideStore** on the iPhone (from the SideStore website, following its
   current installer for your iOS version).
2. On a computer, download your Apple ID **app-specific password** (appleid
   account -> Sign-In and Security -> App-Specific Passwords) and use it once to
   pair SideStore with your Apple ID.
3. Transfer `DshIOS-unsigned.ipa` to the phone (AirDrop, Files, or a download).
4. In SideStore, install the IPA. SideStore re-signs it with your own Apple ID.
5. **LiveContainer (optional, lifts the 3-app cap).** If you already run more
   than two other sideloaded apps, install LiveContainer in SideStore, then open
   LiveContainer and install the IPA inside it. LiveContainer can host more apps
   than the 3-app limit because they share one signed container.
6. Keep SideStore's background refresh enabled so it re-signs before the 7-day
   expiry.

SideStore and LiveContainer are actively maintained; recent iOS point releases
have had refresh bugs that were fixed in later SideStore/LiveContainer updates,
so keep both apps updated.

## Route 2: AltStore Classic + AltServer

Best when you have a Mac or PC and want desktop-driven refresh. AltStore Classic
is the current maintained line (AltServer does the actual signing).

1. Install **AltServer** on macOS or Windows and its device companion (AltPlug on
   Linux) on the iPhone.
2. Connect the iPhone, log into AltServer with your Apple ID (again using an
   app-specific password).
3. Install **AltStore** onto the iPhone from AltServer.
4. Transfer `DshIOS-unsigned.ipa` to the phone and install it through AltStore,
   which re-signs it with your Apple ID.
5. Leave AltServer running (or use Remote AltServer) so AltStore refreshes the
   app before the 7-day expiry.

AltStore reports free-tier failures with specific codes: error **2009** is the
3-apps-per-device limit, and errors **1009 / 3013** are the 10-App-IDs-per-7-days
limit.

## Route 3: Xcode personal team

Simplest and the most "intended" path when you already have a Mac with Xcode.

1. Open the IPA, or build from source: `cd ios && xcodegen generate && open
   DshIOS.xcodeproj`.
2. In Xcode, set the target's **Signing & Capabilities** to your personal team.
   Xcode rewrites the bundle ID if needed to satisfy the free team.
3. Connect the iPhone, select it as the destination, and press Run. Xcode signs
   and installs a development build.
4. Re-run (or re-install) at least every 7 days.

This path needs a Mac and a USB connection or wireless debugging, and it rebuilds
from source rather than installing the prebuilt IPA.

## After installing

1. On the DSH host, open the DSH web UI and install the access plugin bundle
   (`dsh-ios-access`) with `plugin_manager install_bundle` (see the README).
2. In DSH, open the iOS access settings and start pairing. A QR code and a
   `dshios://pair?...` URL appear.
3. In the app, choose **Pair a host** and scan the QR (or open the pair URL).
   The app exchanges the one-time pairing token for a device token and a session.
4. Pick a host and start chatting.

If pairing fails with `PAIRING_CLOSED`, reopen pairing in DSH; the token is
one-time and short-lived. If the app stops launching after 7 days, re-sign and
reinstall via your chosen route.

### Which address the phone dials

In **iOS access → Network** you tick every address the phone may use. Each
ticked address becomes its own listener on the same port, so the same host can
be reachable from the home LAN and from a tailnet at once. The pairing card then
lets you choose which of those origins goes into the QR code — pick the network
the phone is actually on.

- **Home LAN, no certificate:** tick the `192.168.x.x` / `10.x.x.x` address and
  leave `lan` mode. A private address listens in plaintext, which is what the
  app's `NSAllowsLocalNetworking` allows. Nothing to install, nothing to trust.
- **Tailscale / ZeroTier:** tick the overlay address with `overlay` mode; the
  overlay encrypts the hop, so plaintext on that range is accepted.
- **From outside your network:** run Caddy/nginx with a real certificate in
  front of the loopback listener, use `reverse-proxy` mode, and enter that
  `https://` origin. A public address never listens in plaintext.

`0.0.0.0`, `::` and `*` are always refused: the listener binds one concrete
address per selection. Up to 8 addresses can be ticked at once.

## Updating from inside the app

There is no App Store channel, so the app updates itself from GitHub Releases:

1. On launch (at most once per 30 minutes) it reads
   `releases/latest` for this repository and compares the `v*` tag with its own
   `CFBundleShortVersionString`. A newer tag shows a banner: **发现新版本 X**.
2. Tapping 更新 downloads `DshIOS-unsigned.ipa` with a progress bar (bytes,
   speed, remaining time, cancel) and verifies it against the release's
   `SHA256SUMS`.
3. When the download finishes the **system share sheet opens automatically**.
   Hand the file to SideStore / AltStore / Sideloadly to re-sign and install.
4. If the share sheet is dismissed, **设置 → 更新 → 在文件中显示** copies the
   verified IPA to `Documents/Updates`, visible in the Files app under
   *On My iPhone → DSH* (`UIFileSharingEnabled`).

The tag is the version: tagging `v0.2.0` publishes an IPA whose
`CFBundleShortVersionString` is `0.2.0`, which is what the checker compares.
A build made with `workflow_dispatch` and `release=false` therefore cannot be
offered as an update.

Skipped versions are remembered; 设置 → 更新 has **检查更新** to force a check
and **清除跳过** to re-enable the banner.

## What is not possible with a free Apple ID

To be explicit about what no self-signing route can give you:

- **Long-lived installs.** Nothing survives the 7-day profile expiry without a
  paid account or a re-sign.
- **Push notifications and background remote notifications.** No APNs on a free
  team. The app does not need them; it uses an authenticated WebSocket to the
  plugin's listener while open.
- **App Group / shared container.** Not reliably available on a free team. Not
  used by this app.
- **TestFlight or App Store distribution.** TestFlight and the public App Store
  require the paid $99/yr Apple Developer Program. This project does not pursue
  them; distribution is direct sideloading only.
- **A fixed bundle identifier across tools.** Signing tools may rewrite it.
