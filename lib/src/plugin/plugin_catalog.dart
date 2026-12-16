import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../player/player_provider.dart';
import '../core/application_logger.dart';
import '../i18n/i18n.dart';
import '../rust/api.dart';
import 'host_sheet_import.dart';
import 'plugin_engine.dart';
import 'plugin_host_fallback.dart';
import 'plugin_models.dart';
part 'plugin_catalog.models.dart';
part 'plugin_catalog.service.dart';
part 'plugin_catalog.utils.dart';

class PluginCatalogService {
  final PluginEngine engine;
  final List<PluginSource> sources;

  PluginCatalogService(this.engine, this.sources);

  /// 判断输入是否像歌单分享链接或纯数字歌单 ID。
  /// 自己的歌单只能靠链接/ID 精确导入，公开搜索搜不到。
  static bool looksLikeSheetLinkOrId(String keyword) {
    final t = keyword.trim().toLowerCase();
    if (t.isEmpty) return false;
    if (RegExp(r'^\d{6,}$').hasMatch(t)) return true;
    return RegExp(
            r'https?://|\.com|\.cn|\.cc|netease|kugou|kuwo|qishui|douyin|qq\.com')
        .hasMatch(t);
  }

  /// 链接类输入规范化成纯歌单 ID 再传给插件 importMusicSheet。
  /// 部分插件（如 BakaMusic QQ[T]）的 URL 正则有缺陷：
  /// playlist.html?id=... 解析不出 ID（只有 &id= 才命中），直接传 URL
  /// 会导致插件把链接当搜索词、导入到无关歌单（歌单名显示成链接）。
  /// 插件普遍支持纯数字 ID（musicfree 标准协议），与桌面端 parseLink 同规则。
  static String normalizeSheetLinkKeyword(String keyword) {
    final t = keyword.trim();
    if (!looksLikeSheetLinkOrId(t) || RegExp(r'^\d+$').hasMatch(t)) return t;
    // 各平台 id 参数 / 路径 ID（对齐桌面端 playlistImportBase.parseLink）
    final patterns = <RegExp>[
      RegExp(r'/playlist/(\d+)'),
      RegExp(r'[?&]id=(\d+)'),
      RegExp(r'playlistId=(\d+)'),
      RegExp(r'playlists?_detail/(\d+)'),
      RegExp(r'/playsquare/(\d+)'),
      RegExp(r'/(\d+)\.html'),
      RegExp(r'/special/(?:single/)?(\d+)'),
    ];
    for (final re in patterns) {
      final m = re.firstMatch(t);
      if (m != null) return m.group(1)!;
    }
    return t;
  }

  /// 判断输入是否为「缺歌单 id 的 QQ 分享页链接」（对齐 Core
  /// playlist_link::qq_share_link_missing_id，正则同源）。
  /// 背景（实测）：n3/taoge 分享页无 id 时页面返回「歌单不存在」，
  /// hosteuin 仅是分享者 uin，链接本身换不出 disstid；直传插件会把
  /// URL 当搜索词导入到无关歌单，端上需跳过直传链路。
  static bool qqShareLinkMissingId(String keyword) {
    final t = keyword.trim().toLowerCase();
    if (!t.contains('y.qq.com')) return false;
    if (!t.contains('playlist.html') && !t.contains('taoge.html')) {
      return false;
    }
    return !RegExp(
      r'[?&]id=\d+|/playlist/\d+|/playsquare/\d+|"?(disstid|dissid)"?\s*:',
    ).hasMatch(t);
  }

  Future<List<MfSheetItem>> searchSheets(
      PluginSource source, String keyword) async {
    // 链接/歌单 ID 优先走 importMusicSheet 精确导入：公开搜索会把链接当
    // 关键词，搜出来的全是别人的同名歌单。
    final linkLike = looksLikeSheetLinkOrId(keyword);
    if (linkLike) {
      final exact = await importSheetExact(source, keyword);
      if (exact != null) return [exact];
    }
    for (final type in ['sheet', 'playlist', 'album']) {
      final list = await _tryCallRawList(source, 'search', [keyword, 1, type]);
      if (list.isEmpty) continue;
      final sheets = list.map((m) {
        if (type == 'album') m['_isAlbum'] = true;
        return _toSheet(m, source);
      }).where((s) => s.title.isNotEmpty).toList();
      if (sheets.isNotEmpty) return sheets;
    }
    if (!linkLike) {
      final rawTracks =
          await _tryCallRawList(source, 'importMusicSheet', [keyword]);
      if (rawTracks.isNotEmpty) {
        return _sheetFromImportedTracks(source, keyword, rawTracks);
      }
    }
    return const [];
  }

