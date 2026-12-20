# BiliMusic · KaiOS 适配版

BiliMusic 的 KaiOS 客户端：同一份共享 UI / 业务核心，按目标系统构建两套平台适配层。

| target | 覆盖系统 | Gecko | 产物 |
| --- | --- | --- | --- |
| `k25` | KaiOS 2.5（含 2.5.x 功能机） | Firefox 48 / Gecko 48 | `dist/k25/bilimusic-2.5.zip`（根目录 `manifest.webapp`） |
| `k3x` | KaiOS 3.0 / 4.0 | Firefox 84+ / Gecko 84+ | `dist/k3x/bilimusic-3.x.zip`（根目录 `manifest.webmanifest` + `sw.js`，同时保留 `dist/k3x/` 静态目录） |

> KaiOS 3.0 与 4.0 的 Web API、manifest 与权限机制官方保持一致（Gecko 84 → 123），因此 3.x / 4.0 共用 `k3x` 产物。
> 本目录与 Flutter 主端、`vela/`、`extension/` 并列，不共享包管理；只参考其 B 站协议实现（WBI、TV 扫码登录、取流、收藏夹解析）。

## 功能范围

已实现：

- 官方推荐流（`rcmd`）与综合热门兜底，支持翻页；
- 搜索：关键词 / BV / AV 号直查，搜索结果解析与翻页；
- 播放：队列、上一首 / 下一首、暂停、±10s、队列跳转、本地收藏、最近播放历史；
- 音质三档：192K / 132K / 64K（未登录时自动按接口返回档位回退）；
- 音频后台播放（`content` 音频通道）、系统音量 HUD / 实体音量键绑定（能力可用时）、应用内音量回退；
- TV 端扫码登录（`passport-tv-login` + APP 签名），登录态 / Cookie 落本机，退出登录；
- B 站收藏夹只读浏览：创建的全部收藏夹 → 分页内容 → 播放全部 / 单曲点播；
- 本地收藏 / 最近播放 / 队列 / 设置持久化；
- 远程封面 / 头像经带请求头的平台 HTTP 拉取为 Blob 并缓存；
- 设置页：账号、音质、音量、屏幕常亮（能力可用时）、设备信息、关于、项目主页；
- 应用图标、启动失败兜底、Toast、240×320 D-pad / 数字键 / 软键交互。

明确不在本次适配范围：

- AutoMix、音效链 / 均衡器、音频输出设备切换；
- 局域网同步（LAN Sync）、收藏同步复杂合并；
- 应用内更新（KaiOS 使用商店 / 系统安装机制）；
- 重度动画 / 大体积前端框架。

## 目录结构

