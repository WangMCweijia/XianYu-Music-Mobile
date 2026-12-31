// apk_installer.dart - 应用内自更新：下载 → 校验 → 交给系统安装器
//
// 为什么不直接用浏览器打开下载链接：Release 资产在
// objects.githubusercontent.com，部分网络环境打开浏览器反而更慢；应用内
// 下载还能做 SHA256 校验与进度提示，装完即生效。
//
// 安装走原生通道 xianyu/apk_install（MainActivity）：
// - Android 8+ 必须由用户授予「安装未知应用」权限（REQUEST_INSTALL_PACKAGES），
//   未授权时跳系统授权页而不是静默失败；
// - APK 放应用缓存目录，经既有 FileProvider（${applicationId}.share_files）
//   以 content:// 交给系统安装器，Android 7+ 不再允许 file:// 直传。

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../core/app_http.dart';
import '../core/application_logger.dart';

const MethodChannel _installChannel = MethodChannel('xianyu/apk_install');

/// 系统是否允许本应用安装 APK。
///
/// 通道缺失（桌面端 / 单测）时返回 true：不在这里替调用方判定不可用，
/// 让后续安装失败的真实错误浮现出来。
Future<bool> canInstallApks() async {
  if (kIsWeb) return false;
  try {
    return await _installChannel.invokeMethod<bool>('canInstall') ?? true;
  } on MissingPluginException {
    return true;
  } on PlatformException catch (e) {
    AppLog.warn('update', '[update] canInstall 失败 ${e.code}');
    return true;
  }
}

/// 跳转系统「安装未知应用」授权页。返回是否成功跳到。
Future<bool> openInstallSettings() async {
  if (kIsWeb) return false;
  try {
    return await _installChannel.invokeMethod<bool>('openInstallSettings') ??
        false;
  } on MissingPluginException {
    return false;
  } on PlatformException {
    return false;
  }
}

/// 唤起系统安装器安装 [path]。
Future<bool> installApkFile(String path) async {
  if (kIsWeb || path.isEmpty) return false;
  try {
    return await _installChannel.invokeMethod<bool>('install', {
          'path': path,
        }) ??
        false;
  } on MissingPluginException {
    return false;
  } on PlatformException catch (e) {
    AppLog.warn('update', '[update] 安装失败 ${e.code} ${e.message}');
    return false;
  }
}

/// Release 资产直链的镜像前缀（候选通道，实测速度后择优）。
///
/// 资产本体在 `objects.githubusercontent.com`，国内直连常年 100~500KB/s，
/// 21MB 的包要下 1~3 分钟；两个镜像走自家中转，实测同机 4~5MB/s。
/// 镜像不可信也无所谓：下完照样比 SHA256SUMS，错包过不了校验。
const List<String> apkMirrorPrefixes = [
  'https://ghfast.top/',
  'https://gh-proxy.com/',
  'https://gh-proxy.org/',
  'https://ghproxy.net/',
];

/// 候选下载地址：镜像在前，原始地址兜底。
///
/// 原始地址必须留在末位——镜像全挂时它是唯一的出路，也是「检查更新」
/// 拿到的权威地址。
List<String> apkCandidateUrls(String url) {
  final out = <String>[];
  for (final p in apkMirrorPrefixes) {
    if (url.startsWith(p)) continue;
    out.add('$p$url');
  }
  out.add(url);
  return out;
}

/// 测速取样：从中段取 512KB（避开首块缓存/预热），按真实读到的字节算吞吐。
const int _probeBytes = 512 * 1024;
const int _probeStartOffset = 1024 * 1024;
const Duration _probeCap = Duration(milliseconds: 2500);
const Duration _probeResponseTimeout = Duration(seconds: 5);
const Duration _responseTimeout = Duration(seconds: 15);

/// 下载看门狗：超过 [_idleTimeout] 没有任何数据 → 判定卡死；
/// 连续 [_slowWindow] 平均速度低于该通道按测速推算的阈值 → 判定掉速。
/// 阈值不是固定一刀切，而是「自身测速的 25%，封顶 200KB/s、保底 24KB/s」：
/// 测速 2MB/s 的通道掉到 100KB/s 会切走；本来就只有 80KB/s 的慢通道只要
/// 稳定在 20KB/s 以上不会误杀，避免在慢网里把最快的通道也切丢。
const Duration _idleTimeout = Duration(seconds: 10);
const Duration _slowWindow = Duration(seconds: 5);
const int _slowThresholdBps = 200 * 1024;
const int _slowFloorBps = 24 * 1024;

