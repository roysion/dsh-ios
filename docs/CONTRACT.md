# 契约（冻结）· ios-access ↔ iOS 客户端

本文件是**唯一接口事实源**。插件与客户端并行开发时，任何一方偏离此处都必须先改本文件。
背景研究产物在 `/tmp/dshgo-full`（dsh-Go 文本子集）与 `/tmp/dshmobile`（dsh-mobile 源码），可直接查阅。

---

## 0. 术语与端口

| 项 | 值 |
|---|---|
| 插件名（npm） | `dsh-ios-access` |
| bundle row id | `ios-access`、`ios-access-settings` |
| 宿主路由前缀 | `/api/ios-access`（注册在 DSH webserver 上，**只用于管理面**） |
| 自有监听 | 默认 `127.0.0.1:3445`；LAN 模式必须绑**具体地址**（不能 0.0.0.0）并把该 authority 写进 `connection.trustedHosts` |
| 状态目录 | `<dshHome>/ios-access/`（`devices/<deviceId>.json`、`pairing.json`、`settings.json`） |
| 上游 DSH | `http://127.0.0.1:<dshWebPort>`（同进程内由 `ctx.webServer` 提供，代理用回环） |
| 实例标识 | `instanceId = sha256(stateDir)`，前 16 hex |
| 客户端 bundle id | `dev.dshios.client`（自签可被改） |
| URL scheme | `dshios://` |

**不拥有**：`/api/mobile-access`（dsh-mobile）、`/dsh-go`（dsh-go-bridge）、`/api/remote.mux` 的注册权（那是 DSH 自己的 upgrade 路由，我们只**代理**它）。

---

## 1. 管理面（DSH webserver 路由，回环/浏览器可访问）

所有响应 `content-type: application/json`；错误体 `{"error":"<CODE>","message":"..."}`。

### `POST /api/ios-access/pairing/open`
body `{ "ttlMs"?: number }`（默认 120000，范围 10_000–600_000）
→ `200 { "instanceId", "token", "expiresAt", "pairUrl", "qrSvg", "origin" }`
- `token`：32 随机字节 base64url（43 字符），一次性，只存 sha256。
- `pairUrl`：`dshios://pair?o=<b64url(origin)>&i=<instanceId>&k=dsh1.<instanceId>.<token>`（`o` 为 base64url，避免二次编码）。
- `qrSvg`：直接可渲染的 `<svg>` 文本（服务端用内联实现，不引第三方 QR 库）。
- 权限：仅当请求 peer 是回环 owner；否则 403 `NOT_LOOPBACK`。

### `GET /api/ios-access/devices`
→ `200 { "count", "devices": [{ "id","label","platform","clientVersion","createdAt","expiresAt","lastSeenAt","revokedAt"?,"address"? }] }`
- **无上限**；`count` 是真实值，永远不截断。

### `POST /api/ios-access/devices/revoke` → `{ "deviceId" }` → `200 { "ok": true }`
### `POST /api/ios-access/devices/reset` → `{ "confirm": true }` → `200 { "ok": true, "removed": n }`
### `GET /api/ios-access/health` → `{ "ok", "version", "protocol", "instanceId", "devices", "sessions", "listen" }`

---

## 2. 自有监听上的客户端 API（原生 App 用，Bearer 鉴权）

### `GET /ios/health`（免鉴权）
→ `{ "ok": true, "protocol": "1", "instanceId", "name", "version" }`

