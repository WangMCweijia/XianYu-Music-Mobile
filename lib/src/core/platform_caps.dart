import 'dart:io';

import 'package:flutter/foundation.dart';

abstract final class PlatformCaps {
  static bool get isAndroid => !kIsWeb && Platform.isAndroid;

  static bool get isIOS => !kIsWeb && Platform.isIOS;

  static bool get isOhos => !kIsWeb && Platform.operatingSystem == 'ohos';

  static bool get supportsFloatingLyrics => isAndroid;

  static bool get supportsStatusBarLyrics => isAndroid;

  static bool get supportsHomeWidgets => isAndroid;

  static bool get supportsLiveActivity => isIOS;

  static bool get supportsFolderScan => isAndroid;

  static bool get supportsSandboxLibrary => isOhos;

  static bool get showsLibraryAddEntry => supportsFolderScan || supportsSandboxLibrary;

  static bool get supportsCustomDownloadDir => isAndroid;

  static bool get supportsQQShare => isAndroid || isIOS || isOhos;

  static bool get supportsInAppUpdate => isAndroid;

  /// 歌词界面常亮：wakelock_plus 官方覆盖 Android/iOS/桌面端，
  /// ohos 无实现（调用会抛 MissingPluginException），跳过
  static bool get supportsLyricsKeepAwake => isAndroid || isIOS;

  static bool get supportsDownloadNotification => isAndroid;
}