```text
kaios/
├── src/
│   ├── main.js                 # 入口：启动 UI；构建时从 @platform 注入平台实现
│   ├── ui/                     # 共享界面：页面、组件、CSS；不出现任何 moz*/b2g 调用
│   │   ├── index.html
│   │   ├── styles.css          # 按 Firefox 48 兼容子集编写，PostCSS + autoprefixer 处理
│   │   ├── app.js              # 外壳、软键、焦点、迷你播放条、浮层、全局按键
│   │   ├── dom.js / focus.js
│   │   ├── components/trackList.js
│   │   └── views/{home,search,library,settings,player,login}.js
│   ├── core/                   # 共享业务核心（纯 JS / 可离线单测）
│   │   ├── config.js           # API、权限/音质常量、存储 key
│   │   ├── http.js / request.js / wbi.js / errors.js
│   │   ├── crypto.js / av_bv.js / cdn.js / qr_encode.js / qr_tables.js
│   │   ├── bili_api.js         # nav / search / rcmd / popular / playurl / fav / TV login
│   │   ├── auth.js / session.js / library.js / settings.js / storage.js
│   │   ├── player.js           # 队列、MediaSource 分片流、整段下载回退
│   │   ├── covers.js / tracks.js / search.js / feed.js / fav_local.js / history.js / format.js
│   ├── platform/
│   │   ├── index.d.ts          # 平台能力接口契约（所有运行时导出）
│   │   ├── k25/                # KaiOS 2.5 实现（Gecko 48）
│   │   │   ├── index.js
│   │   │   ├── activity.js     # MozActivity
│   │   │   ├── audio.js        # mozAudioChannelManager / navigator.volumeManager
│   │   │   ├── http.js         # System XHR（mozSystem）
│   │   │   ├── system.js       # mozSettings / mozContacts / mozPower / mozAlarms / DeviceStorage / getFeature
│   │   │   ├── notifications.js
│   │   │   ├── messages.js     # navigator.mozSetMessageHandler
│   │   │   └── storage.js      # localStorage + 内存回退
│   │   └── k3x/                # KaiOS 3.0 / 4.0 实现（Gecko 84+）
│   │       ├── index.js
│   │       ├── activity.js     # WebActivity
│   │       ├── audio.js        # navigator.b2g.audioChannelManager + daemon 音量服务
│   │       ├── http.js         # System XHR 优先 → fetch(credentials:include) 回退
│   │       ├── system.js       # b2g.alarmManager / b2g.getDeviceStorage / daemon 服务
│   │       ├── daemon.js       # API daemon 脚本加载 + websocket session + 服务缓存
│   │       ├── notifications.js
│   │       ├── messages.js     # ServiceWorker 系统消息桥接
│   │       ├── sw.js           # 3.x Service Worker（systemmessage 转发等）
│   │       └── storage.js
├── build/
│   ├── build.mjs               # esbuild 打包 + CSS 处理 + 校验 + 打包
│   ├── manifest.k25.js         # 生成 manifest.webapp
│   ├── manifest.k3x.js         # 生成 manifest.webmanifest（含 b2g_features）
│   └── manifest.helpers.js
├── scripts/
│   ├── verify.mjs              # 离线自检（Node，无网络/无真机）
│   ├── test-loader.mjs         # 把 @platform 映射到真实平台实现的测试 loader
│   └── fixtures/qr_matrices.json
├── assets/icons/               # 56 / 112 / 128 / 256 PNG 图标
├── package.json
└── package-lock.json
```

## 平台注入与契约

共享 UI/core 只从 `@platform` 导入能力，构建时把 `@platform` 解析到对应 target 的实现：

```js
// 共享层唯一写法
import { openUrl, audioChannel, http, appStorage } from '@platform'
```

```js
// build/build.mjs（节选）
build.onResolve({ filter: /^@platform$/ }, () => ({
  path: path.join(root, 'src', 'platform', target, 'index.js'),
}))
```

`src/platform/index.d.ts` 定义并约束所有运行时导出：

- 活动：`openUrl` / `openActivity` / `configureDevice`
- 音频：`audioChannel`（content 通道、耳机事件、打断监听、系统音量 HUD）
- 系统能力：`settings` / `contacts` / `power` / `alarms` / `deviceStorage` / `deviceCapabilities`
- 通知与消息：`notifications` / `systemMessages`
- 传输与存储：`http`（`request` / `describe`）、`appStorage`
- 目标信息：`platformTarget` / `platformName`

## 构建与产物

依赖：Node.js >= 20（CI 使用 Node 20）。

```bash
cd kaios
npm ci                 # 或 npm install

npm run build          # 依次构建 k25 与 k3x
npm run build:k25      # 也可用 KAIOS_TARGET=k25 npm run build
npm run build:k3x
npm run verify         # 离线自检（680 项断言）
```

构建脚本行为：

- **JS**：esbuild 单文件 IIFE（`format: 'iife'`，禁止动态 `import()` 分包）；
  - `k25`：先对 `src/` 逐文件过 Babel `preset-env`（`targets: { firefox: 48 }`、`useBuiltIns: 'usage'`、按需注入本机 `core-js`），再交给 esbuild；target `firefox48`；
  - `k3x`：不跑 Babel，esbuild target `firefox84`。
- **CSS**：PostCSS + autoprefixer（`k25` 用 `Firefox 48`，`k3x` 用 `Firefox 84`）后 esbuild 压缩。
- **校验**：
  - `k25/app.js` 用 acorn 按 ES2015 script 模式解析，禁止残留顶层 import/export 与动态 import；
  - `k25/app.css` 扫描 Grid / flex gap / `aspect-ratio` / `:is()` / `:where()` / `clamp()` / `min()` / `max()` / `backdrop-filter` / `inset:` 等 Gecko 48 不支持特性；
  - `k25` zip 校验根目录 `manifest.webapp`、`launch_path`、图标与条目白名单；`k3x` 先校验 `manifest.webmanifest`、图标、`sw.js` 逐字复制且无 k25 残留，再打 zip 并校验包内条目。