  /// 酷狗歌单宿主兜底：插件 importMusicSheet 失败后调用。
  /// 链接类输入直接尝试；纯数字 ID 仅在酷狗系插件下尝试。
  Future<MfSheetItem?> _kgFallbackSheet(
      PluginSource source, String keyword) async {
    final applicable = KgSheetImport.isKgKeyword(keyword) ||
        (looksLikeSheetLinkOrId(keyword) &&
            KgSheetImport.isKgSource(source.name, source.sources));
    if (!applicable) return null;
    final kg = await KgSheetImport.import(keyword);
    if (kg == null || kg.tracks.isEmpty) return null;
    return _hostImportSheetItem(source, keyword, kg);
  }

  /// 汽水歌单宿主兜底：插件 importMusicSheet 返回空后调用。
  Future<MfSheetItem?> _qsFallbackSheet(
      PluginSource source, String keyword) async {
    final applicable = QishuiSheetImport.isQishuiKeyword(keyword) ||
        (looksLikeSheetLinkOrId(keyword) &&
            QishuiSheetImport.isQishuiSource(source.name, source.sources));
    if (!applicable) return null;
    final qs = await QishuiSheetImport.import(keyword);
    if (qs == null || qs.tracks.isEmpty) return null;
    return _hostImportSheetItem(source, keyword, qs);
  }

  /// 网易云歌单宿主兜底：插件 importMusicSheet 返回空后调用。
  Future<MfSheetItem?> _wyFallbackSheet(
      PluginSource source, String keyword) async {
    final applicable = WySheetImport.isWyKeyword(keyword) ||
        (looksLikeSheetLinkOrId(keyword) &&
            WySheetImport.isWySource(source.name, source.sources));
    if (!applicable) return null;
    final wy = await WySheetImport.import(keyword);
    if (wy == null || wy.tracks.isEmpty) return null;
    return _hostImportSheetItem(source, keyword, wy);
  }

  /// QQ 音乐歌单宿主兜底：插件 importMusicSheet 返回空后调用。
  Future<MfSheetItem?> _txFallbackSheet(
      PluginSource source, String keyword) async {
    final applicable = TxSheetImport.isTxKeyword(keyword) ||
        (looksLikeSheetLinkOrId(keyword) &&
            TxSheetImport.isTxSource(source.name, source.sources));
    if (!applicable) return null;
    final tx = await TxSheetImport.import(keyword);
    if (tx == null || tx.tracks.isEmpty) return null;
    return _hostImportSheetItem(source, keyword, tx);
  }

  /// 酷我歌单宿主兜底：插件 importMusicSheet 返回空后调用。
  Future<MfSheetItem?> _kwFallbackSheet(
      PluginSource source, String keyword) async {
    final applicable = KwSheetImport.isKwKeyword(keyword) ||
        (looksLikeSheetLinkOrId(keyword) &&
            KwSheetImport.isKwSource(source.name, source.sources));
    if (!applicable) return null;
    final kw = await KwSheetImport.import(keyword);
    if (kw == null || kw.tracks.isEmpty) return null;
    return _hostImportSheetItem(source, keyword, kw);
  }

  /// 咪咕歌单宿主兜底：插件 importMusicSheet 返回空后调用。
  Future<MfSheetItem?> _mgFallbackSheet(
      PluginSource source, String keyword) async {
    final applicable = MgSheetImport.isMgKeyword(keyword) ||
        (looksLikeSheetLinkOrId(keyword) &&
            MgSheetImport.isMgSource(source.name, source.sources));
    if (!applicable) return null;
    final mg = await MgSheetImport.import(keyword);
    if (mg == null || mg.tracks.isEmpty) return null;
    return _hostImportSheetItem(source, keyword, mg);
  }

  // ==================== 队列项转换 ====================

  static QueueItem toQueueItem(PluginSource source, PluginSearchResult r) {
    final songJson = jsonEncode({
      'pluginId': source.id,
      'format': source.format.value,
      'musicInfo': r.toJson(),
    });
    return QueueItem(
      path: 'plugin://${source.id}/${r.songmid}',
      title: r.name,
      artist: r.singer,
      album: r.albumName,
      durationMs: _parseIntervalMs(r.interval),
      coverUrl: r.img,
      onlineSongJson: songJson,
      onlineQuality: '320k',
    );
  }
}
