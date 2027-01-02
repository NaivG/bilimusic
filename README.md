<div align="center">
  <img src="./assets/ic_launcher.png" alt="BiliMusic logo" width="120" />

  # BiliMusic

  <p><strong>bili? ビリビリ！</strong></p>
  <p>跨平台的 B 站音乐播放器 · GUI/TUI/Vela/Extension/KaiOS · 漫游发现 · 局域网同步</p>

  <p>
    <a href="https://github.com/NaivG/bilimusic/releases"><img src="https://img.shields.io/github/v/release/NaivG/bilimusic?label=release&sort=semver" alt="Latest release"></a>
    <a href="https://github.com/NaivG/bilimusic/stargazers"><img src="https://img.shields.io/github/stars/NaivG/bilimusic?style=flat" alt="Stars"></a>
    <a href="https://github.com/NaivG/bilimusic/network/members"><img src="https://img.shields.io/github/forks/NaivG/bilimusic?style=flat" alt="Forks"></a>
    <a href="https://github.com/NaivG/bilimusic/issues"><img src="https://img.shields.io/github/issues/NaivG/bilimusic" alt="Issues"></a>
    <a href="https://github.com/NaivG/bilimusic/discussions"><img src="https://img.shields.io/github/discussions/NaivG/bilimusic?label=discussions&logo=github&logoColor=white" alt="Discussions"></a>
    <a href="LICENSE"><img src="https://img.shields.io/badge/license-AGPL--3.0-blue" alt="License"></a>
    <a href="https://flutter.dev/"><img src="https://img.shields.io/badge/Flutter-3.x-02569B?logo=flutter&logoColor=white" alt="Flutter"></a>
    <a href="https://riverpod.dev/"><img src="https://img.shields.io/badge/Riverpod-3.x-3D5AFE?logo=data:image/svg+xml;base64,PHN2ZyB4bWxucz0iaHR0cDovL3d3dy53My5vcmcvMjAwMC9zdmciIHZpZXdCb3g9IjAgMCAxMDAgMTAwIj48Y2lyY2xlIGN4PSI1MCIgY3k9IjUwIiByPSI0NSIgZmlsbD0ibm9uZSIgc3Ryb2tlPSJ3aGl0ZSIgc3Ryb2tlLXdpZHRoPSI4Ii8+PC9zdmc+" alt="Riverpod"></a>
    <a href="https://github.com/RichardLitt/standard-readme"><img src="https://img.shields.io/badge/readme%20style-standard-brightgreen.svg?style=badge" alt="standard-readme"></a>
  </p>

  <a href="https://trendshift.io/repositories/319657?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-319657" target="_blank" rel="noopener noreferrer"><img src="https://trendshift.io/api/badge/trendshift/repositories/319657/daily?language=Dart" alt="NaivG%2Fbilimusic | Trendshift" width="250" height="55"/></a>
</div>


BiliMusic 是一个用 Flutter 写的 B 站音乐播放器，一套代码覆盖 Windows、Linux、Android 和 HarmonyOS，macOS 和 iOS 是实验性支持，另外还有小米 Vela 手表端、Chrome 扩展和 KaiOS 适配版。
它只做播放器该做的事：搜索、整理、连续播放、跨设备同步。

<div align="center">
  <sub>如果这个项目对你有帮助，欢迎 ⭐ Star 支持一下！</sub>
</div>

---

## 目录