- **产物**：
  - `dist/k25/bilimusic-2.5.zip`，同时保留解包目录方便本地预览；
  - `dist/k3x/bilimusic-3.x.zip`，同时保留 `dist/k3x/` 解包目录方便部署 / 调试。

## 兼容性设计

### KaiOS 2.5 / Firefox 48

- CSS 不使用 CSS Grid、flex `gap`、`aspect-ratio`、`:is()`、`:where()`、`clamp()`、`min()/max()`、`backdrop-filter`、`inset`；只用 flexbox + margin + CSS 变量等常规布局。`autoprefixer` 按 Firefox 48 跑并压缩。
- JS 由 Babel 按 Firefox 48 降级（async/await → regenerator 内联 helper、对象展开、可选链、空值合并、块级作用域），并按用量注入 core-js。全仓禁止 BigInt：AV→BV 转换用 32 位高低位拆分实现，已用官方/Flutter 实测向量校验。
- 单文件 IIFE，无动态 import 分包；CSS/JS 均由构建期校验兜底。
- 2.5 包体（Babel + core-js 后）约 348 KB（zip 约 195 KB），未引入任何 UI 框架；启动只初始化一个 `<audio>` 与少量模块级状态。

### KaiOS 3.0 / 4.0 / Firefox 84+

- 无 Babel / core-js，esbuild 直接按 `firefox84` 输出（约 116 KB）。
- 使用 `manifest.webmanifest`（W3C Web App Manifest 根字段 + `b2g_features`）、`navigator.b2g.*`、`WebActivity` 与 API daemon。

### 网络与媒体

- 所有请求经 `@platform` 的 `http`：
  - **2.5**：`new XMLHttpRequest({ mozSystem: true })`（`systemXHR` 权限），可设置 `Referer` / `Origin` / `User-Agent` / `Cookie`；
  - **3.x**：优先 System XHR（签名应用同样可用且请求头行为与 2.5 一致）；探测不到 System XHR 时回退 `fetch(credentials: 'include')` 并过滤浏览器禁止的请求头（`Cookie` / `Referer` / `Origin` / `User-Agent` 等）。PWA 模式要直接对接 B 站需自备支持 **TLS 1.2+ 与 CORS** 的服务端 / 反向代理（不随包发布）。
- 认证：TV 端扫码（APP 签名）→ 响应体 `cookie_info.cookies[]` 提取票据 → 本机 `appStorage` 保存 → 出站请求由 `core/http.js` 统一装配 `Cookie` 头；WBI 签名、风控补签重试（`-352` / `-412` / `-799` / HTTP 412 / `v_voucher` 伪成功）全部在 core 层完成。
- 音频：B 站音频 CDN 校验 `Referer` / `UA`（回源时也校验 Cookie），不能直接把 CDN 地址塞给 `<audio src>`：
  - DASH 音轨（`audio/mp4; codecs="mp4a.40.2"`）在支持 MediaSource 的设备上走 **256 KiB Range 分片 + SourceBuffer 边下边播**，前向缓冲约 25 秒，内存占用低；
  - 设备不支持 MSE / 编码不可用 / 追加失败 / 非 DASH（durl 合流）时回退整段下载为 Blob 后播放；单文件上限 60 MB；Blob 的 MIME 不信任 CDN 响应头（实测音频 m4s 常回 `video/mp4`，Gecko 48 `<audio>` 会直接报 `HTTP "Content-Type" of "video/mp4" is not supported`），统一按音轨重新包装为 `audio/mp4`（或 `audio/flac`）；
  - 取流候选跨音质档拍平：所选音质档优先，其余档按常规档（`dash.audio`）优先、带宽从高到低补齐；每档内 `mcdn` 节点排在 `upos` / `edge` 前（后两类节点经常直接 403，且只在 `mcdn` 位于低音质档时也能兜底）；单轮最多尝试 10 条候选；
  - 切换曲目通过 generation + CancelToken 取消在飞 Range / 下载请求；支持 `deadline` 过期候选剔除与候选切换、强制重新取流一次；
  - `k25` 若检测到 `systemXHR` 未生效（权限缺失 / 非特权安装）会在控制台警告：此时 `Referer` / `Origin` / `Cookie` 等受限请求头会被 Gecko 静默丢弃，`upos` 节点将返回 403；
  - 音频元素标记 `mozAudioChannelType = 'content'`，配合 `audio-channel-content` 权限实现后台播放；监听 `mozinterruptbegin/end` 在来电 / 闹钟 / 其他应用抢占时暂停。