class _ProbeResult {
  const _ProbeResult({
    required this.bytesPerSec,
    required this.supportsRange,
    this.ttfbMs = -1,
  });

  final int bytesPerSec;

  /// 带 Range 的探测请求返回 206 才算支持续传（返回 200 是整包响应，不能续传）。
  final bool supportsRange;
  final int ttfbMs;
}

int _slowThresholdFor(_ProbeResult probe) {
  final relative = (probe.bytesPerSec * 0.25).round();
  final capped = relative > _slowThresholdBps ? _slowThresholdBps : relative;
  return capped < _slowFloorBps ? _slowFloorBps : capped;
}

/// 解析 `Content-Range: bytes <start>-<end>/<total>`；解析失败返回 (-1, -1)。
@visibleForTesting
({int start, int total}) parseContentRangeHeader(String? header) {
  if (header == null) return (start: -1, total: -1);
  final m = RegExp(r'bytes\s+(\d+)-(\d+)/(\d+|\*)').firstMatch(header.trim());
  if (m == null) return (start: -1, total: -1);
  final start = int.tryParse(m.group(1) ?? '') ?? -1;
  final total = int.tryParse(m.group(3) ?? '') ?? -1;
  return (start: start, total: total);
}

/// 探测单个候选通道：读一段中段数据，返回实测吞吐与是否支持 Range。
Future<_ProbeResult> _probeThroughput(Uri uri) async {
  // 416 时退回从头探测；部分镜像不认中段 Range 但整包仍可下。
  for (final offset in const [_probeStartOffset, 0]) {
    final sw = Stopwatch()..start();
    HttpClientResponse res;
    try {
      final end = offset + _probeBytes - 1;
      res = await appGet(
        uri,
        headers: {'Range': 'bytes=$offset-$end', 'Accept-Encoding': 'identity'},
      ).timeout(_probeResponseTimeout);
    } catch (_) {
      return const _ProbeResult(bytesPerSec: 0, supportsRange: false);
    }
    final status = res.statusCode;
    if (status == 416 && offset > 0) {
      await res.drain<void>();
      continue;
    }
    if (status != 200 && status != 206) {
      await res.drain<void>();
      return const _ProbeResult(bytesPerSec: 0, supportsRange: false);
    }
    final supportsRange = status == 206;
    var got = 0;
    var ttfbMs = -1;
    try {
      await for (final chunk in res.timeout(const Duration(seconds: 5))) {
        if (ttfbMs < 0) ttfbMs = sw.elapsedMilliseconds;
        got += chunk.length;
        if (got >= _probeBytes || sw.elapsed >= _probeCap) break;
      }
    } catch (_) {
      // 中途断开/超时：已拿到的字节仍可反映速度；零字节视为不可用
    }
    final ms = sw.elapsedMilliseconds;
    if (got <= 0) {
      return const _ProbeResult(bytesPerSec: 0, supportsRange: false);
    }
    final bps = (got * 1000 / (ms <= 0 ? 1 : ms)).round();
    return _ProbeResult(
      bytesPerSec: bps,
      supportsRange: supportsRange,
      ttfbMs: ttfbMs,
    );
  }
  return const _ProbeResult(bytesPerSec: 0, supportsRange: false);
}

