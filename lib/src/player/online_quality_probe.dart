
import 'dart:async';
import 'dart:collection';

import '../core/application_logger.dart';
import '../core/url_health.dart';
import 'media_url.dart';

const List<String> kQualityLadder = [
  'mgg', '128k', '192k', '320k', 'flac', 'flac24bit',
  'hires', 'vinyl', 'dolby', 'dts', 'atmos', 'atmos_plus', 'atmos_pro',
  'master',
];

const int _losslessStart = 4;

const Duration kProbeFailCooldown = Duration(milliseconds: 3000);

final RegExp _rateLimitPattern = RegExp(
  r'请求过于频繁|访问过于频繁|频率限制|请求太频繁|rate.?limit|too many requests|频繁|frequent',
  caseSensitive: false,
);

int _rankOf(String q, List<String> ladder) {
  final i = ladder.indexOf(q);
  return i < 0 ? -1 : i;
}

bool isLosslessQuality(String q) => _rankOf(q, kQualityLadder) >= _losslessStart;

const Set<String> _lossyHints = {
  '.mp3', '.m4a', '.aac', '.ogg', '.wma', '.wmv', '.opus', '.webm',
};

bool isDegradedLossless(String quality, String url) {
  if (!isLosslessQuality(quality)) return false;
  final u = url.toLowerCase().split('?').first;
  return _lossyHints.any(u.contains);
}

bool isViperEncodedStream(String url) {
  final u = url.toLowerCase().split('?').first;
  return u.contains('quviper_atmos_') || u.contains('quviper_clear_');
}

String resolveActualQuality(String quality, String url) {
  if (!isDegradedLossless(quality, url)) return quality;
  final idx = _rankOf(quality, kQualityLadder);
  if (idx <= 0) return quality;
  for (var i = idx - 1; i >= 0; i--) {
    if (!isLosslessQuality(kQualityLadder[i])) return kQualityLadder[i];
  }
  return quality;
}

class QualityProbeResult {
  const QualityProbeResult({
    required this.url,
    required this.quality,
    this.requested,
    this.headers,
    this.ekey,
    this.cek,
  });
  final String url;
  final String quality;
  final Map<String, String>? headers;

  final String? requested;

  final String? ekey;

  final String? cek;
}

class QualitySizeInfo {
  const QualitySizeInfo({required this.url, required this.bytes});
  final String url;
  final int bytes;
}

class SongQualityProbe {
  SongQualityProbe({required Future<ResolvedMediaUrl?> Function(String quality) resolveQuality, this.maxConcurrency = 3})
      : _resolveQuality = resolveQuality;

  Future<ResolvedMediaUrl?> Function(String quality) _resolveQuality;
  Future<ResolvedMediaUrl?> Function(String quality) get resolveQuality =>
      _resolveQuality;
  final int maxConcurrency;

  final Map<String, Future<QualityProbeResult?>> _perQuality = {};

  /// 档位级失败冷却：失败结果不永久缓存，冷却后允许重试
  /// （冷启动解析超时等瞬时失败不应把整首歌钉死在低音质档）
  final Map<String, DateTime> _failCooldownUntil = {};
  final List<QualityProbeResult> _done = [];

  String? lastFailureReason;
  List<String> _trustedDeclared = const [];
  final ListQueue<Future<void> Function()> _queue = ListQueue();
  int _active = 0;
  bool _disposed = false;
  DateTime? _cooldownUntil;
  bool _rateLimited = false;
  bool _seeded = false;

  void attachResolver(Future<ResolvedMediaUrl?> Function(String quality) resolve) {
    _resolveQuality = resolve;
  }

  void markFailed() {
    if (_done.isNotEmpty || _rateLimited) return;
    _cooldownUntil = DateTime.now().add(kProbeFailCooldown);
  }

  bool get failedRecently {
    final t = _cooldownUntil;
    return t != null && DateTime.now().isBefore(t);
  }

  bool get rateLimited => _rateLimited;

  bool get seeded => _seeded;

