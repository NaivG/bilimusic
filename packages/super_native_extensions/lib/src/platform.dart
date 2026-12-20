import 'package:flutter/foundation.dart';

/// Whether the app is running on OpenHarmony / HarmonyOS.
///
/// `TargetPlatform.ohos` only exists in the OpenHarmony Flutter SDK. Referring
/// to that enum value directly would fail to compile with the official Flutter
/// SDK (used for Windows / Linux / Android / iOS builds of this repository),
/// so compare the platform name instead.
bool get isOhos => !kIsWeb && defaultTargetPlatform.name == 'ohos';