/// 把响应流写入 [part]。调用方以 `.part` 作为中间文件，成功后重命名到最终 APK。
///
/// - [resumeFrom] > 0 时带 `Range: bytes=<resumeFrom>-` 请求续传；若服务端
///   忽略 Range 返回 200，则从头重写 `.part`（不拼接脏数据）。
/// - [minSpeedBps] > 0 时启用看门狗：空闲超时或滑动窗口均速过低会中断，
///   保留已写部分供下一候选/下一次尝试续传。
Future<void> _streamToFile(
  Uri uri,
  File part, {
  int resumeFrom = 0,
  int minSpeedBps = 0,
  void Function(int received, int total)? onProgress,
}) async {
  final headers = <String, String>{'Accept-Encoding': 'identity'};
  if (resumeFrom > 0) headers['Range'] = 'bytes=$resumeFrom-';
  final res = await appGet(uri, headers: headers).timeout(_responseTimeout);
  final status = res.statusCode;
  var append = false;
  var total = 0;
  if (status == 206) {
    final cr = parseContentRangeHeader(
      res.headers.value(HttpHeaders.contentRangeHeader),
    );
    if (cr.start != resumeFrom) {
      await res.drain<void>();
      throw HttpException('续传范围不匹配（请求 $resumeFrom，响应 ${cr.start}）', uri: uri);
    }
    append = resumeFrom > 0;
    final contentLen = res.contentLength;
    total = cr.total > 0
        ? cr.total
        : (contentLen > 0 ? resumeFrom + contentLen : 0);
  } else if (status == 200) {
    if (resumeFrom > 0) {
      AppLog.info(
        'update',
        '[update] ${uri.host} 忽略 Range，从头重新下载（已丢弃 $resumeFrom 字节进度）',
      );
    }
    append = false;
    total = res.contentLength > 0 ? res.contentLength : 0;
  } else {
    await res.drain<void>();
    throw HttpException('下载失败 HTTP $status', uri: uri);
  }

  final sink = part.openWrite(mode: append ? FileMode.append : FileMode.write);
  var received = append ? resumeFrom : 0;
  var lastReportAt = 0;
  final reportTotal = total > 0 ? total : 0;
  final sw = Stopwatch()..start();
  var windowStartMs = 0;
  var windowBytes = 0;
  try {
    await for (final chunk in res.timeout(_idleTimeout)) {
      sink.add(chunk);
      received += chunk.length;
      final now = DateTime.now().millisecondsSinceEpoch;
      // 节流：整包 21MB 若逐块回调，UI 每帧 setState 会拖慢下载本身
      if (onProgress != null && now - lastReportAt >= 150) {
        lastReportAt = now;
        onProgress(received, reportTotal);
      }
      if (minSpeedBps > 0) {
        windowBytes += chunk.length;
        final elapsed = sw.elapsedMilliseconds;
        final windowMs = elapsed - windowStartMs;
        if (windowMs >= _slowWindow.inMilliseconds) {
          final bps = windowBytes * 1000 / windowMs;
          if (bps < minSpeedBps) {
            throw HttpException(
              '下载速度持续过低（${(bps / 1024).round()}KB/s）',
              uri: uri,
            );
          }
          windowStartMs = elapsed;
          windowBytes = 0;
        }
      }
    }
    await sink.flush();
  } finally {
    await sink.close();
  }
  onProgress?.call(received, reportTotal);
  if (total > 0 && received != total) {
    throw HttpException('下载不完整（$received/$total 字节）', uri: uri);
  }
}

Future<File> _finalizeDownload(File part, File target) async {
  if (!await part.exists()) {
    throw const FileSystemException('下载临时文件不存在');
  }
  if (await target.exists()) await target.delete();
  final file = await part.rename(target.path);
  AppLog.info(
    'update',
    '[update] 已下载 ${file.path} (${await file.length()} 字节)',
  );
  return file;
}

