// AutoMix 真解码测试的公共环境探测。
//
// 这些用例需要外部素材：ffmpeg（现场合成测试音频）与 libmpv 动态库（解码）。
// 两者都不随仓库分发，位置按下面的顺序解析，找不到就让整组用例 skip 并打印
// 原因——不伪造结果，也不写死任何一台机器的绝对路径。
//
// 解析顺序（前者优先）：
//   1. 环境变量 `BILIMUSIC_FFMPEG` / `BILIMUSIC_LIBMPV`：直接给可执行文件或
//      动态库的绝对路径；
//   2. PATH 里查 `ffmpeg`；
//   3. libmpv 额外按平台的默认构建产出去找（`flutter build windows` 的 out 目录）。
//
// 设置方式（PowerShell）：
//   $env:BILIMUSIC_FFMPEG = 'C:\tools\ffmpeg\bin\ffmpeg.exe'
//   $env:BILIMUSIC_LIBMPV = 'C:\path\to\libmpv-2.dll'
library;

import 'dart:io';

/// ffmpeg 可执行文件的路径；找不到时为 null。
final String? automixFfmpeg = _resolveExecutable('BILIMUSIC_FFMPEG', 'ffmpeg');

/// ffprobe（与 ffmpeg 同目录）；找不到时为 null。
final String? automixFfprobe = _resolveExecutable(
  'BILIMUSIC_FFPROBE',
  'ffprobe',
);

/// libmpv 动态库的路径；找不到时为 null。
final String? automixLibmpv = _resolveLibmpv();

/// 本次运行缺哪些前置条件；全都具备时为 null。
String? automixPrerequisitesReason({bool needFfmpeg = true}) {
  if (!Platform.isWindows) return '仅 Windows 验证（libmpv 的加载方式不同）';
  if (needFfmpeg && automixFfmpeg == null) {
    return '找不到 ffmpeg：设置 BILIMUSIC_FFMPEG 或把它放进 PATH';
  }
  if (needFfmpeg && automixFfprobe == null) {
    return '找不到 ffprobe：设置 BILIMUSIC_FFPROBE 或把它放进 PATH';
  }
  if (automixLibmpv == null) {
    return '找不到 libmpv 动态库：设置 BILIMUSIC_LIBMPV，'
        '或先 flutter build windows --debug';
  }
  return null;
}

String? _resolveExecutable(String envVar, String name) {
  final override = Platform.environment[envVar];
  if (override != null && override.trim().isNotEmpty) {
    final path = override.trim();
    return File(path).existsSync() ? path : null;
  }
  final exe = Platform.isWindows ? '$name.exe' : name;
  final pathVar = Platform.environment['PATH'] ?? '';
  for (final dir in pathVar.split(Platform.isWindows ? ';' : ':')) {
    if (dir.trim().isEmpty) continue;
    final candidate = File('${dir.trim()}${Platform.pathSeparator}$exe');
    if (candidate.existsSync()) return candidate.path;
  }
  return null;
}

String? _resolveLibmpv() {
  final override = Platform.environment['BILIMUSIC_LIBMPV'];
  if (override != null && override.trim().isNotEmpty) {
    final path = override.trim();
    return File(path).existsSync() ? path : null;
  }
  if (!Platform.isWindows) return null;
  // `flutter build windows` 的默认产出目录。
  const candidates = <String>[
    'build/windows/x64/runner/Debug/libmpv.dll',
    'build/windows/x64/runner/Release/libmpv.dll',
    'build/windows/x64/runner/Profile/libmpv.dll',
  ];
  for (final relative in candidates) {
    final file = File(relative);
    if (file.existsSync()) return file.absolute.path;
  }
  return null;
}