- [声明](#声明)
- [背景](#背景)
- [平台支持](#平台支持)
- [安装](#安装)
  - [直接安装](#直接安装)
  - [从源码运行](#从源码运行)
  - [构建发布版本](#构建发布版本)
  - [终端客户端（TUI）](#终端客户端tui)
  - [小米 Vela 手表端](#小米-vela-手表端)
  - [Chrome Extension](#chrome-extension)
  - [KaiOS 2.5 / 3.0 / 4.0](#kaios-25--30--40)
- [核心特性](#核心特性)
  - [发现与推荐](#发现与推荐)
  - [播放与音效](#播放与音效)
  - [曲库与多端](#曲库与多端)
- [界面预览](#界面预览)
- [技术架构](#技术架构)
- [主要依赖](#主要依赖)
- [开发命令](#开发命令)
- [路线图](#路线图)
- [社区与讨论](#社区与讨论)
- [如何贡献](#如何贡献)
- [维护者](#维护者)
- [致谢](#致谢)
- [许可证](#许可证)
- [Star History](#star-history)

---

## 声明

> [!IMPORTANT]
> BiliMusic 仅供学习交流使用，不得用于**任何**商业用途。所有数据和文档都来自网络公开资源，本项目不做任何逆向、修改、破解、代用户向服务器发送请求的行为。
>
> 所有操作均由用户本人发起，BiliMusic 只提供音频播放能力，不提供任何视听内容。音乐和视频的版权归原作者所有，请尊重版权、合理使用。

详见[声明](DISCLARMER.md)

---

## 背景

主流 B 站客户端是完整的视频平台，对「只想听声音」这件事并不友好：后台播放受限，歌单能力弱，跨设备体验也割裂。BiliMusic 把 B 站当成音乐内容源，只围绕听歌来做。

> 作者本人也是重度听歌用户，开发时会在意使用体验，新功能上线前会反复打磨<s>（其实是听了半天）</s>，这块不用太担心。

---

## 平台支持

| 平台 | 状态 | 备注 |
| --- | --- | --- |
| **Windows** 10+ | ✅ 稳定 | 解压即用，`x64` 或 `arm64` 架构 |
| **Linux** | ✅ 稳定 | Ubuntu 20.04+ 或主流发行版，`x64` 或 `arm64` 架构；需要[安装依赖](#直接安装) |
| **Android** 10+ | ✅ 稳定 | 按设备架构选择 APK（`arm64-v8a` / `armeabi-v7a` / `x86_64`），或全平台 AAB；最低 Android 7.0(API 24，可能缺失原生功能)；支持桌面小组件与 [SuperLyric](https://github.com/HChenX/SuperLyric) 歌词推送 |
| **macOS 12+, with Metal Support** | ⚠️ 实验性 | CI 产出 ad-hoc 签名的未公证 `.app`，也可从源码构建 |
| **iOS 15+** | ⚠️ 实验性 | CI 产出无签名 `.ipa`，也可从源码构建 |
| **Web** | ⏸️ 暂停支持 | **1.9.2 为支持 Web 的最新版本**，解压后部署到 Web 服务器，需配置 CORS |
| **Xiaomi Vela** | ✅ 稳定 | 小米、红米手表系列（API 2+），下载 `.rpk` 安装，详见[小米 Vela 手表端](#小米-vela-手表端) |
| **Chrome Extension** | ✅ 稳定 | 浏览器内播放，还没打包，需要手动安装，详见[Chrome Extension](#chrome-extension) |
| **KaiOS** | 🧪 Beta | 支持 2.5 / 3.x~4.x，可能存在未知 Bug；独立 `kaios/` 工程，详见 [`kaios/README.md`](kaios/README.md) |
| **HarmonyOS / OpenHarmony** 5.0+ | ✅ 稳定 | `x86_64` 或 `arm64` 架构；未上架，需要使用`hdc`工具侧载至设备 |

应用内更新支持 Android、Windows、Linux；macOS 会跳转到 Releases 页面手动下载。

---

## 安装

### 直接安装

前往 [Releases](https://github.com/NaivG/bilimusic/releases) 下载对应平台的最新版本，解压运行即可。

- Android / Windows / Linux：启动时自动检查更新。
- macOS：需手动重新下载。

Linux 如果看不到托盘请自行 tray_manager 依赖（一般桌面端运行时都能满足）：

```bash
sudo apt install libgtk-3-dev libx11-dev libxi-dev
```

> libmpv 不再需要预装：播放引擎 mpv_audio_kit 会在构建期自动下载 libmpv 并随产物打包。

### 从源码运行

环境要求：Flutter 3.x · Dart SDK ^3.13.0

```bash
git clone https://github.com/NaivG/bilimusic.git
cd bilimusic
flutter pub get
flutter run               # 默认设备
flutter run -d <device-id> # 指定设备
```

> 首次 `flutter pub get` 报 `git-lfs ... Authorization error`：上游 `permission_handler_ohos` 把示例目录里那个 10MB 的 `icudtl.dat` 放在 gitcode 的 Git LFS 上，匿名拉取会被拒。pub 只要源码树，需要跳过 smudge（PowerShell：`$env:GIT_LFS_SKIP_SMUDGE='1'; flutter pub get`）。

### 构建发布版本

```bash
flutter build windows
flutter build linux
flutter build apk
flutter build macos
flutter build ios
```

### 终端客户端（TUI）

仓库里附带一个实验性终端客户端，和 App 共用登录状态（目前基于 Windows 下的 libmpv）：

```bash
dart run bin/bilimusic_tui.dart            # 交互式 TUI
dart run bin/bilimusic_tui.dart --probe    # 网络与解码分层自检
dart run bin/bilimusic_tui.dart --smoke    # 无终端驱动完整循环
dart run bin/bilimusic_tui.dart --preview  # 静态设计预览（假数据，无网络无声）
```

### 小米 Vela 手表端

`vela/` 是给小米 Vela 手表写的 JS 快应用，和 Flutter 主项目并列，不共享代码也不共享包管理。它走 `npm`，不跑 `flutter pub`：

```bash
cd vela
npm install                       # 首次安装依赖（仅需一次）
npm run verify                    # 离线自检（纯 Node，无设备/模拟器）
npm run start                     # AIoT-IDE 调试启动（aiot server --watch）
npm run build                     # 构建 RPK（aiot build）
```

> 设计目标、适配机型、安装教程、目录结构，见 [`vela/README.md`](vela/README.md)。

### Chrome Extension

Chrome 扩展端（MV3），同样和主项目不共享代码与包管理，需要 **Chrome 116+**。

还没有打包上架，把仓库拉下来手动装：

1. 拉取远程 UI 资源：

   ```shell
   node extension/scripts/gen_daisyui_subset.mjs        # daisyUI 组件子集
   node extension/scripts/gen_fontawesome_subset.mjs    # FA 图标子集 + woff2
   ```

2. 打开 `chrome://extensions`
3. 右上角打开「开发者模式」
4. 「加载已解压的扩展程序」→ 选择本 `extension/` 目录

详见 [`extension/README.md`](extension/README.md)。

### KaiOS 2.5 / 3.0 / 4.0

`kaios/` 是独立的 npm 工程：共享 UI 与业务核心，按 `KAIOS_TARGET` 注入 `k25`（Firefox 48）或 `k3x`（Firefox 84+ / 覆盖 3.0 与 4.0）平台适配层：

```bash
cd kaios
npm ci
npm run verify
npm run build     # dist/k25/bilimusic-2.5.zip 与 dist/k3x/bilimusic-3.x.zip
```

设计、平台能力映射、权限表与安装/部署说明见 [`kaios/README.md`](kaios/README.md)。

---

## 核心特性

### 发现与推荐

| 功能 | 落地情况 |
| :--- | :--- |
| 🔎 **多类型搜索** | ✅ 已实现，关键词 / `BV` / `AV` 号直搜，支持联想词，以及投稿、UP 主、专辑、番剧、话题多类型结果。 |
| 📻 **漫游电台** | ✅ 已实现，纯本地计算，「相似 / 平衡 / 探索」三档风格可调；按标题 3-Gram + SimHash 找相关稿件，再用口味画像补队列。 |
| 🎯 **为你推荐 / 猜你喜欢** | ✅ 已实现，首页双推荐位：官方推荐兜底，猜你喜欢按播放历史与口味画像重排，每天最多刷新一次，画像未就绪时保持接口顺序。 |
| 🏆 **排行榜** | ✅ 已实现，热歌榜 + 音乐区排行 + 推荐流三路数据，结果落盘缓存。 |
| 🧬 **音乐画像** | ✅ 已实现，播放与收藏正信号 → 关键词权重和共现关系图；独立 isolate 计算、24 小时节流，同时驱动推荐与漫游排序。 |
| 👤 **歌手与关注** | ✅ 已实现，UP 主主页、投稿跳转与关注列表查看。 |
| 🤖 **接入LLM智能推荐** | ❌ 暂时不打算实现。 |

### 播放与音效

| 功能 | 落地情况 |
| :--- | :--- |
| ▶️ **基础播放控制** | ✅ 已实现。 |
| 🎵 **播放队列** | ✅ 已实现。 |
| 💎 **多档音质** | ✅ 已实现，DASH 音频按选择取流，界面显示实际生效音质；未解锁的充电专属视频可试看。 |
| 🎛️ **音效与均衡器** | ✅ 已实现，8 段可调频段 EQ + 压缩器 + 交叉回馈 + 立体声增强 + 回声/混响；内置听感预设与 Harman / AutoEq 耳机校准。 |
| 🔊 **音频输出** | ✅ 已实现，输出设备切换、音频延迟、硬件直通（独占模式）与强制 DAC 采样率。 |
| 🔀 **交叉淡入淡出** | ✅ 已实现，A/B 双播放器等功率交叉；可固定时长，也可按曲目时长 3%（1–10 秒）自动推导过渡点。 |
| 🎚️ **智能过渡 / AutoMix** | 🧪 Beta，纯 Dart 本地分析 BPM、调性与曲式，自动选过渡点并渲染 1.5–12 秒分频段 EQ 片段。 |
| 🎤 **动态歌词** | ✅ 已实现，多平台歌词源自动匹配，逐字点亮、辉光与翻译；手动切源按曲目记忆；支持上传本地 `.lrc`、手动搜索候选歌词与偏移调整，自定义歌词独立于自动缓存持久化；Android 支持 SuperLyric 歌词推送。 |
| 💬 **桌面歌词** | ✅ 已实现（Windows / Linux / macOS），原生渲染，置顶悬浮、逐字进度与翻译；可拖动、多显示器位置记忆，锁定后点击穿透。 |
| ⏰ **睡眠定时** | ✅ 已实现。 |
| ⌨️ **全局快捷键** | ✅ 已实现（桌面端），空格播放/暂停，← / → 快退/快进 5 秒；输入框、按钮或菜单聚焦时自动让位。 |
| 📱 **后台播放** | ✅ 已实现。 |
| 🧩 **桌面小组件** | ✅ 已实现（Android）。 |
| 📶 **边下边播** | ✅ 已实现，在线音频走分段流，边下边播；完整曲目自动转正进音乐缓存，分片目录按预算与过期时间清理。 |

### 曲库与多端

| 功能 | 落地情况 |
| :--- | :--- |
| 📚 **歌单管理** | ✅ 已实现。 |
| ⭐ **收藏夹同步** | ✅ 已实现，支持普通收藏夹与视频合集 / UGC 合集导入同步。 |
| 📥 **离线下载** | ✅ 已实现。 |
| 🛰️ **设备互联** | ✅ 已实现，mDNS 发现 + 二维码/配对请求建立信任，同步播放状态与队列，并支持远程控制；基于 op-based CRDT 同步歌单。 |
| 💾 **数据迁移** | ✅ 已实现。 |
| 🎨 **主题换肤** | ✅ 已实现，Lucent / Nocturne / Verdant / Gruvbox / Nord / Solarized 六套主题。 |
| 🖼️ **自定义背景** | ✅ 已实现。 |
| 🏷️ **歌曲信息整理** | ✅ 已实现，AST 解析标题结构，内置规则剥离【MV】【中字】等平台元信息，保留 Hi-Res / 杜比标识；也可自定义正则规则。 |
| 🧾 **关于与开源许可** | ✅ 已实现，关于页展示版本信息、维护者与贡献者、AGPL-3.0 许可证与第三方开源库许可。 |
| 🪟 **小窗与多端布局** | ✅ 已实现。 |
| 🖥️ **全平台客户端** | ✅ Windows / Linux / Android / HarmonyOS 稳定，KaiOS Beta，macOS / iOS 实验性；另有 TUI 终端、小米 Vela 手表与 Chrome 扩展。 |

> [!NOTE]
> 我们不考虑做对接音乐平台的歌曲元数据匹配，介于视频平台的内容差距较大，相对来说性价比过低。

---

## 界面预览

> 默认使用 Lucent 主题展示（无自定义背景）。

<div align="center">
  <img src="./assets/screenshots/home-landscape.png" alt="home-landscape-shots" width="800" />
  <img src="./assets/screenshots/home-portrait.png" alt="home-portrait-shots" width="250" />
  <p><sub>首页 · 推荐与播放历史</sub></p>

  <img src="./assets/screenshots/detail-landscape.png" alt="detail-landscape-shots" width="800" />
  <img src="./assets/screenshots/detail-portrait.png" alt="detail-portrait-shots" width="250" />
  <p><sub>播放页 · 封面、歌词与播放控制</sub></p>

  <img src="./assets/screenshots/playlist-landscape.png" alt="playlist-landscape-shots" width="800" />
  <img src="./assets/screenshots/playlist-portrait.png" alt="playlist-portrait-shots" width="250" />
  <p><sub>歌单 · 本地歌单与 B 站收藏夹</sub></p>
</div>

---

## 技术架构

项目里有五个并列的客户端：Flutter 主端（`lib/`）、终端客户端（`bin/`）、小米 Vela 手表端（`vela/`）、Chrome 扩展（`extension/`）、KaiOS 适配版（`kaios/`）。主端和终端客户端共用同一套纯 Dart 的网络与存储层，OpenHarmony 宿主（`ohos/`）也复用 `lib/`；Vela、扩展与 KaiOS 各自独立，只跟主项目共用 B 站接口协议。

技术选型上，Flutter 一套代码覆盖桌面和移动端，Riverpod 管状态与依赖注入，音频解码交给 mpv_audio_kit（libmpv），局域网同步用 mDNS 发现加 TCP 配对。代码按 UI / 状态 / 编排 / 领域模型 / 基础设施分层，`lib/core/` 保持纯 Dart 以便 TUI 复用；长生命周期服务只在 `lib/app/app_providers.dart` 这一处组合根创建与释放，UI 只消费 Provider。

分层职责、一次播放请求的路径、完整目录结构、启动与退出顺序、网络与存储模型、平台差异与架构约束，见 [ARCHITECTURE.md](ARCHITECTURE.md)。

---

## 主要依赖

| 依赖 | 用途 |
| --- | --- |
| [Flutter](https://flutter.dev/) | 跨平台 UI 框架 |
| [Riverpod](https://riverpod.dev/) | 状态管理与依赖注入 |
| [mpv_audio_kit](https://pub.dev/packages/mpv_audio_kit) · [audio_service](https://pub.dev/packages/audio_service) | 音频播放（libmpv 引擎）+ 后台与系统媒体控制 |
| [SuperLyricApi](https://github.com/HChenX/SuperLyricApi) | Android 原生 Binder 歌词发布 |
| [audio_service_win](https://github.com/NaivG/audio_service_win) · [audio_service_mpris](https://pub.dev/packages/audio_service_mpris) | Windows SMTC + Linux MPRIS 媒体控制 |
| [tray_manager](https://pub.dev/packages/tray_manager) | 桌面系统托盘 |
| [http](https://pub.dev/packages/http) | 统一 HTTP 客户端 |
| [bonsoir](https://pub.dev/packages/bonsoir) | mDNS 局域网设备发现 |
| [sqflite](https://pub.dev/packages/sqflite)（含 ffi 实现） | 本地 SQLite 数据存储 |
| [flutter_lyric](https://pub.dev/packages/flutter_lyric) · [lyrics_now](https://github.com/NaivG/lyrics_now) | 歌词渲染与多平台歌词源检索 |
| [desktop_lyrics](https://github.com/NaivG/desktop_lyrics) | 桌面歌词原生渲染 |
| [home_widget](https://pub.dev/packages/home_widget) | Android 桌面播放器小组件数据桥 |
| [gt3_flutter_plugin](https://pub.dev/packages/gt3_flutter_plugin) | 登录极验验证码 |
| [window_manager](https://pub.dev/packages/window_manager) | 桌面窗口管理 |
| [flutter_app_update](https://github.com/NaivG/flutter_app_update)（fork：修复 iOS SPM）· [permission_handler](https://pub.dev/packages/permission_handler) | Android 应用内更新与通知权限检查 |
| [flutter_cache_manager](https://pub.dev/packages/flutter_cache_manager) | 缓存管理 |
| [shared_preferences](https://pub.dev/packages/shared_preferences) | 跨平台本地存储 |
| [dart_tui](https://pub.dev/packages/dart_tui) | 终端 UI 框架 |

---

## 开发命令

```bash
flutter pub get                       # 安装依赖
dart analyze --no-fatal-warnings     # 静态分析（与 CI 一致）
dart format .                         # 提交前必须执行，避免 CI 产生格式化噪声提交
flutter test                          # 运行测试
flutter run                           # 调试运行
```

> 提交改动前，至少跑一遍 `dart analyze --no-fatal-warnings` 和 `dart format .`，并在目标平台构建验证一次。

---

## 路线图

正在维护/新版本的计划与进度见 [BiliMusic 路线图](https://github.com/NaivG/bilimusic/discussions/29)。

---

## 社区与讨论

日常交流、提问、想法都欢迎来 [GitHub Discussions](https://github.com/NaivG/bilimusic/discussions)：

| 想做的事 | 去哪里 |
| --- | --- |
| 随便聊、展示使用场景 | [General](https://github.com/NaivG/bilimusic/discussions/categories/general) |
| 提出功能建议 | [Ideas](https://github.com/NaivG/bilimusic/discussions/categories/ideas) |
| 参与投票 | [Polls](https://github.com/NaivG/bilimusic/discussions/categories/polls) |
| 提问求助（支持采纳答案） | [Q&A](https://github.com/NaivG/bilimusic/discussions/categories/q-a) |
| 分享自建主题、脚本或玩法 | [Show and tell](https://github.com/NaivG/bilimusic/discussions/categories/show-and-tell) |
| 报可以复现的异常现象 | [Troubleshooting](https://github.com/NaivG/bilimusic/discussions/categories/troubleshooting) |
| 查看版本发布与项目公告 | [Announcements](https://github.com/NaivG/bilimusic/discussions/categories/announcements) |

> [!TIP]
> 已经能稳定复现、确认是缺陷的问题，请直接开 [Issue](https://github.com/NaivG/bilimusic/issues/new/choose)，Issue 模板会引导你补齐平台与版本。发帖前请先搜索，也不要在公开帖子里粘贴 Cookie、账号信息等敏感数据。

---

## 如何贡献

报问题走 [Issue](https://github.com/NaivG/bilimusic/issues)，讨论去 [Discussions](https://github.com/NaivG/bilimusic/discussions)（分类和用法见[社区与讨论](#社区与讨论)），代码改动直接提 Pull Request。提交前请尽量做到：

1. 说明复现环境、平台与具体步骤。
2. 保持改动聚焦，并遵循现有 Flutter / Dart 代码风格。
3. 执行 `dart analyze --no-fatal-warnings` 和相关测试。
4. 不提交 Cookie、账号信息、构建产物或其他敏感数据。

> 完整的开发环境、分支模型、提交规范、测试要求与代码硬性规则，见 [`CONTRIBUTING.md`](CONTRIBUTING.md)。

---

## 维护者

<a href="https://github.com/NaivG/bilimusic/graphs/contributors">
  <img src="https://contrib.rocks/image?repo=NaivG/bilimusic" alt="contributors"/>
</a>

---

## 致谢

- UI 设计灵感：Apple Music, 某云音乐, [ParticleMusic](https://github.com/AfalpHy/ParticleMusic)
- 多平台歌词获取：[lyrics_now](https://github.com/NaivG/lyrics_now)
- 歌词渲染：[coriander_player](https://github.com/Ferry-200/coriander_player), [flutter_lyric](https://pub.dev/packages/flutter_lyric)
- GitHub Actions：[FlutterHub](https://github.com/xmaihh/FlutterHub)
- README 规范：[standard-readme](https://github.com/RichardLitt/standard-readme)
- SnowNLP 文本处理：[SnowNLP](https://github.com/isnowfy/snownlp)
- Apple Music样式参考：[AMLL](https://github.com/Steve-xmh/applemusic-like-lyrics)
- iOS风味组件设计参考：[prism_ui](https://github.com/chen08209/prism_ui)
- 基于 Binder 的歌词模块与API：[SuperLyric](https://github.com/HChenX/SuperLyric)
- KaiOS端实现的部分参考：[bilibili_kaios](https://github.com/openGiraffes/bilibili_kaios)
- AutoMix 原型引擎：详见 [`packages/dart_automix/README.md`](packages/dart_automix/README.md#致谢)）

---

## 许可证

本项目采用 [GNU Affero General Public License v3.0](LICENSE) 许可证。

```text
Copyright (C) 2025-2027 NaivG and contributors.

This program is free software: you can redistribute it and/or modify
it under the terms of the GNU Affero General Public License as published by
the Free Software Foundation, either version 3 of the License, or
(at your option) any later version.

This program is distributed in the hope that it will be useful,
but WITHOUT ANY WARRANTY; without even the implied warranty of
MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
```

> [!WARNING]
> 本项目的图标采用 [CC BY-NC 4.0](https://creativecommons.org/licenses/by-nc/4.0/) 协议。

---

## Star History

[![Star History Chart](https://api.star-history.com/svg?repos=NaivG/bilimusic&type=Date)](https://star-history.com/#NaivG/bilimusic&Date)