  void seed(String quality, String url,
      {Map<String, String>? headers, String? ekey, String? cek}) {
    if (_seeded || _done.isNotEmpty || _rateLimited || url.isEmpty) return;
    _seeded = true;
    final result = QualityProbeResult(
      url: url,
      quality: quality,
      requested: quality,
      headers: headers,
      ekey: ekey,
      cek: cek,
    );
    _done.add(result);
    _perQuality[quality] = Future.value(result);
  }

  void trustDeclared(List<String> declared) {
    final listed = kQualityLadder.reversed
        .where(declared.contains)
        .toList();
    if (listed.isEmpty) return;
    _trustedDeclared = listed;
  }

  bool get probing => _disposed ? false : _active > 0 || _queue.isNotEmpty;

  /// 直链存活预检：Range GET 验证状态码与内容类型。
  /// 插件返回失效直链（404/HTML 错误页，如 haitangw 下线接口）时立即判
  /// 无效并降级下一品质，避免交给播放器白等 10s 起播超时。
  /// 具体实现在 core/url_health.dart，起播取址路径共用同一份逻辑与缓存。
  /// 探测场景下超时按不可播处理（宁可少一个档位，也不要把坏链交给播放器）。
  static Future<bool> _checkUrlAlive(
      String url, Map<String, String>? headers) async {
    final health = await probeUrlHealth(
      url,
      headers: headers,
      timeout: const Duration(seconds: 6),
    );
    return health?.ok ?? false;
  }

  Future<QualityProbeResult?> probe(String quality) {
    final existing = _perQuality[quality];
    if (existing != null) return existing;
    if (_disposed) return Future.value(null);
    if (failedRecently || _rateLimited) return Future.value(null);
    final failAt = _failCooldownUntil[quality];
    if (failAt != null) {
      if (DateTime.now().isBefore(failAt)) return Future.value(null);
      _failCooldownUntil.remove(quality);
    }

    final future = _runInSlot(() async {
      if (_disposed) return null;
      if (failedRecently || _rateLimited) return null;
      final ResolvedMediaUrl? res;
      try {
        res = await _resolveQuality(quality);
      } catch (e) {
        lastFailureReason = '$quality: ${e.toString()}';
        if (_rateLimitPattern.hasMatch(e.toString())) {
          _rateLimited = true;
          _queue.clear();
          _cooldownUntil = DateTime.now().add(kProbeFailCooldown);
        }
        return null;
      }
      if (res == null || res.url.isEmpty) {
        lastFailureReason ??= '$quality: 无结果';
        return null;
      }
      if (res.url.startsWith('http') &&
          !await _checkUrlAlive(res.url, res.headers)) {
        lastFailureReason = '$quality: 直链预检不可播';
        return null;
      }
      final actual = resolveActualQuality(res.quality ?? quality, res.url);
      _done.add(QualityProbeResult(
        url: res.url,
        quality: actual,
        requested: quality,
        headers: res.headers,
        ekey: res.ekey,
        cek: res.cek,
      ));
      _dedupeSameUrl();
      return QualityProbeResult(
        url: res.url,
        quality: actual,
        requested: quality,
        headers: res.headers,
        ekey: res.ekey,
        cek: res.cek,
      );
    });
    final wrapped = future.then((res) {
      if (res == null && !_disposed) {
        // 失败只冷却不钉死：移除缓存条目，冷却期后可重试
        _perQuality.remove(quality);
        _failCooldownUntil[quality] = DateTime.now().add(kProbeFailCooldown);
      }
      return res;
    });
    _perQuality[quality] = wrapped;
    return wrapped;
  }

  int _rankOrMax(String q) {
    final r = _rankOf(q, kQualityLadder);
    return r < 0 ? 1 << 30 : r;
  }

  void _dedupeSameUrl() {
    final byUrl = <String, List<int>>{};
    for (var i = 0; i < _done.length; i++) {
      byUrl.putIfAbsent(_done[i].url, () => []).add(i);
    }
    for (final indices in byUrl.values) {
      if (indices.length < 2) continue;
      var bestIdx = indices.first;
      var bestRank = _rankOrMax(_done[bestIdx].quality);
      for (final i in indices.skip(1)) {
        final r = _rankOrMax(_done[i].quality);
        if (r < bestRank) {
          bestRank = r;
          bestIdx = i;
        }
      }
      for (final i in indices) {
        if (i == bestIdx) continue;
        if (_done[i].quality != _done[bestIdx].quality) {
          _done[i] = QualityProbeResult(
            url: _done[i].url,
            quality: _done[bestIdx].quality,
            requested: _done[i].requested,
            headers: _done[i].headers,
            ekey: _done[i].ekey,
            cek: _done[i].cek,
          );
        }
      }
    }
  }

