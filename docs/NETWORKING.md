# Reaching the host: LAN, overlay and reverse proxy

`dsh-ios-access` runs inside DeepSeek Harness, so the plugin itself is
platform-neutral: the same bundle runs on Windows, Linux, Docker, Synology DSM,
fnOS and macOS. What differs is **how the iPhone finds and reaches that
machine**. This guide is the operator-facing half of
[`CONTRACT.md`](CONTRACT.md) §8; the plugin-side details are in
[`plugin/docs/DETAIL.md`](../plugin/docs/DETAIL.md).

Every claim here that the plugin enforces in code is marked **(enforced)**. The
platform steps (firewalls, permissions, package names) are instructions for your
host and are **not** checked by the test suite — see
[What this repository has actually verified](#what-this-repository-has-actually-verified).

## The three profiles

Pick one in **Settings → iOS access → Network** (or by hand in the plugin row;
a selection made in the page is stored in `<dshHome>/ios-access/settings.json`).

| Profile | Listener binds | QR carries | Use it when |
|---|---|---|---|
| `lan` | every ticked address (default loopback) | the primary ticked address | phone and host share a Wi-Fi/Ethernet network |
| `overlay` | a Tailscale or ZeroTier address | that address | phone and host are anywhere, connected by your own overlay |
| `reverse-proxy` | loopback only | your public `https://` origin | you already front DSH with Caddy/nginx and a trusted certificate |

Rules the plugin enforces:

- The listener never binds `0.0.0.0`, `::`, `*` or a zoned address; it binds one
  concrete literal per listener **(enforced)**.
- One selection may tick several addresses (up to 8). Each becomes its own
  listener on the same port, so a phone on the LAN and a phone on a tailnet can
  both connect; the pairing card picks which origin the QR carries **(enforced)**.
- A **public** address requires TLS, because the device token must not cross the
  internet in clear text **(enforced)**. A **private** address — RFC 1918,
  link-local, CGNAT `100.64.0.0/10`, IPv6 ULA/link-local — may listen in
  plaintext, which is what a certificate-less home NAS uses and what the app's
  `NSAllowsLocalNetworking` permits.
- `overlay` accepts a plaintext listener only on a Tailscale/ZeroTier range
  (`100.64.0.0/10`, `10.147.0.0/16`, `fd7a:115c:a1e0::/48`), where the overlay
  already encrypts the hop; every other address needs TLS **(enforced)**.
- `reverse-proxy` keeps the listener on loopback, requires an `https` public
  origin without credentials/path/query/fragment, and refuses listener TLS
  because your proxy is the TLS endpoint **(enforced)**.
- Every selected address/origin is added to DSH's `connection.trustedHosts`
  fence **(enforced, best effort at runtime)**; see
  [Trusted hosts](#trusted-hosts).

If the host has no address a phone can dial (for example a container with
published ports), the candidate list says so and the reverse proxy is the way in.

## Choosing an address

`GET /api/ios-access/network` lists every non-loopback IPv4/IPv6 address with its
class:

| Kind | Recognised from | Notes |
|---|---|---|
| `tailscale` | `100.64.0.0/10`, `fd7a:115c:a1e0::/48`, `tailscale*` interface | preferred candidate; encrypted transport |
| `lan` | RFC 1918, IPv6 ULA, plain Ethernet/Wi-Fi | private: plaintext allowed; TLS still recommended |
| `zerotier` | `10.147.0.0/16`, `zt*` interface | same overlay trust as Tailscale |
| `other` | public, APIPA, unknown | usually needs a reverse proxy |
| `docker` | `172.17–31.*` on `docker0`/`br-*` | not phone-reachable; see Docker below |

Preference order for the default is Tailscale, LAN, ZeroTier, other, Docker,
IPv4 before IPv6. IPv6 link-local addresses are hidden: they need a zone index a
phone cannot carry. mDNS is only advertised when the platform can publish; the
settings page shows the detected provider or the reason it is off.

## Windows

1. The DSH process listens on the profile's port (default 3445). Open it for the
   private network profile:
   ```powershell
   New-NetFirewallRule -DisplayName "DSH iOS access" -Direction Inbound `
     -Protocol TCP -LocalPort 3445 -Action Allow -Profile Private
   ```
   The first time DSH binds a non-loopback address Windows may show its own
   firewall prompt; allow **Private networks only**.
2. Prefer the `Private` network profile for your Wi-Fi. A `Public` profile blocks
   both the listener and mDNS by default.
3. A private LAN address works in plaintext, so no certificate is needed for
   the normal home case. If you do supply TLS, its subject/SAN must cover the
   address the phone dials (a DNS name is easier than an IP SAN), and iOS rejects
   self-signed material until the certificate is trusted in **Settings → General
   → VPN & Device Management** (iOS 16.3+ also needs **Certificate Trust
   Settings → Enable Full Trust**).
4. mDNS: Windows has no built-in responder. Apple Bonjour (installed by iTunes or
   Bonjour Print Services) provides `dns-sd.exe`; when it is on `PATH` the plugin
   delegates to it **(enforced)**. Without Bonjour the plugin falls back to its
   own responder, which can bind UDP 5353 only while mDNSResponder is absent
   **(enforced)**; otherwise discovery is reported unavailable and you type the
   address or use the QR code.
5. Tailscale for Windows installs a `100.x` adapter; re-open Settings → iOS
   access after connecting Tailscale so the candidate list is current, then pick
   that address with the `overlay` profile.

## Linux

1. Open the port in whatever firewall runs on the host:
   ```sh
   sudo ufw allow 3445/tcp                 # ufw
   sudo firewall-cmd --add-port=3445/tcp --permanent && sudo firewall-cmd --reload   # firewalld
   ```
2. Install Avahi's CLI so discovery delegates to the platform responder:
   ```sh
   sudo apt install avahi-utils            # Debian/Ubuntu
   sudo dnf install avahi-tools            # Fedora
   ```
   `avahi-publish-service` is then used **(enforced)**. If `avahi-daemon` runs but
   its CLI is missing, the plugin reports discovery as unavailable rather than
   fighting the daemon for UDP 5353 **(enforced)**.
3. A systemd-managed DSH process may need `AmbientCapabilities=CAP_NET_BIND_SERVICE`
   only if you choose a port below 1024; the default 3445 needs no privilege.
4. `overlay`: install `tailscale` or `zerotier-one` on the host, join the same
   network as the phone, then choose the `100.x`/`10.147.x` address with the
   `overlay` profile. Tailscale ACLs must allow the DSH port; MagicDNS names are
   not used by the QR code, which carries the literal address.
5. `reverse-proxy`: keep the plugin on loopback and let Caddy/nginx listen on 443
   (see [Reverse proxy](#reverse-proxy-caddy--nginx)).

## Docker

The profile model binds **one concrete address that the phone must be able to
route to**, and a container's own addresses are not routable from the LAN. That
rules out one common pattern and leaves two that work:

| Deployment | Works? | Why |
|---|---|---|
| `--network host` (Linux, DSM Container Manager) | **yes, recommended** | the container sees the host's interfaces, so LAN/Tailscale candidates are the host's, and the QR is correct |
| reverse proxy in the **same network namespace** as DSH (`network_mode: "service:dsh"`) | **yes, any Docker, including Docker Desktop** | proxy and plugin share loopback, so `reverse-proxy` mode's loopback listener is reachable from the proxy |
| published ports (`-p 3445:3445`) with the plugin binding a bridge address | **no** | the plugin can only bind inside the container (`172.17.x`), which the phone cannot dial; the QR would carry an unroutable address |

Host networking on Linux:

```sh
docker run --network host --pid host <dsh-image>
```

Published port plus a sidecar proxy on Docker Desktop / Docker Engine:

```yaml
services:
  dsh:
    image: <dsh-image>
    network_mode: host          # or omit and publish only the proxy port
    volumes:
      - ./ios-access:/home/dsh/.dsh/ios-access
  proxy:
    image: caddy:2
    network_mode: "service:dsh" # shares DSH's loopback: 127.0.0.1:3445 is reachable
    command: caddy run --config /etc/caddy/Caddyfile
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./certs:/certs:ro
```

Select `reverse-proxy` in the settings page and set the public origin to the
`https://` name Caddy is serving. Publish only the proxy's port (80/443 on the
`dsh` service when `network_mode: service:dsh` is used).

Inside a container, remember:

- the state directory (and therefore `settings.json` and the device registry)
  must be a volume, or a restart forgets every paired device;
- `mdns.enabled` needs multicast on the container's interface; host networking
  gives that, a bridge network usually does not. Discovery is optional — the QR
  code already carries the right origin;
- a candidate address of kind `docker` is deliberately deprioritised: it is a
  container path, not a phone path.

## Synology DSM

1. **Control Panel → Security → Firewall** (or the per-interface firewall):
   allow TCP 3445 from your LAN. DSM's default policy denies unlisted ports.
2. If you run DSH in **Container Manager**, use the **host** network; a bridge
   network hides the NAS's LAN address from the plugin and the QR code would be
   wrong. Mount `<stateDir>` as a volume.
3. mDNS: install the **Avahi** package from Package Center (or DSM's `avahi`
   stack) and make sure `avahi-publish-service` exists; the plugin then delegates
   to it **(enforced)**. Without it the embedded responder can work on the NAS's
   LAN interface, but DSM's firewall must also allow UDP 5353.
4. DSM's own **Login Portal → Advanced → Reverse Proxy** can front the plugin:
   source `https://dsh.example.com`, destination `http://127.0.0.1:3445`, then
   select `reverse-proxy` mode with that public origin. Enable **WebSocket** in
   the custom headers and raise the proxy timeout; `/api/remote.mux` is a
   long-lived upgrade. DSM's own reverse proxy requires a certificate for the
   name, which DSM can obtain via Let's Encrypt.
5. Quote Synology paths with spaces when setting `stateDir` by hand.

## fnOS

1. Open the listener port in **Settings → Firewall** (fnOS ships a firewall
   enabled by default on many builds).
2. The Docker integration in fnOS commonly runs containers on a bridge network:
   switch the DSH container to **host network**, or use the sidecar-proxy pattern
   from [Docker](#docker).
3. Install Avahi (`avahi-daemon` + `avahi-utils`) for discovery; otherwise the
   embedded responder works while UDP 5353 is free and the firewall allows it.
4. fnOS's own reverse-proxy/HTTPS feature can front the plugin; set the public
   origin and select `reverse-proxy`.

## macOS

1. **Local Network permission.** macOS 15+ prompts the first time DSH binds a
   non-loopback address or sends multicast. If you dismissed it, enable DSH under
   **System Settings → Privacy & Security → Local Network**; without it LAN
   connections and mDNS fail while loopback keeps working.
2. The Application Firewall may prompt to allow incoming connections; allow it
   for the DSH binary (or add it under **Options**). Tailscale's `utun` interface
   is usually exempt from that prompt.
3. `dns-sd` ships with macOS, so discovery delegates to it **(enforced)**. mDNS
   also needs Local Network permission, which is why the settings page can show
   "unavailable" even though `dns-sd` exists.
4. A private LAN address works in plaintext. If you want TLS on macOS, the
   certificate must cover the address/name the phone dials; macOS's own `.local`
   name is a convenient subject, but the QR code carries the literal address
   unless you use a reverse proxy.

## Reverse proxy (Caddy / nginx)

The proxy terminates TLS for the phone and forwards to the plugin's loopback
listener. It **must** forward `/api/remote.mux` WebSocket upgrades and allow large
bodies (the plugin's proxied body cap defaults to 160 MiB).

Caddy:

```caddyfile
dsh.example.com {
    reverse_proxy 127.0.0.1:3445 {
        flush_interval -1            # stream the event WebSocket promptly
    }
}
```

nginx:

```nginx
server {
    listen 443 ssl http2;
    server_name dsh.example.com;
    ssl_certificate     /etc/ssl/dsh/fullchain.pem;
    ssl_certificate_key /etc/ssl/dsh/key.pem;
    client_max_body_size 160m;
    proxy_read_timeout   3600s;

    location / {
        proxy_pass http://127.0.0.1:3445;
        proxy_http_version 1.1;
        proxy_set_header Upgrade    $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host       $host;
    }
}
```

Notes:

- Do not add HTTP basic auth in front of `/ios/*` or `/api/remote.mux`; the app
  authenticates with its own device token, and a proxy challenge would be
  answered with `401` instead of the token exchange.
- The plugin does not trust `X-Forwarded-*`; it proxies to DSH over loopback with
  DSH's own origin, so the proxy only needs to preserve the request path, method,
  body and upgrade headers.
- iOS App Transport Security requires a certificate the phone trusts. Self-signed
  certificates work only after installing the profile and enabling full trust;
  a public name with a real certificate (Let's Encrypt) is less work.

## Trusted hosts

DSH admits browser/API requests whose `Host` is loopback, the listener's own bind
address, or an entry in `connection.trustedHosts`. The plugin computes the
authorities a profile needs (the bound `host:port`, or the public origin's
`host[:port]`) and applies them to the live fence without dropping entries the
operator already configured **(enforced, best effort)**.

DSH 0.3.0-rc.2 validates that list at load and exposes no setter, so the plugin
replaces the contents of the validated array. If a future DSH hides it, the
network API answers `trustedHosts.restartRequired: true` with the required list
and the settings page shows "Restart DSH to apply: …" instead of pretending the
fence changed. Add those entries to the `connection` row in that case:

```yaml
- name: '@deepseek-ai/dsh-client-connection'
  config:
    trustedHosts:
      - dsh.example.com
      - 192.168.1.9:3445
```

Strictness: entries are bare canonical `host[:port]` authorities; a path, a
scheme, credentials or a zero-padded port is refused by DSH itself.

## What this repository has actually verified

The test suite (`node --test plugin/test/`) runs on Linux with **no** real NAS,
Windows host, Docker daemon or iPhone attached. Verified in code and tests:

- address classification, candidate ordering and IPv4/IPv6 CIDR boundaries;
- profile validation (wildcards, zones, TLS requirements, public-origin rules);
- DNS-SD encoding against a hand-derived byte vector, compression, query
  answers, TTL-0 goodbye, and CLI delegation argument construction;
- the network routes, a real listener rebind on loopback and the
  failed-rebind restore path;
- `settings.json` persistence and corruption handling;
- the trusted-host adapter against a stand-in connection service;
- mDNS detection against injected PATH/socket probes.

Not verified (no such hardware here): real Avahi/Bonjour publication, Windows
firewall behaviour, DSM/fnOS firewall panels, Docker networking modes, macOS
Local Network permission, Tailscale/ZeroTier transports, and any certificate
chain. Treat the platform steps above as documented procedure, not as a test
result.
