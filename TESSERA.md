# TESSERA.md

This file provides guidance to Tessera when working with code in this repository.

## Repo shape

Five parallel clients share the Bilibili API protocol but **not** code or package management; the OHOS host shares `lib/`:

| Client | Entry | Toolchain |
| --- | --- | --- |
| Flutter app (Windows / Linux / Android stable; macOS / iOS experimental) | `lib/main.dart` | `flutter` / `dart` |
| Terminal client (TUI) | `bin/bilimusic_tui.dart` | pure Dart, reuses `lib/core` |
| Xiaomi Vela watch app | `vela/src/app.ux` | independent `npm` project — never run `flutter pub` in `vela/` |
| Chrome extension (MV3) | `extension/manifest.json` | zero-build JS |
| KaiOS app (`k25` / `k3x`) | `kaios/src/main.js` | independent `npm` project — never run `flutter pub` in `kaios/` |
| OpenHarmony host | `ohos/entry/.../EntryAbility.ets` | shares `lib/`, built via `tool/ohos_build.ps1` |

`packages/` holds path dependencies and vendored forks: the `*_ohos` platform impls, `dart_automix`, whole-package vendored `audio_session` / `file_picker` / `super_native_extensions`, and `bonsoir_windows` (Windows mDNS crash fix). Keep `pubspec.yaml` `dependency_overrides` in sync with these paths.

## Commands

Pre-PR checks, in order:

```bash
dart format .                        # MUST run before committing
dart analyze --no-fatal-warnings     # CI's exact command
flutter test                         # full suite
flutter build windows                # build the platform you touched
```

- **Use `dart analyze --no-fatal-warnings`, not `flutter analyze`.** The repo carries a standing baseline of `info`-level lints (`flutter analyze` exits 1 on them). Don't fix unrelated baseline lints, and don't add new ones.
- **`dart format .` is mandatory.** CI's analyze workflow auto-commits any format diff back onto your branch as `Format code for <sha>`.
- **Run only the affected test dir/file while iterating**: `flutter test test/settings/`, `flutter test test/settings/title_meta_filter_test.dart`. Run full `flutter test` before a PR.
- **Sub-packages need their own `pub get` before `dart analyze`.** Root `flutter pub get` never writes `.dart_tool/package_config.json` for path packages, and `dart analyze` scans `packages/dart_automix`, `packages/super_native_extensions`, and `packages/super_native_extensions/cargokit/build_tool`. Run `flutter pub get` (or `dart pub get`) in those dirs; CI does the same. AutoMix engine tests: `cd packages/dart_automix && dart test`.
- **Per-client checks (mandatory when touching that client):**
  - `cd vela && npm run verify` (and `npm run build` after changing `manifest.json`; hot update does not replace installed declarations)
  - `node extension/scripts/verify.mjs`; run the asset generators first: `node extension/scripts/gen_daisyui_subset.mjs`, `gen_fontawesome_subset.mjs`, `gen_md3_tokens.mjs`
  - `cd kaios && npm run verify && npm run build` (`k25` output must pass Gecko 48 JS/CSS checks)
- **OHOS builds always go through `.\tool\ohos_build.ps1`** (e.g. `-TargetPlatform ohos-arm64 -Release`, `-Format app` for a `.app` bundle instead of the default `.hap`), never bare `flutter build`. It sets `PUB_CACHE` on the project drive and guards `.dart_tool/package_config.json`. Override `FLUTTER_SDK` / `TOOL_HOME` if not at defaults.
- One-off tools: `dart run bin/bilimusic_tui.dart --probe|--smoke|--preview`, `dart run tool/network_smoke.dart`, `dart run tool/db_schema_check.dart [--downgrade]`.

## Environment

- Flutter **3.47.5** (CI pins exactly), Dart SDK `^3.13.0`. Local verification target: `flutter run -d windows` (needs VS Desktop C++ workload).
- First `flutter pub get` may fail with a gitcode Git LFS `Authorization error`. Retry with `$env:GIT_LFS_SKIP_SMUDGE='1'; flutter pub get` (PowerShell) or `GIT_LFS_SKIP_SMUDGE=1 flutter pub get`.
- Linux build deps: `sudo apt install libgtk-3-dev libx11-dev libxi-dev`. Do **not** preinstall libmpv — `mpv_audio_kit` downloads it at build time.
- Never commit cookies, `SESSDATA`, `refresh_token`, account data, device fingerprints, `build/`, or editor-private files. No credentials are needed to build.
- `flutter_riverpod` is pinned at **3.4.3**: 3.5.0 pulls `material_ui` / `cupertino_ui`, which the OHOS Flutter SDK does not handle yet. Don't bump it casually.
- `flutter_app_update` stays on `NaivG/flutter_app_update` ref `fix/spm-package-layout` with SPM enabled (`flutter.config.enable-swift-package-manager: true`); upstream 3.2.4 breaks Xcode's SPM resolver. Reverting to pub.dev means turning SPM off; a few podspec-only plugins still resolve through CocoaPods.