### `POST /ios/auth/pair`
body `{ "token", "label", "platform":"ios", "clientVersion" }`
→ `200 { "protocol":"1", "instanceId", "deviceId", "deviceToken", "deviceExpiresAt", "sessionToken", "sessionExpiresAt" }`
错误：`403 PAIRING_CLOSED` / `403 PAIRING_INVALID` / `429 RATE_LIMITED`（8 次/分钟/来源）/**永不** `DEVICE_LIMIT`。
- `deviceId`：16 随机字节 hex；`deviceToken`：32 随机字节 base64url，落盘只存 sha256；`sessionToken`：进程内，会话 8h。

### `POST /ios/auth/renew` → `{ "deviceToken" }` → `200 { "sessionToken","sessionExpiresAt","deviceExpiresAt" }`
### `POST /ios/auth/probe` → `{ "deviceToken" }` → `200 { "ok":true,"instanceId","deviceId","deviceExpiresAt" }`
### `POST /ios/auth/logout`（Bearer）→ `{ "ok": true }`（吊销本设备并结束会话）

### 其余所有路径 → **反向代理**
- 必须带 `Authorization: Bearer <sessionToken>` 与 `X-Device-Id: <deviceId>`，否则 `401 UNAUTHENTICATED`。
- 代理前：剥掉 `Authorization`/`X-Device-Id`，换成插件为 DSH 持有的 owner 身份（见 §3 鉴权通路），`Host` 保持 DSH 自身的 authority。
- **允许的 WS 升级**：`/api/remote.mux`（其余 upgrade 一律 `403 UPGRADE_NOT_ALLOWED`）。
- 透传 `Content-Type`、`Accept`、`Range`；限制 body（默认 160 MiB）、超时（默认 120 s）、WS 帧不重编码。
- 设备 `lastSeenAt` 在每次代理请求上刷新（节流到 10 s 一次）。

---

## 3. 上游 DSH 的通路（插件 → DSH 自身）

- **单次调用**：`POST /api/<namespace>/<method>`，JSON 信封见 §4。
- **流**：`WS /api/remote.mux`，帧协议见 §5。
- **鉴权**：复用 `packages/host/authentication-token` 的 external-client 通路 —— 插件在回环上 `GET /connect?token=<launchToken>&interactions=answer`，拿到签名 Cookie 与 mux 目标，用该 Cookie 代理；Cookie 失效时按同一 token 重新换取。**不要**自建 peer，除非该通路被移除。
- 若 DSH 版本不提供 `/connect`：退化为在 `ctx.connection.authentication` 注册 provider + `webserver/authorize` bail 监听自建 owner peer（见研究记录）。

---

## 4. 单次调用（unary）—— 只走 HTTP

**实测结论：unary 方法不能用 mux 打开**（会得到 `gateway/signature-invalid: unary Remote methods cannot be opened through the stream carrier`）。mux 只承载流。

```
POST /api/<namespace>/<method>
{ "type":"client-request", "rpcId":"<uuid>", "method":"<ns>/<method>", "payload": { "args": { … } } }
```
响应（HTTP 200）：
```json
{ "type":"server-response", "rpcId":"<uuid>", "result": { "ok": true, "value": <value> } }
{ "type":"server-response", "rpcId":"<uuid>", "result": { "ok": false, "error": { "code":"…", "message":"…", "details": { … } } } }
```

- **`args` 必须逐字匹配该方法的描述符**，否则 `result.ok=false` + `gateway/arguments-invalid`（`details.endpoint` 指出端点）。
  例：`session/list` → `{"_request":{}}`；`models/catalog`、`settings/describe`、`llm/listProviders` → `{}`；
  其余 `session/*` → `{"request":{…}}`。方法签名在 DSH 安装目录 `packages/api/*/lib/typert.remote-client.d.ts`。
- **未知方法/路径 → HTTP 404**（不是 ok:false 信封）。客户端据此判定 `endpoint_unavailable`。
- `session/page` 与 `session/follow` 的 `address` 是标签联合：`{"kind":"session","sessionId":"…"}`，不是裸字符串。
- `session/uploadFileBinary`：`Content-Type: application/octet-stream`，`mediaType` 走 query。

实测返回形状：
- `session/list` → `{"items":[{sessionId, updatedAt(ms), agentAvailable, formatStatus, running, blank, parentSessionId…}]}`，标题在 `projections.values.title`。
- `models/catalog` → `{"default":{provider,model,reasoningEffort}, "routableProviders":[…], "groups":…, "failures":…}`。

`$events/result` 也是 unary：
```json
{"args": { "clientId":"<当前代>", "eventId":"e1",
           "outcome": {"kind":"next"} | {"kind":"result","value":…} |
                      {"kind":"rejected","error":{"name","message","code"?}} }}