/// 下载 [url] 到缓存目录并按 [fileName] 落盘。
///
/// 流程：
/// 1. 并发测速所有通道（镜像 + 原始地址），样本为文件中段 512KB，并按实测
///    吞吐降序排列；
/// 2. 用 `.part` 中间文件下载；选最快通道，若中途卡死/持续掉速（见
///    [_idleTimeout] / [_slowWindow]）立即中断，优先用 `Range` 从已下载的
///    字节数续传到下一通道；不支持 Range 的通道在有残包时跳过；
/// 3. 若所有带 Range 的通道都失败，重置 `.part` 后从头再试最快通道一次；
///    最后按权威原始地址兜底，让真实错误冒给上层。
/// 4. 完整文件重命名为 [fileName]，并已保证字节数与响应总长一致。
///
/// [onProgress] 回调（已收字节，总字节）；总长未知时总字节为 0。
Future<File> downloadApk(
  String url, {
  required String fileName,
  void Function(int received, int total)? onProgress,
}) async {
  final uri = Uri.tryParse(url);
  if (uri == null || !uri.hasScheme) {
    throw const FormatException('下载地址无效');
  }
  final dir = await getTemporaryDirectory();
  final target = File('${dir.path}${Platform.pathSeparator}$fileName');
  final part = File('${target.path}.part');
  // 每次发起的下载从干净现场开始（重试/续传由本次流程内部管理）
  if (await part.exists()) await part.delete();
  if (await target.exists()) await target.delete();

  final candidates = apkCandidateUrls(
    url,
  ).map(Uri.parse).toList(growable: false);
  final probes = await Future.wait(candidates.map(_probeThroughput));
  final ranked = List<int>.generate(candidates.length, (i) => i)
    ..sort((a, b) => probes[b].bytesPerSec.compareTo(probes[a].bytesPerSec));
  AppLog.info(
    'update',
    '[update] 通道测速 ${[for (var i = 0; i < candidates.length; i++) '${candidates[i].host}=${(probes[i].bytesPerSec / 1024).round()}KB/s'
          '${probes[i].supportsRange ? '+R' : ''}'
          '${probes[i].ttfbMs >= 0 ? '/ttfb${probes[i].ttfbMs}ms' : ''}'].join(' ')}',
  );

  final valid = ranked
      .where((i) => probes[i].bytesPerSec > 0)
      .toList(growable: false);
  Object? lastError;

  for (var j = 0; j < valid.length; j++) {
    final idx = valid[j];
    final host = candidates[idx].host;
    final existing = await part.exists() ? await part.length() : 0;
    if (existing > 0 && !probes[idx].supportsRange) {
      AppLog.info('update', '[update] $host 不支持 Range，跳过（保留 $existing 字节待续传）');
      continue;
    }
    try {
      await _streamToFile(
        candidates[idx],
        part,
        resumeFrom: existing,
        // 按该通道自己的测速值推算掉速阈值，避免固定阈值把慢网里相对最快的通道误杀
        minSpeedBps: _slowThresholdFor(probes[idx]),
        onProgress: onProgress,
      );
      return await _finalizeDownload(part, target);
    } catch (e) {
      lastError = e;
      final got = await part.exists() ? await part.length() : 0;
      AppLog.warn('update', '[update] $host 中断（已收 $got 字节），尝试下一通道：$e');
    }
  }

  // 有残包但被跳过的（不支持 Range 的）候选或所有带 Range 的候选都失败：
  // 重置后从头再试一次最快通道，并放宽看门狗让慢而稳定的通道走完。
  if (valid.isNotEmpty && await part.exists() && await part.length() > 0) {
    await part.delete();
    final idx = valid.first;
    try {
      await _streamToFile(candidates[idx], part, onProgress: onProgress);
      return await _finalizeDownload(part, target);
    } catch (e) {
      lastError = e;
      AppLog.warn('update', '[update] ${candidates[idx].host} 从头重试失败：$e');
    }
  }

  // 测速全灭（或每条都中途断）：按权威地址再试一次，让真实错误冒给上层
  try {
    if (await part.exists()) await part.delete();
    await _streamToFile(uri, part, onProgress: onProgress);
    return await _finalizeDownload(part, target);
  } catch (e) {
    throw lastError ?? e;
  }
}

/// 流式计算文件 SHA256（21MB 走流式，不把整包读进内存）。
Future<String> sha256OfFile(File file) async {
  final digest = await sha256.bind(file.openRead()).first;
  return digest.toString();
}

/// 从 SHA256SUMS.txt 里取出 [fileName] 的期望摘要；取不到返回 null。
Future<String?> fetchExpectedSha256(String sumsUrl, String fileName) async {
  final uri = Uri.tryParse(sumsUrl);
  if (uri == null) return null;
  final res = await appGet(uri);
  final text = await res.transform(utf8.decoder).join();
  if (res.statusCode != 200) return null;
  for (final line in const LineSplitter().convert(text)) {
    final parts = line.trim().split(RegExp(r'\s+'));
    if (parts.length < 2) continue;
    var name = parts.last.trim();
    if (name.startsWith('*')) name = name.substring(1);
    if (name == fileName) return parts.first.trim().toLowerCase();
  }
  return null;
}