## Architecture rules (review blockers)

1. **`lib/core/` stays pure Dart** — no Flutter imports or plugins; TUI reuses it. Platform capabilities are injected by the host (`NetworkConfig.cookieLoader` / `cookieSaver`).
2. **Composition root is `lib/app/app_providers.dart`.** Long-lived services are created and disposed *only* there (`ref.watch` for deps, `ref.onDispose` for resources). UI consumes providers and never instantiates a Manager/Service. Tests swap deps with `ProviderContainer(overrides: [...])`.
3. **UI state providers live in `lib/features/<feature>/*_providers.dart`** using Riverpod 3.x `Notifier` / `NotifierProvider`; bridge pattern for server-side `ChangeNotifier` / `ValueNotifier` is in `features/playlist/playlist_providers.dart`.
4. **`AnimatedSwitcher.transitionBuilder` must be `switcherFadeTransition`** from `lib/shared/utils/animations.dart`; the default builder trips `Duplicate keys found` when the child key is fixed or null.
5. **Outbound request headers have one assembly point: `NetworkConfig.headersFor(uri)`** (media CDN: `NetworkConfig.mediaHeaders(uri)`). Never hand-write a `Cookie` header or add a path that bypasses it. Only Bilibili/CDN domains are allowed outbound; telemetry or new destinations need explicit review.
6. **Don't "simplify" database placement/migration in `lib/core/storage/`.** Invariants: `AppDatabase.database` is single-flight (`playlistService.initialize()` and `migrateFromPrefsOnce()` race), and a failed relocation must never return a DB-less location. Update `test/storage/` regression tests when touching it.
7. **A version bump is a three-place edit**: `pubspec.yaml` (`version: x.y.z+build`), `assets/version.json` (`version` + new `changelog` entry), `lib/shared/utils/app_version.dart` (`appVersion`); Chrome extension `manifest.json` and `extension/src/ui/player.html` version must also be bumped by hand. Vela `manifest.json` versions and KaiOS `package.json` version are rewritten by release CI — don't hand-edit them.
8. **Never disable lint rules project-wide.** `analysis_options.yaml` keeps `flutter_lints`; use line-level `// ignore:` for rare exceptions.
9. **AutoMix is an opt-in peer of crossfade** (`SettingsManager.setAutomixEnabled` / `setCrossfadeEnabled` serialize writes so they stay mutually exclusive). Every AutoMix failure (analysis, planning, segment render/player) falls back to fixed equal-power crossfade; AutoMix off must leave playback bit-identical to the non-AutoMix path. Runtime in `lib/core/audio/automix/` stays pure Dart; engine is `packages/dart_automix`.
10. **OHOS platform support:** prefer federated `packages/*_ohos` packages (`implements:` + `platforms.ohos:`); vendor a whole package only when upstream has no platform interface, documented in `packages/*/VENDORED.md`. Branch in shared Dart with `Platform.operatingSystem == 'ohos'`, never `TargetPlatform.ohos` / `Platform.isOhos`.
11. **KaiOS:** shared `kaios/src/ui` and `kaios/src/core` get platform capabilities only through `@platform`; no `moz*` / `b2g.*` / WebActivity calls there. `k25` targets Gecko 48: no CSS Grid, flex `gap`, `aspect-ratio`, `:is()` / `:where()`, `clamp()` / `min()` / `max()`, `backdrop-filter`, `inset:`; no `BigInt`. The build validates these.
12. **Vela:** each page is a separate JS VM — cross-page state only via `@system.storage` (`bilimusic_play_state`), and concurrent writes update only their own fields. Background declarations must live in both `manifest.json` top-level `features` and `config.background.features` and actually be used in `app.ux`. Volume only through `@system.volume` (never persisted or written to `audio.volume`).
13. **Private playlist sync is op-based CRDT over authorized private sessions only.** `PlaylistSyncService` talks to `LanSyncService` through the injected `attachTransport` callbacks (no provider cycle); routing must reject non-private / non-`syncing` sessions. The CRDT in `lib/features/playlist_sync/crdt/` stays pure Dart: LWW registers for metadata (Lamport, tie-break replicaId/seq), OR-Set tags for track membership, fractional-index order keys sorted by `(orderKey, trackKey)`. Ops persist in SharedPreferences key `playlist_sync_crdt_v1`, not the DB backup `kv` table. Playlist deletion is not an op — it leaves tracking, so peers see a tracking conflict. Unpairing records revoked peers and only a fresh PIN pairing clears them; pairing credentials are exchanged only after PIN confirmation.