- 封面 / 头像同样经带请求头的平台 HTTP 拉取 Blob（最多 3 并发、缓存 60 项、4 MB 上限），失败时显示占位，不向 CDN 直接暴露无 Referer 的 `<img>` 请求。
- 媒体 / 封面 URL 统一升级为 HTTPS，避免 2.5 / 3.x 混合内容与 CDN 行为差异。

### 平台能力映射

| 能力 | k25（Gecko 48） | k3x（Gecko 84+） |
| --- | --- | --- |
| 打开 URL / 系统页面 | `MozActivity('view' / 'configure')` | `WebActivity('view' / 'configure')` |
| 音频通道 / 实体音量键 | `navigator.mozAudioChannelManager` | `navigator.b2g.audioChannelManager` |
| 系统音量 HUD | `navigator.volumeManager.requestUp/Down/Show` | API daemon `AudioVolumeManager`（ws） |
| 设置 | `navigator.mozSettings.createLock()` | API daemon `SettingsManager` |
| 联系人 | `navigator.mozContacts.find()` | API daemon `ContactsManager` |
| 电源 / 常亮 | `navigator.mozPower` + `requestWakeLock('screen')` | `PowermanagerService` + `requestWakeLock`（若存在） |
| 闹钟 | `navigator.mozAlarms` | `navigator.b2g.alarmManager` |
| 存储 | `navigator.getDeviceStorage()` | `navigator.b2g.getDeviceStorage()` |
| 设备能力 | `navigator.getFeature / hasFeature` | `DeviceCapabilityManager` / `b2g.getFeature` / UA 兜底 |
| 通知 | `Notification`（privileged 默认授权） | `Notification`（签名应用允许） |
| 系统消息 | `navigator.mozSetMessageHandler` | Service Worker `systemMessageManager` + `sw.js` 转发 |
| 持久化 | `localStorage`（失败回退内存） | 同左 |

3.x 的 daemon 客户端（`platform/k3x/daemon.js`）按官方 sample 方式从 `http://127.0.0.1/api/v1`（模拟器 `:8081`）注入 `shared/core.js`、`shared/session.js` 与 `<service>/service.js`，通过 `navigator.b2g.externalapi.getToken()`（缺省 `secrettoken`）建立 websocket session；服务获取失败时缓存 30 秒冷却并自动降级，不阻塞 UI。

## 权限声明（由构建脚本分别生成）

### `manifest.webapp`（k25，`type: "privileged"`）

| 权限 | 用途 |
| --- | --- |
| `systemXHR` | 跨域访问 B 站接口与音频 CDN |
| `audio-channel-content` | `content` 音频通道，后台播放与实体音量键 |
| `desktop-notification` | 后台播放时的当前曲目通知 |
| `feature-detection` | 读取内存、键盘等设备能力以适配界面 |
| `device-storage:music`（`readonly`） | 读取音乐存储可用空间 |

### `manifest.webmanifest`（k3x，`b2g_features.type: "privileged"`）

`systemXHR`、`audio-channel-content`、`desktop-notification`、`volumemanager`、`feature-detection`、`device-storage:music`（`readonly`）。

> 不声明 `settings` / `power` / `contacts` 等受限权限：它们仅核心 / 认证应用可用，3.x 侧适配器通过 daemon / 降级路径尽力而为，不因缺少权限导致安装被拒。
> 3.x manifest 刻意不写 `serviceworker` 字段（部分 3.0 固件对 webmanifest 中该字段支持不稳定）；`sw.js` 由构建脚本复制并在运行时按需 `register('/sw.js')`。

## 安装与部署

### KaiOS 2.5

1. `npm run build` 生成 `dist/k25/bilimusic-2.5.zip`（根目录为 `manifest.webapp`）。
2. 提交 KaiStore 2.5，或按设备调试方式侧载（2.5 支持开发者模式 / OmniSD / WebIDE 安装 zip）。
3. 首次使用 `systemXHR` / `device-storage:music` 等权限时按系统提示授权。

### KaiOS 3.0 / 4.0