```

## 5. 流 —— 只走 `WS /api/remote.mux`

客户端 → 宿主：
```json
{"type":"open","streamId":"s","endpoint":"<ns>/<method>","payload":{"args":{…}}}
{"type":"item","streamId":"s","value":…}
{"type":"end","streamId":"s"}
{"type":"cancel","streamId":"s"}
```
宿主 → 客户端：
```json
{"type":"item","streamId":"s","value":…}
{"type":"end","streamId":"s"}
{"type":"error","streamId":"s","error":{"code","message","details":{}}}
```
注意字段名是 **`endpoint`**（不是 `method`），载荷在 **`payload`**，下行内容在 **`value`**（不是 `item`）。

### `$events`
`open` 的 `payload` 为 `{"args":{}}`，`endpoint` 为 `$events`。首个 `item.value`：
```json
{"type":"ready","clientId":"<cid>","host":{"home":"/…"}}
```
后续 `value`：
```json
{"type":"emit","event":"<事件名>","args":[…]}          // event 是字符串 + args 数组
{"type":"waterfall","event":"…","eventId":"…","agentId":"…","request":{…}}
{"type":"cancel","eventId":"…"}
```
- 每条连接换代后重开 `$events`；**不跨 socket 重放**；未决 waterfall 用同一 `eventId` 重投。
- 作答走 §4 的 unary `$events/result`（键是 `outcome`），带**当前代** `clientId`；已结算也返回 ok，收到 "identifies no active event stream" 重试 2 次。
- 任一客户端作答都会广播 `cancel`，其它端的卡片必须消失。

### `workspace/follow`（会话分组）

`open` 的 `endpoint` 为 `workspace/follow`，`payload` 为 `{"args":{}}`（该方法没有请求参数）。首帧是 baseline，之后是增量；**每代都要重开**，与 `$events` 同一规则。

```json
{"type":"baseline","value":{
   "items":[{"workspaceId":"…","path":"/…","title":"…","sessionIds":["…"],
             "createdAt":"ISO","updatedAt":"ISO"}],
   "archivedSessionIds":["…"],"pinnedSessionIds":["…"]}}
{"type":"upsert","workspace":{…}}
{"type":"remove","workspaceId":"…"}
{"type":"order","workspaceIds":["…"]}
{"type":"archived","archivedSessionIds":["…"]}
{"type":"pinned","pinnedSessionIds":["…"]}
{"type":"replace","value":{baseline 形状}}
```

要点（均为实测，2026-12）：

- `session/list` 的行**没有** `archived` 字段，也没有 `workspaceId`：归档集合与工作区归属只存在于这条流里。
- 用 `session/create` 的 `workspaceId` 建的会话会被**追加**进该工作区的 `sessionIds`；用 `cwd` 建的会话不属于任何工作区（落进未分组）。
- `workspace/pinSession`/`unpinSession` 返回完整 `pinnedSessionIds`；`archiveSession` 返回完整 `archivedSessionIds`，并且归档会**顺带清除置顶**。归档正在运行的会话会被拒（`workspace/session-active`），除非请求带 `stopActivity: true`。
- 排序与桌面端 `packages/client/ui-workspace/src/client/tree.ts` 一致：分组顺序 = Host 的工作区顺序，未分组置末；组内顺序 = **空白会话占位 → 置顶行（保持相对顺序）→ 其余按 Host 的 `sessionIds` 顺序**；未分组桶先按 `updatedAt` 倒序再套同样的分区；归档行保留原位置（灰显），`includeArchived=false` 时整行隐藏。

## 6. Swift 侧冻结接口（`ios/DshIOS/Core/`）

```swift
// 主机与令牌
struct HostRef: Codable, Hashable { let kind: Kind; let id: String; let name: String?
  enum Kind: String, Codable { case manual, paired } }
struct HostCredential: Codable { let origin: URL; let instanceId: String; let deviceId: String
  let deviceToken: String; let label: String }            // 存 Keychain（service: dev.dshios.host.<origin>）