### Gotchas

- **Startup order is a contract** (`lib/main.dart`): never `await` DB open/migration before `runApp`; `playlistService.initialize()` and `migrateFromPrefsOnce()` are deliberately `unawaited`. Full order in `ARCHITECTURE.md`.
- **Quit has one entry point: `AppLifecycleManager.quit()`** — tray → audio + media session → dispose provider container → release close-intercept → close window. Container disposal fires all `ref.onDispose`; don't add per-service exit callbacks.
- **Desktop DB must not follow `Directory.current`.** `sqflite_common_ffi` defaults to a cwd-relative `.dart_tool/sqflite_common_ffi/databases`, silently reading a different empty DB depending on launch method. Use injected `AppDatabase.directoryResolver`.
- **Chrome extension has three contexts:** UI only reads `chrome.storage`, service worker is the only writer, offscreen document is the only audio host; CDN `Referer` is injected by `extension/rules.json` (DNR).
- **Several dependencies are deliberately pinned to `NaivG` forks / path overrides** for platform crashes (`audio_service_win` SMTC, `bonsoir_windows` mDNS exit crash, `cnativeapi` tray menu, vendored forks); don't swap back to pub.dev casually.
- **Custom lyrics are a separate layer from auto cache.** Uploaded `.lrc` or offset-adjusted lyrics (`LyricKind.custom`) live in the `lyrics:custom` index; `clearCache` / `clearAutoLyrics` only drop auto lyrics and candidates, and `LyricsPanelSheet` reads custom first.

## Conventions

- **Comments, commit messages, and docs are in Chinese** — the whole repo uses Chinese prose.
- **Shared UI primitives use the `Bm` prefix** (`BmDialog`, `BmMenuRow`, `BmPressable`, `BmSheet`, `BmField`, `BmTokens`, `BmMotion`, …) in `lib/shared/ui/`, `lib/shared/widgets/`, `lib/shared/motion/`, with `bm_*.dart` filenames. Use `BmTokens` / `BmMotion` tokens rather than hardcoded values.
- **Themes are registered in `lib/shared/theme/theme_registry.dart`** — don't add or change a theme inside a feature.
- **Place code by layer:** shared models → `lib/domain/`; pure testable logic → `logic/` / `core/` / `vela/src/common/` / `kaios/src/core/`, never bound to UI; UI → `lib/features/<feature>/ui/` or `lib/shared/`. Pure shared models must not depend on other layers.
- **Git/PR:** `dev` is the development trunk; all PRs target `dev`, `main` carries releases only. Branch naming `<type>/<short-description>` (`feat/`, `fix/`, `refactor/`, `docs/`, `chore/`). Commits: `<type>(<scope>): <中文描述>` (Conventional Commits; explain *why* in the body). Merge into `dev` with a merge commit; **no force-push after review starts**. Keep changes focused (no drive-by refactors, no whole-file reformatting). **No agent coauthor in commits.**
- **UI changes:** check landscape, portrait, and square layouts; PRs attach before/after screenshots.
- **Update pipeline is attack surface:** `assets/version.json` and the release resolve/download/verify/replace path must not weaken validation; add tests for changes.

## Testing

- `test/` mirrors features/concerns (`network/`, `storage/`, `audio_stream/`, `player/`, `playlist/`, `playlist_sync/`, `roam/`, `offline/`, `sync/`, `settings/`, `lyrics/`, `automix/`, …).
- **Network tests are pure Dart** — inject a fixed clock and in-memory loader/saver, never hit the real network.
- **New pure logic needs a unit test** (parsing, sorting, encoding/decoding, state merging, settings serialization).
- Widget tests override dependencies with `ProviderContainer(overrides: [...])`.
- Per-client assertions: Vela → `vela/scripts/verify.mjs`, extension → `extension/scripts/verify.mjs`, KaiOS → `kaios/scripts/verify.mjs`; AutoMix engine → `packages/dart_automix/test/`.

## Read before you change things

- `ARCHITECTURE.md` — layering, playback request path, startup/exit order, network/storage model, platform differences, constraints.
- `CONTRIBUTING.md` — environment, branch model, commit conventions, full hard-rule list, testing requirements, PR flow.
- `SECURITY.md` — what counts as a vulnerability and the contributor's security floor.
- Per-client docs: `vela/README.md`, `extension/README.md`, `kaios/README.md`, `ohos/README.md`.
- `packages/dart_automix/README.md`, `packages/*/VENDORED.md`.