- **签名应用**：`npm run build` 生成 `dist/k3x/bilimusic-3.x.zip`（根目录包含 `manifest.webmanifest`、`index.html`、`app.js`、`app.css`、`sw.js`、`icons/`），提交 KaiStore 或解压 `dist/k3x/` 使用。签名应用拥有 `systemXHR` 等权限，可直接对接 B 站接口与 CDN。
- **PWA**：把 `dist/k3x/` 部署到 HTTPS 站点（TLS 1.2+、可用 CORS 反向代理），manifest 的 `start_url` / `scope` 已为根路径。注意 PWA 无法使用 System XHR，`fetch` 会丢弃 `Referer` / `Cookie` 等禁止请求头，且没有 `volumemanager` / daemon / 后台音频通道权限的完整能力；完整功能请使用签名应用。
- KaiOS 3.x 设备不支持侧载，调试请使用官方模拟器 / 认证构建流程。

## 离线自检

```bash
npm run verify
```

`scripts/verify.mjs` 不联网、不需要设备，覆盖：

1. MD5 / WBI 官方测试向量 / TV APP 签名；
2. 无 BigInt 的 AV→BV（含与 Flutter/extension 对齐的实测向量）；
3. 搜索输入分派、富文本清洗、实体解码、结果解析、CDN `deadline` 与候选；
4. 曲目归一化、本地收藏 / 历史 toggle、推荐 / 热门过滤、格式工具；
5. QR 矩阵逐位对照 Python `qrcode` 夹具（`fixtures/qr_matrices.json`）；
6. 平台契约：k25 / k3x 全部导出、共享 ui/core 不出现 `moz*` / `b2g.*` 调用、Gecko 48 侧禁止 BigInt；
7. k25 平台适配器 mock：Activity / 音频通道 / 通知 / 系统消息 / 设置 / 联系人 / 电源 / 闹钟 / DeviceStorage / getFeature / System XHR（进度、超时、取消、错误）；
8. core 集成（`@platform → k25` + mock XHR）：会话 Cookie、WBI 口令、风控补签、`v_voucher`、HTTP 412、未登录 nav、推荐 / 热门兜底、DASH 选档与回退、`durl` 回退、收藏夹分页过滤、TV 扫码签名、本地曲库 / 设置持久化、5xx 重试边界、取消令牌；
9. k3x 平台适配器 mock：WebActivity、`b2g` 音频 / 闹钟 / 存储 / ServiceWorker 系统消息、daemon settings / contacts / power / capability / AudioVolumeManager、System XHR 与 fetch 回退 / 流式进度 / 超时 / 取消。

## 已知限制

- 不提供应用内更新，升级走 KaiStore / 安装流程；
- B 站收藏夹只读，不提供新建 / 编辑 / 复杂同步合并；
- 未登录可听推荐 / 热门 / 搜索，但收藏夹需 TV 扫码登录；Cookie 过期后需重新扫码（不实现自动续期）；
- MSE 分片播放依赖设备的 MediaSource 与 AAC 解码支持，不支持时会自动回退整段 Blob 下载；MSE 模式下跳转只能跳到已缓冲位置（越界会提示，不会重新解析索引）；
- 3.x 的 daemon 能力（设置 / 联系人 / 电源 / 设备能力 / 音量 HUD）依赖签名应用权限与设备上的 API daemon，缺失时对应功能静默降级（应用内音量回退、信息显示"未知"）；
- 当前 UI 未提供联系人选择、闹钟 / 睡眠定时设置页（平台适配器已具备能力，供后续扩展）；
- `k25` 受 Babel + core-js 影响包体较大（约 348 KB minified），低内存设备首次启动解析时间会略长于 `k3x`。

## 参考与致谢

- `extension/`：WBI / APP 签名、TV 扫码登录状态机、搜索解析、CDN 候选、QR 编码器与 Python 夹具；
- `vela/`：推荐 / 热门解析、设备能力、TV 扫码「已扫码状态不可信」约定；
- [openGiraffes/bilibili_kaios](https://github.com/openGiraffes/bilibili_kaios)：KaiOS 2.5 `systemXHR` 请求头与媒体跨域处理先例；
- [kaiostech/daemon-api-sample](https://github.com/kaiostech/daemon-api-sample) 与 KaiOS 官方文档：3.x API daemon / `b2g` / manifest 结构；
- KaiOS.dev：设备权限、音频通道、音量管理、Web Activity 与后台运行说明。

## 许可

与主仓库一致，[AGPL-3.0](../LICENSE)；仅供学习交流，不得商用。B 站内容版权归原作者所有。