// 传输
protocol RpcTransport: AnyObject {
  func call<T: Decodable>(_ method: String, _ args: [String: JSONValue]) async throws -> T
  func openStream(method: String, args: [String: JSONValue]) -> AsyncThrowingStream<JSONValue, Error>
  func connect() async throws          // 建 WS + 开 $events，ready 后返回
  var events: AsyncStream<HostEvent> { get }
  func disconnect()
}
enum HostEvent { case ready(clientId: String), emit(JSONValue), approval(ApprovalRequest),
                 question(QuestionRequest), cancelled(eventId: String), lost(Error) }

// 会话与对话
@MainActor protocol ChatModel: ObservableObject {
  var sessions: [SessionSummary] { get }; var items: [ChatItem] { get }
  var pendingApprovals: [ApprovalRequest] { get }; var pendingQuestions: [QuestionRequest] { get }
  func load(sessionId: String) async throws; func send(text: String) async throws
  func stop() async; func answer(_ a: ApprovalDecision) async
}
```

- 所有网络错误统一 `DshError(code:retryable:message:)`；**401 触发静默 renew 一次**，403/`PEER_IDENTITY_MISMATCH` 类升级为"重新配对"。
- `JSONValue` 自定义 Codable 枚举（不要用 Any）。
- UI 只依赖 `ChatModel` / `HostStore` 协议，不直接碰 `URLSession`。

---

## 7. 代码风格（双方共同）

- 插件：**纯 ESM JavaScript**，无构建步骤，无运行时依赖（QR 自实现）；`node --test` 单测放 `plugin/test/`。
- 客户端：SwiftUI，iOS 16+，无第三方依赖（SPM 空）；`DshIOS/Core` 不 import SwiftUI。
- 所有"上限"必须在代码里**显式可关**（`maxDevices: null` 语义），不得出现隐式常量。

---

## 8. 主机可达性（Windows / Linux / Docker / 群晖 / fnOS 一视同仁）

插件跑在 DSH 进程里，所以**宿主是 Windows、Linux、Docker、群晖、fnOS、NAS 都不需要任何平台特化代码**——差异只在"手机怎么找到这台机器"。统一抽象为 **listen profile**：

| 项 | 约定 |
|---|---|
| 候选地址 | 启动时枚举所有非回环 IPv4/IPv6，并识别 tailscale(`100.x`)、zerotier(`10.147.x`)、zeroconf `.local`、以及容器内地址；用户从列表选一个绑哪个 |
| 多地址 | 一次选择可勾选**多个**地址，每个地址一个监听器（共用 `listenPort`），所以同一台机器可以同时被局域网里的手机和 tailnet 里的手机连上。`POST /network/select` 用 `bindAddresses: string[]` 表达；单个 `bindAddress` 仍然接受（等价于长度 1） |
| 明文边界 | 明文监听**只允许私有地址**（回环、RFC 1918、link-local、CGNAT `100.64/10`、IPv6 ULA/link-local）；公网地址仍然强制 `tls.mode: "provided"`。理由是家用 NAS 通常没有证书，而 iOS 客户端用 `NSAllowsLocalNetworking` 只对本地网络放开明文，公网 origin 依旧必须 https |
| trustedHosts | 选定的每个 address/origin 都写进 `connection.trustedHosts`；`webServer.host` 绑**具体字面量**（拒绝 0.0.0.0 通配与 `*`） |
| 发现 | 若平台提供 mDNS，则发布 `_dships._tcp` 服务（Linux=Avahi/dbus，macOS=Bonjour，Windows=Bonjour（iTunes）自带，NAS=Avahi 套件）；客户端用 `NWBrowser`/Bonjour 扫到即可免输 IP。**没有 mDNS 时**退回手动输入与 QR 里的地址 |
| 公网 | 不自建隧道服务。用户自备：Caddy/nginx 反代 + 受信 TLS 证书，或 tailscale/zerotier overlay；此时 QR 携带的是**公网 origin**而不是 LAN IP。v1 不做 cloudflared/cpolar/frp 托管 |
| 配对码 | QR 之外保留 6 位配对码（手输，跨网可用），码内只含 origin + 一次性 token |
| 代理 | 代理对上游 origin 与对外 origin 解耦：插件永远以回环访问同进程 DSH，手机到插件的链路才是用户选的 profile |
