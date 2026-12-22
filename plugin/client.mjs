/**
 * Web-client half of dsh-ios-access: one Settings page that lists paired
 * devices, opens a pairing window and shows the QR the phone scans.
 *
 * The page reads and writes the Host management API under `/api/ios-access`
 * with the browser's own DSH session, so no token is handled here. Copy is
 * registered through the Client locale service; styling uses only the host's
 * `--dsw-alias-*` theme tokens.
 */

window.__ModuleLoader__.load({
  id: 'dsh-ios-access',
  factory(require) {
    const React = require('react')
    const { createElement: h, useCallback, useEffect, useMemo, useRef, useState } = React

    const NAMESPACE = 'settings.iosAccess'
    const PAGE_SIZE = 10

    const en = {
      nav: 'iOS access',
      title: 'iOS access',
      description: 'Pair a native iOS client with this host and manage the devices that may connect.',
      listener: 'Listener',
      listenerValue: '{origin} · TLS {tls} · LAN {lan}',
      instance: 'Instance',
      pairing: 'Pairing',
      pairingHint: 'Open a pairing window, then scan the code with the iOS app. A window closes as soon as one device pairs.',
      openPairing: 'Open pairing window',
      closePairing: 'Close',
      pairingExpires: 'This window closes at {time}.',
      pairUrl: 'Pair URL',
      copy: 'Copy',
      copied: 'Copied',
      devices: 'Devices',
      devicesCount: '{count} paired',
      search: 'Search devices',
      noDevices: 'No device has paired with this host yet.',
      noMatches: 'No device matches this search.',
      label: 'Device',
      platform: 'Platform',
      lastSeen: 'Last seen',
      expires: 'Expires',
      created: 'Paired',
      revoke: 'Revoke',
      revoking: 'Revoking…',
      reset: 'Reset all devices',
      resetConfirm: 'Remove every paired device? Each phone has to pair again.',
      resetting: 'Removing…',
      previous: 'Previous',
      next: 'Next',
      page: 'Page {page} of {pages}',
      never: 'never',
      revoked: 'revoked',
      failed: 'The request failed: {message}',
      refresh: 'Refresh',
      network: 'Network',
      networkHint: 'Choose how the phone reaches this host. Saving rebinds the listener, updates the trusted hosts and restarts discovery.',
      currentProfile: 'Current',
      mode: 'Mode',
      modeLan: 'LAN with TLS',
      modeOverlay: 'Overlay (Tailscale / ZeroTier)',
      modeReverseProxy: 'Reverse proxy (public HTTPS)',
      bindAddress: 'Address',
      bindAddressLoopback: 'This host only (127.0.0.1)',
      noCandidates: 'No external address was found. A reverse proxy on this host is the only way a phone can reach it.',
      publicOrigin: 'Public origin',
      publicOriginPlaceholder: 'https://dsh.example.com',
      mdns: 'Discovery (mDNS)',
      mdnsRunning: 'advertising as {hostname}',
      mdnsOff: 'off',
      mdnsUnavailable: 'unavailable: {reason}',
      mdnsConfigHint: 'Set mdns.enabled in the plugin configuration to advertise this host on the local network.',
      reverseProxyWarning: 'The proxy must serve https and forward /api/remote.mux WebSocket upgrades to this loopback listener.',
      trustedHosts: 'Trusted hosts',
      trustedHostsRestart: 'Restart DSH to apply: {list}',
      profileOrigin: 'Pairing origin',
      saveNetwork: 'Save network',
      saving: 'Saving…',
      saved: 'Saved',
      pairAddress: 'Pairing address',
      bindFailures: 'These addresses could not be bound:',
      reverseProxyLoopbackOnly: 'Reverse-proxy mode listens on loopback only; unselect {list}.',
      selectOneAddress: 'Tick at least one address to listen on.',
      bindAddressMultiple: 'tick every address a phone may use',
      loopbackOnly: 'Loopback is only reachable from this host. A phone needs a LAN address, an overlay address or a public origin.',
      lanNeedsTls: 'LAN mode refuses a plaintext listener on a public address: the device token must not cross the internet in clear text. {address} needs TLS material (tls.mode "provided" with tls.certFile and tls.keyFile); the current value is "{tls}". Private addresses such as 192.168.x.x or 10.x.x.x listen in plaintext.',
      overlayNeedsTls: '{address} is a {kind} address, not a Tailscale or ZeroTier one, so overlay mode also needs TLS material. Use reverse-proxy mode instead if a phone must reach this host from outside.',
      publicOriginRequired: 'Reverse-proxy mode needs the public https origin the phone will dial, for example https://dsh.example.com.',
      blocked: 'This selection cannot be saved yet:',
    }

    const zh = {
      nav: 'iOS 接入',
      title: 'iOS 接入',
      description: '把原生 iOS 客户端与本机配对，并管理允许连接的设备。',
      listener: '监听',
      listenerValue: '{origin} · TLS {tls} · 局域网 {lan}',
      instance: '实例',
      pairing: '配对',
      pairingHint: '打开配对窗口，然后用 iOS App 扫描二维码。一台设备配对成功后窗口立即关闭。',
      openPairing: '打开配对窗口',
      closePairing: '关闭',
      pairingExpires: '本窗口在 {time} 关闭。',
      pairUrl: '配对链接',
      copy: '复制',
      copied: '已复制',
      devices: '设备',
      devicesCount: '已配对 {count} 台',
      search: '搜索设备',
      noDevices: '还没有设备与本机配对。',
      noMatches: '没有匹配的设备。',
      label: '设备',
      platform: '平台',
      lastSeen: '最近活动',
      expires: '到期',
      created: '配对时间',
      revoke: '吊销',
      revoking: '正在吊销…',
      reset: '重置全部设备',
      resetConfirm: '删除所有已配对设备？每台手机都需要重新配对。',
      resetting: '正在删除…',
      previous: '上一页',
      next: '下一页',
      page: '第 {page} / {pages} 页',
      never: '从未',
      revoked: '已吊销',
      failed: '请求失败：{message}',
      refresh: '刷新',
      network: '网络',
      networkHint: '选择手机如何连到本机。保存后会重新绑定监听、更新受信主机并重启发现。',
      currentProfile: '当前',
      mode: '模式',
      modeLan: '局域网（带 TLS）',
      modeOverlay: 'Overlay（Tailscale / ZeroTier）',
      modeReverseProxy: '反向代理（公网 HTTPS）',
      bindAddress: '地址',
      bindAddressLoopback: '仅本机（127.0.0.1）',
      noCandidates: '没有找到外部地址。手机只能通过本机上的反向代理连入。',
      publicOrigin: '公网 origin',
      publicOriginPlaceholder: 'https://dsh.example.com',
      mdns: '发现（mDNS）',
      mdnsRunning: '已广播为 {hostname}',
      mdnsOff: '关闭',
      mdnsUnavailable: '不可用：{reason}',
      mdnsConfigHint: '在插件配置中设置 mdns.enabled 可在局域网广播本机。',
      reverseProxyWarning: '代理必须提供 https，并把 /api/remote.mux 的 WebSocket 升级转发到本机回环监听。',
      trustedHosts: '受信主机',
      trustedHostsRestart: '需要重启 DSH 才能生效：{list}',
      profileOrigin: '配对 origin',
      saveNetwork: '保存网络',
      saving: '正在保存…',
      saved: '已保存',
      bindAddressMultiple: '勾选手机可能用到的每个地址',
      selectOneAddress: '至少勾选一个地址。',
      reverseProxyLoopbackOnly: '反向代理模式只监听回环地址，请取消勾选 {list}。',
      bindFailures: '这些地址无法绑定：',
      pairAddress: '配对地址',
      loopbackOnly: '仅本机监听只有这台机器能连；手机需要一个局域网地址、Overlay 地址或公网 origin。',
      lanNeedsTls: '局域网模式拒绝在公网地址上明文监听：设备令牌不能以明文穿越公网。{address} 需要 TLS（tls.mode "provided" 加上 tls.certFile 与 tls.keyFile），当前值是「{tls}」。像 192.168.x.x、10.x.x.x 这样的私有地址可以直接明文监听。',
      overlayNeedsTls: '{address} 属于 {kind} 地址，不是 Tailscale / ZeroTier 地址，因此 Overlay 模式同样需要 TLS 材料。如果手机要从外网连入，请改用反向代理模式。',
      publicOriginRequired: '反向代理模式需要填手机将要访问的公网 https origin，例如 https://dsh.example.com。',
      blocked: '当前选择还不能保存：',
    }

    /**
     * Translate with the injected seat when present, falling back to the English
     * dictionary so the page still renders if the seat is unavailable.
     * @param {((key: string, vars?: object) => string)|undefined} t - injected translate.
     * @param {string} key - dictionary key.
     * @param {object} [vars] - placeholder values.
     * @returns {string} the rendered copy.
     */
    function translate(t, key, vars) {
      if (typeof t === 'function') return t(key, vars)
      const template = en[key] ?? key
      if (vars === undefined) return template
      return template.replace(/\{(\w+)\}/gu, (match, name) => (vars[name] === undefined ? match : String(vars[name])))
    }

    /**
     * Call one management endpoint.
     * @param {string} path - path after `/api/ios-access`.
     * @param {object} [init] - fetch options.
     * @returns {Promise<any>} the JSON body.
     */
    async function call(path, init) {
      const response = await fetch(`/api/ios-access${path}`, {
        credentials: 'same-origin',
        ...init,
        headers: { 'content-type': 'application/json', ...init?.headers },
      })
      const body = await response.json().catch(() => ({}))
      if (!response.ok) {
        const error = new Error(body.message ?? body.error ?? `HTTP ${String(response.status)}`)
        error.code = body.error
        throw error
      }
      return body
    }

    /**
     * @param {number} milliseconds - epoch milliseconds.
     * @returns {string} a locale-shaped timestamp, or an em dash.
     */
    function stamp(milliseconds) {
      if (typeof milliseconds !== 'number' || milliseconds <= 0) return '—'
      return new Date(milliseconds).toLocaleString()
    }

    const styles = {
      page: { display: 'flex', flexDirection: 'column', gap: '16px', color: 'var(--dsw-alias-label-primary)' },
      header: { display: 'flex', flexDirection: 'column', gap: '4px' },
      title: { fontSize: '15px', fontWeight: 600, color: 'var(--dsw-alias-label-primary)' },
      hint: { fontSize: '12px', color: 'var(--dsw-alias-label-tertiary)' },
      card: {
        border: '1px solid var(--dsw-alias-border-l2)',
        borderRadius: '8px',
        background: 'var(--dsw-alias-bg-layer-1)',
        padding: '12px',
        display: 'flex',
        flexDirection: 'column',
        gap: '8px',
      },
      row: { display: 'flex', alignItems: 'center', gap: '8px', flexWrap: 'wrap' },
      between: { display: 'flex', alignItems: 'center', justifyContent: 'space-between', gap: '8px' },
      meta: { fontSize: '12px', color: 'var(--dsw-alias-label-secondary)', fontFamily: 'var(--dsw-font-mono, monospace)' },
      button: {
        border: '1px solid var(--dsw-alias-border-l2)',
        borderRadius: '6px',
        background: 'var(--dsw-alias-bg-layer-2)',
        color: 'var(--dsw-alias-label-primary)',
        padding: '4px 10px',
        fontSize: '12px',
        cursor: 'pointer',
      },
      primary: {
        border: '1px solid var(--dsw-alias-button-primary-fill)',
        borderRadius: '6px',
        background: 'var(--dsw-alias-button-primary-fill)',
        color: 'var(--dsw-alias-label-primary-foreground)',
        padding: '4px 12px',
        fontSize: '12px',
        cursor: 'pointer',
      },
      danger: {
        border: '1px solid var(--dsw-alias-state-error-primary)',
        borderRadius: '6px',
        background: 'transparent',
        color: 'var(--dsw-alias-state-error-primary)',
        padding: '4px 10px',
        fontSize: '12px',
        cursor: 'pointer',
      },
      input: {
        border: '1px solid var(--dsw-alias-border-l2)',
        borderRadius: '6px',
        background: 'var(--dsw-alias-bg-base)',
        color: 'var(--dsw-alias-label-primary)',
        padding: '4px 8px',
        fontSize: '12px',
        minWidth: '160px',
      },
      table: { width: '100%', borderCollapse: 'collapse', fontSize: '12px' },
      cell: { textAlign: 'left', padding: '6px 8px', borderBottom: '1px solid var(--dsw-alias-border-l1)', verticalAlign: 'top' },
      // A definite, non-shrinking box: the QR SVG is fluid (`width="100%"`),
      // so it fills this box instead of overflowing into the pair-URL column.
      qr: {
        width: '180px',
        height: '180px',
        flex: '0 0 180px',
        boxSizing: 'border-box',
        background: '#ffffff',
        borderRadius: '6px',
        padding: '6px',
        overflow: 'hidden',
        alignSelf: 'flex-start',
      },
      error: { fontSize: '12px', color: 'var(--dsw-alias-state-error-primary)' },
    }

    /**
     * The network card (§8): candidate addresses, reachability mode, public
     * origin for a reverse proxy, and the mDNS/TLS consequences of the choice.
     * @param {object} props - the current network state and the save handler.
     * @returns {any} the rendered card.
     */
    function NetworkSection(props) {
      const t = props.t
      const network = props.network
      /** Every selected address; a phone may reach this host on more than one. */
      const currentAddresses = () => (Array.isArray(network.listeners) && network.listeners.length > 0
        ? network.listeners.map(listener => listener.bindAddress)
        : [network.profile.bindAddress])
      const [mode, setMode] = useState(network.profile.mode)
      const [bindAddresses, setBindAddresses] = useState(currentAddresses)
      const [publicOrigin, setPublicOrigin] = useState(network.profile.publicOrigin ?? '')

      useEffect(() => {
        setMode(network.profile.mode)
        setBindAddresses(currentAddresses())
        setPublicOrigin(network.profile.publicOrigin ?? '')
      }, [network])

      const toggleAddress = (address) => {
        setBindAddresses(current => (current.includes(address)
          ? current.filter(entry => entry !== address)
          : [...current, address]))
      }

      const choices = [
        { address: '127.0.0.1', label: translate(t, 'bindAddressLoopback') },
        ...network.candidates.map(candidate => ({ address: candidate.address, label: candidate.label })),
      ]
      const modes = [
        ['lan', translate(t, 'modeLan')],
        ['overlay', translate(t, 'modeOverlay')],
        ['reverse-proxy', translate(t, 'modeReverseProxy')],
      ]
      // Explain *before* the request why a selection cannot be saved. The server
      // rejects these combinations on purpose (`resolveProfile`), and a bare
      // "request failed" for every choice made the page look broken.
      const tlsMode = network.profile.tls?.mode ?? 'disabled'
      const tlsProvided = tlsMode === 'provided'
      const blockers = []
      if (mode === 'reverse-proxy') {
        const dialled = bindAddresses.filter(address => address !== '127.0.0.1')
        if (dialled.length > 0) blockers.push(translate(t, 'reverseProxyLoopbackOnly', { list: dialled.join(', ') }))
        if (publicOrigin.trim() === '') blockers.push(translate(t, 'publicOriginRequired'))
      } else {
        if (bindAddresses.length === 0) blockers.push(translate(t, 'selectOneAddress'))
        for (const address of bindAddresses) {
          if (address === '127.0.0.1') continue
          const candidate = network.candidates.find(entry => entry.address === address)
          const isPrivate = candidate === undefined ? true : candidate.private !== false
          if (mode === 'lan' && !tlsProvided && !isPrivate) {
            blockers.push(translate(t, 'lanNeedsTls', { address, tls: tlsMode }))
          }
          if (mode === 'overlay' && !tlsProvided) {
            const kind = candidate?.kind ?? 'other'
            if (kind !== 'tailscale' && kind !== 'zerotier') {
              blockers.push(translate(t, 'overlayNeedsTls', { address, kind }))
            }
          }
        }
      }
      const loopbackWarning = mode !== 'reverse-proxy' && bindAddresses.length === 1 && bindAddresses[0] === '127.0.0.1'
      const failures = Array.isArray(network.failures) ? network.failures : []
      const mdnsText = network.mdns.running
        ? translate(t, 'mdnsRunning', { hostname: network.mdns.hostname })
        : network.mdns.enabled
          ? translate(t, 'mdnsUnavailable', { reason: network.mdns.reason ?? translate(t, 'mdnsOff') })
          : translate(t, 'mdnsOff')

      return h('div', { style: styles.card },
        h('div', { style: styles.between },
          h('div', { style: styles.title }, translate(t, 'network')),
          h('span', { style: styles.meta },
            `${translate(t, 'currentProfile')}: ${network.profile.mode} · `
            + `${(Array.isArray(network.listeners) ? network.listeners.map(listener => listener.bindAddress) : [network.profile.bindAddress]).join(', ')} · `
            + network.origin),
        ),
        h('div', { style: styles.hint }, translate(t, 'networkHint')),
        h('div', { style: styles.row },
          h('span', { style: styles.meta }, translate(t, 'mode')),
          ...modes.map(([value, label]) => h('label', { key: value, style: styles.row },
            h('input', {
              type: 'radio',
              name: 'ios-access-mode',
              checked: mode === value,
              onChange: () => {
                setMode(value)
                // Keep the two controls consistent: a reverse proxy always
                // listens on loopback, and an overlay starts from an address
                // that can actually be dialled.
                if (value === 'reverse-proxy') {
                  setBindAddresses(['127.0.0.1'])
                } else if (value === 'overlay' && bindAddresses.every(address => address === '127.0.0.1')) {
                  const dialable = network.candidates.find(candidate => candidate.address !== '127.0.0.1')
                  if (dialable !== undefined) setBindAddresses([dialable.address])
                }
              },
            }),
            h('span', null, label),
          )),
        ),
        mode === 'reverse-proxy' ? h('div', { style: styles.row },
          h('span', { style: styles.meta }, translate(t, 'publicOrigin')),
          h('input', {
            style: styles.input,
            type: 'url',
            value: publicOrigin,
            placeholder: translate(t, 'publicOriginPlaceholder'),
            'aria-label': translate(t, 'publicOrigin'),
            onChange: (event) => setPublicOrigin(event.target.value),
          }),
        ) : null,
        h('div', { style: styles.row },
          h('span', { style: styles.meta }, translate(t, 'bindAddress')),
          h('span', { style: styles.hint }, translate(t, 'bindAddressMultiple')),
          // Checkboxes, not radios: one listener per selected address, so a
          // phone on the LAN and a phone on the overlay can both connect.
          ...choices.map(choice => h('label', { key: choice.address, style: styles.row },
            h('input', {
              type: 'checkbox',
              checked: bindAddresses.includes(choice.address),
              onChange: () => toggleAddress(choice.address),
              disabled: mode === 'reverse-proxy',
            }),
            h('span', null, choice.label),
          )),
        ),
        network.candidates.length === 0 ? h('div', { style: styles.hint }, translate(t, 'noCandidates')) : null,
        h('div', { style: styles.between },
          h('span', { style: styles.meta }, `${translate(t, 'mdns')}: ${mdnsText}`),
          h('span', { style: styles.meta }, `${translate(t, 'profileOrigin')}: ${network.origin}`),
        ),
        h('div', { style: styles.hint }, translate(t, 'mdnsConfigHint')),
        h('div', { style: styles.hint },
          `${translate(t, 'trustedHosts')}: ${network.trustedHosts.required.join(', ') || '—'}`),
        network.trustedHosts.restartRequired
          ? h('div', { style: styles.error }, translate(t, 'trustedHostsRestart', { list: network.trustedHosts.required.join(', ') }))
          : null,
        mode === 'reverse-proxy' ? h('div', { style: styles.error }, translate(t, 'reverseProxyWarning')) : null,
        loopbackWarning ? h('div', { style: styles.hint }, translate(t, 'loopbackOnly')) : null,
        failures.length === 0 ? null : h('div', { style: styles.error },
          h('div', null, translate(t, 'bindFailures')),
          ...failures.map(failure => h('div', { key: failure.address },
            `· ${failure.address}: ${failure.message}`)),
        ),
        blockers.length === 0 ? null : h('div', { style: styles.error },
          h('div', null, translate(t, 'blocked')),
          ...blockers.map((blocker, index) => h('div', { key: String(index) }, `· ${blocker}`)),
        ),
        h('div', { style: styles.row },
          h('button', {
            type: 'button',
            style: styles.primary,
            disabled: props.busy || blockers.length > 0,
            onClick: () => props.onSave({
              mode,
              bindAddresses,
              publicOrigin: mode === 'reverse-proxy' ? publicOrigin : undefined,
            }),
          }, translate(t, props.busy ? 'saving' : 'saveNetwork')),
          props.saved ? h('span', { style: styles.hint }, translate(t, 'saved')) : null,
        ),
      )
    }

    /** The Settings page: pairing window, device list and listener readout. */
    function IosAccessSection(props) {
      const t = typeof props.t === 'function' ? props.t : undefined
      const [health, setHealth] = useState(undefined)
      const [devices, setDevices] = useState([])
      const [pairing, setPairing] = useState(undefined)
      const [error, setError] = useState(undefined)
      const [busy, setBusy] = useState(false)
      const [query, setQuery] = useState('')
      const [page, setPage] = useState(0)
      const [copied, setCopied] = useState(false)
      const [network, setNetwork] = useState(undefined)
      const [networkSaved, setNetworkSaved] = useState(false)
      // Which bound address the next pairing link should carry; the phone may be
      // on the LAN while this host also listens on an overlay.
      const [pairAddress, setPairAddress] = useState(undefined)
      const mounted = useRef(true)

      const refresh = useCallback(async () => {
        try {
          const [healthBody, listBody, networkBody] = await Promise.all([
            call('/health'),
            call('/devices'),
            // An older host may not expose the reachability API yet; the rest
            // of the page still works, so the card is simply omitted.
            call('/network').catch(() => undefined),
          ])
          if (!mounted.current) return
          setHealth(healthBody)
          setDevices(listBody.devices ?? [])
          if (networkBody !== undefined) setNetwork(networkBody)
          setError(undefined)
        } catch (cause) {
          if (mounted.current) setError(cause)
        }
      }, [])

      useEffect(() => {
        mounted.current = true
        void refresh()
        return () => { mounted.current = false }
      }, [refresh])

      const filtered = useMemo(() => {
        const needle = query.trim().toLowerCase()
        if (needle === '') return devices
        return devices.filter(device => [device.label, device.platform, device.clientVersion, device.id]
          .some(value => typeof value === 'string' && value.toLowerCase().includes(needle)))
      }, [devices, query])

      const pages = Math.max(1, Math.ceil(filtered.length / PAGE_SIZE))
      const current = Math.min(page, pages - 1)
      const visible = filtered.slice(current * PAGE_SIZE, current * PAGE_SIZE + PAGE_SIZE)

      const boundListeners = Array.isArray(network?.listeners) ? network.listeners : []
      const pairTarget = pairAddress
        ?? (boundListeners.find(listener => !listener.loopback) ?? boundListeners[0])?.bindAddress

      const openPairing = async () => {
        setBusy(true)
        try {
          const body = await call('/pairing/open', {
            method: 'POST',
            body: JSON.stringify(pairTarget === undefined ? {} : { address: pairTarget }),
          })
          if (mounted.current) setPairing(body)
          setError(undefined)
        } catch (cause) {
          if (mounted.current) setError(cause)
        } finally {
          if (mounted.current) setBusy(false)
        }
      }

      const revoke = async (deviceId) => {
        setBusy(true)
        try {
          await call('/devices/revoke', { method: 'POST', body: JSON.stringify({ deviceId }) })
          await refresh()
        } catch (cause) {
          if (mounted.current) setError(cause)
        } finally {
          if (mounted.current) setBusy(false)
        }
      }

      const reset = async () => {
        if (!globalThis.confirm?.(translate(t, 'resetConfirm'))) return
        setBusy(true)
        try {
          await call('/devices/reset', { method: 'POST', body: JSON.stringify({ confirm: true }) })
          await refresh()
        } catch (cause) {
          if (mounted.current) setError(cause)
        } finally {
          if (mounted.current) setBusy(false)
        }
      }

      const copy = async () => {
        if (pairing === undefined) return
        try {
          await globalThis.navigator?.clipboard?.writeText(pairing.pairUrl)
          setCopied(true)
          setTimeout(() => { if (mounted.current) setCopied(false) }, 1_500)
        } catch (cause) {
          if (mounted.current) setError(cause)
        }
      }

      const saveNetwork = async (selection) => {
        setBusy(true)
        try {
          const body = await call('/network/select', { method: 'POST', body: JSON.stringify(selection) })
          if (mounted.current) {
            setNetwork(body)
            setPairing(undefined)
            setPairAddress(undefined)
            setCopied(false)
            setNetworkSaved(true)
            setTimeout(() => { if (mounted.current) setNetworkSaved(false) }, 1_500)
          }
          setError(undefined)
        } catch (cause) {
          if (mounted.current) setError(cause)
        } finally {
          if (mounted.current) setBusy(false)
        }
      }

      const listener = health?.listen
      return h('div', { style: styles.page },
        h('div', { style: styles.header },
          h('div', { style: styles.title }, translate(t, 'title')),
          h('div', { style: styles.hint }, translate(t, 'description')),
        ),
        listener === undefined ? null : h('div', { style: styles.card },
          h('div', { style: styles.between },
            h('span', { style: styles.meta },
              `${translate(t, 'listener')}: ${translate(t, 'listenerValue', {
                origin: listener.origin,
                tls: listener.tls,
                lan: listener.lanMode ? 'on' : 'off',
              })}`),
            h('span', { style: styles.meta }, `${translate(t, 'instance')}: ${health.instanceId}`),
          ),
        ),
        network === undefined ? null : h(NetworkSection, {
          t,
          network,
          busy,
          saved: networkSaved,
          onSave: (selection) => { void saveNetwork(selection) },
        }),
        error === undefined ? null : h('div', { style: styles.error }, translate(t, 'failed', { message: error.message })),
        h('div', { style: styles.card },
          h('div', { style: styles.between },
            h('div', { style: styles.title }, translate(t, 'pairing')),
            pairing === undefined
              ? h('button', { type: 'button', style: styles.primary, disabled: busy, onClick: openPairing }, translate(t, 'openPairing'))
              : h('button', { type: 'button', style: styles.button, onClick: () => { setPairing(undefined); setCopied(false) } }, translate(t, 'closePairing')),
          ),
          h('div', { style: styles.hint }, translate(t, 'pairingHint')),
          boundListeners.length <= 1 ? null : h('div', { style: styles.row },
            h('span', { style: styles.meta }, translate(t, 'pairAddress')),
            ...boundListeners.map(listener => h('label', { key: listener.bindAddress, style: styles.row },
              h('input', {
                type: 'radio',
                name: 'ios-access-pair-address',
                checked: pairTarget === listener.bindAddress,
                onChange: () => { setPairAddress(listener.bindAddress); setPairing(undefined) },
              }),
              h('span', null, `${listener.bindAddress} · ${listener.origin}`),
            )),
          ),
          pairing === undefined ? null : h('div', { style: styles.row },
            h('div', { style: styles.qr, 'aria-hidden': true, dangerouslySetInnerHTML: { __html: pairing.qrSvg } }),
            h('div', { style: { display: 'flex', flexDirection: 'column', gap: '6px', minWidth: 0 } },
              h('div', { style: styles.hint }, translate(t, 'pairingExpires', { time: stamp(pairing.expiresAt) })),
              h('div', { style: styles.meta, wordBreak: 'break-all' }, `${translate(t, 'pairUrl')}: ${pairing.pairUrl}`),
              h('div', { style: styles.row },
                h('button', { type: 'button', style: styles.button, onClick: copy }, translate(t, copied ? 'copied' : 'copy')),
                h('button', { type: 'button', style: styles.button, onClick: openPairing, disabled: busy }, translate(t, 'refresh')),
              ),
            ),
          ),
        ),
        h('div', { style: styles.card },
          h('div', { style: styles.between },
            h('div', { style: styles.title }, `${translate(t, 'devices')} · ${translate(t, 'devicesCount', { count: health?.devices ?? devices.length })}`),
            h('div', { style: styles.row },
              h('input', {
                style: styles.input,
                type: 'search',
                value: query,
                placeholder: translate(t, 'search'),
                'aria-label': translate(t, 'search'),
                onChange: (event) => { setQuery(event.target.value); setPage(0) },
              }),
              h('button', { type: 'button', style: styles.danger, disabled: busy || devices.length === 0, onClick: reset }, translate(t, busy ? 'resetting' : 'reset')),
            ),
          ),
          visible.length === 0
            ? h('div', { style: styles.hint }, translate(t, devices.length === 0 ? 'noDevices' : 'noMatches'))
            : h('table', { style: styles.table },
              h('thead', null, h('tr', null,
                h('th', { style: styles.cell }, translate(t, 'label')),
                h('th', { style: styles.cell }, translate(t, 'platform')),
                h('th', { style: styles.cell }, translate(t, 'lastSeen')),
                h('th', { style: styles.cell }, translate(t, 'created')),
                h('th', { style: styles.cell }, translate(t, 'expires')),
                h('th', { style: styles.cell }, ''),
              )),
              h('tbody', null, visible.map(device => h('tr', { key: device.id },
                h('td', { style: styles.cell },
                  h('div', null, device.label),
                  h('div', { style: styles.meta }, device.id),
                  device.revokedAt === undefined ? null : h('div', { style: styles.error }, translate(t, 'revoked')),
                ),
                h('td', { style: styles.cell }, `${device.platform}${device.clientVersion === undefined ? '' : ` · ${device.clientVersion}`}`),
                h('td', { style: styles.cell }, device.lastSeenAt === undefined ? translate(t, 'never') : stamp(device.lastSeenAt)),
                h('td', { style: styles.cell }, stamp(device.createdAt)),
                h('td', { style: styles.cell }, stamp(device.expiresAt)),
                h('td', { style: styles.cell },
                  h('button', { type: 'button', style: styles.danger, disabled: busy, onClick: () => revoke(device.id) }, translate(t, 'revoke')),
                ),
              ))),
            ),
          pages <= 1 ? null : h('div', { style: styles.between },
            h('span', { style: styles.hint }, translate(t, 'page', { page: current + 1, pages })),
            h('div', { style: styles.row },
              h('button', { type: 'button', style: styles.button, disabled: current === 0, onClick: () => setPage(current - 1) }, translate(t, 'previous')),
              h('button', { type: 'button', style: styles.button, disabled: current >= pages - 1, onClick: () => setPage(current + 1) }, translate(t, 'next')),
            ),
          ),
        ),
      )
    }

    return {
      inject: ['slots', 'locale'],
      /**
       * @param {any} ctx - client plugin context.
       */
      apply(ctx) {
        ctx.effect(() => ctx.locale.register(NAMESPACE, 'en', en), 'ios-access: en dictionary')
        ctx.effect(() => ctx.locale.register(NAMESPACE, 'zh', zh), 'ios-access: zh dictionary')
        const t = ctx.locale.bind(NAMESPACE)
        ctx.slots.inject('settings.section', () => ctx.slots.register({
          name: 'settings.section',
          id: 'ios-access',
          order: 10,
          label: () => t('nav'),
          locale: NAMESPACE,
        }, IosAccessSection))
      },
    }
  },
})