  Future<T> _runInSlot<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _queue.add(() async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    _pump();
    return completer.future;
  }

  void _pump() {
    while (_active < maxConcurrency && _queue.isNotEmpty) {
      _active++;
      final task = _queue.removeFirst();
      task().whenComplete(() {
        _active--;
        _pump();
      });
    }
  }

  List<String> get availableQualities {
    final seen = <String>{};
    final out = <String>[];
    for (final q in _trustedDeclared) {
      if (seen.add(q)) out.add(q);
    }
    for (final r in _done.reversed) {
      if (seen.add(r.quality)) out.add(r.quality);
    }
    return out;
  }

  List<QualityProbeResult> get resolved => List.unmodifiable(_done);

  Future<QualityProbeResult?> startBest(
    String preferred,
    List<String> candidateChain, {
    int burst = 3,
  }) async {
    final chain = <String>[
      if (_rankOf(preferred, kQualityLadder) >= 0) preferred,
      ...candidateChain.where((q) => q != preferred),
    ];
    if (burst > 1) chain.take(burst).map(probe).toList();
    for (final q in chain) {
      final res = await probe(q);
      if (res != null && res.url.isNotEmpty) {
        if (isViperEncodedStream(res.url)) {
          AppLog.debug('quality',
              '跳过蝰蛇音效流 q=$q（VIPER 编码不可解）');
          continue;
        }
        return res;
      }
    }
    markFailed();
    return null;
  }

  void dispose() {
    _disposed = true;
    _queue.clear();
  }
}

final class OnlineQualityProbeRegistry {
  OnlineQualityProbeRegistry({this.maxConcurrency = 3});

  final int maxConcurrency;
  final Map<String, SongQualityProbe> _registry = {};

  SongQualityProbe ensure(
    String songKey,
    Future<ResolvedMediaUrl?> Function(String q) resolve,
  ) {
    final existing = _registry[songKey];
    if (existing != null) {
      if (existing.probing ||
          existing.resolved.isNotEmpty ||
          existing.seeded ||
          existing.failedRecently) {
        // 复用已解析的档位缓存，但解析回调必须换成调用方这一次的：
        // 旧闭包捕获的是上一次的 item / songJson，一旦两个不同曲目共用
        // 同一个 key（历史键退化或插件 id 为空），复用旧闭包就会把别人的
        // 直链当成本曲目返回 —— 表现是「点谁的版本都播第一首」。
        existing.attachResolver(resolve);
        return existing;
      }
      _registry.remove(songKey);
      existing.dispose();
    }
    final probe = SongQualityProbe(
      resolveQuality: resolve,
      maxConcurrency: maxConcurrency,
    );
    _registry[songKey] = probe;
    return probe;
  }

  void seed(String songKey, String quality, String url,
      {Map<String, String>? headers, String? ekey, String? cek}) {
    final probe = _registry[songKey];
    if (probe == null) {
      _registry[songKey] = SongQualityProbe(
        resolveQuality: (_) async => null,
        maxConcurrency: maxConcurrency,
      )..seed(quality, url, headers: headers, ekey: ekey, cek: cek);
      return;
    }
    probe.seed(quality, url, headers: headers, ekey: ekey, cek: cek);
  }

  SongQualityProbe? peek(String songKey) => _registry[songKey];

  void invalidate(String songKey) {
    final probe = _registry.remove(songKey);
    probe?.dispose();
  }

  void clear() {
    for (final p in _registry.values) {
      p.dispose();
    }
    _registry.clear();
  }
}

final OnlineQualityProbeRegistry onlineQualityProbeRegistry =
    OnlineQualityProbeRegistry(maxConcurrency: 3);