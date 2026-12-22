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
      qr: { width: '180px', height: '180px', background: '#ffffff', borderRadius: '6px', padding: '6px' },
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
      const [mode, setMode] = useState(network.profile.mode)
      const [bindAddress, setBindAddress] = useState(network.profile.bindAddress)
      const [publicOrigin, setPublicOrigin] = useState(network.profile.publicOrigin ?? '')

      useEffect(() => {
        setMode(network.profile.mode)
        setBindAddress(network.profile.bindAddress)
        setPublicOrigin(network.profile.publicOrigin ?? '')
      }, [network])

      const choices = [
        { address: '127.0.0.1', label: translate(t, 'bindAddressLoopback') },
        ...network.candidates.map(candidate => ({ address: candidate.address, label: candidate.label })),
      ]
      const modes = [
        ['lan', translate(t, 'modeLan')],
        ['overlay', translate(t, 'modeOverlay')],
        ['reverse-proxy', translate(t, 'modeReverseProxy')],
      ]
      const mdnsText = network.mdns.running
        ? translate(t, 'mdnsRunning', { hostname: network.mdns.hostname })
        : network.mdns.enabled
          ? translate(t, 'mdnsUnavailable', { reason: network.mdns.reason ?? translate(t, 'mdnsOff') })
          : translate(t, 'mdnsOff')

      return h('div', { style: styles.card },
        h('div', { style: styles.between },
          h('div', { style: styles.title }, translate(t, 'network')),
          h('span', { style: styles.meta },
            `${translate(t, 'currentProfile')}: ${network.profile.mode} · ${network.profile.bindAddress} · ${network.origin}`),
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
                  setBindAddress('127.0.0.1')
                } else if (value === 'overlay' && bindAddress === '127.0.0.1') {
                  const dialable = network.candidates.find(candidate => candidate.address !== '127.0.0.1')
                  if (dialable !== undefined) setBindAddress(dialable.address)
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
          ...choices.map(choice => h('label', { key: choice.address, style: styles.row },
            h('input', {
              type: 'radio',
              name: 'ios-access-bind',
              checked: bindAddress === choice.address,
              onChange: () => setBindAddress(choice.address),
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
        h('div', { style: styles.row },
          h('button', {
            type: 'button',
            style: styles.primary,
            disabled: props.busy,
            onClick: () => props.onSave({
              mode,
              bindAddress,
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

      const openPairing = async () => {
        setBusy(true)
        try {
          const body = await call('/pairing/open', { method: 'POST', body: JSON.stringify({}) })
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
