import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'release_update_service.dart';

/// 启动静默更新检查控制器（每 24 小时最多请求一次，支持缓存恢复、手动同步与忽略指定版本）。
class UpdateReminderController extends ChangeNotifier {
  static const lastCheckedKey = 'update_last_checked_at';
  static const ignoredVersionKey = 'update_ignored_version';
  static const cachedUpdateKey = 'update_cached_payload';
  static const checkInterval = Duration(hours: 24);

  final ReleaseUpdateService? _injectedService;
  final CancelToken _cancelToken = CancelToken();

  AppUpdate? _availableUpdate;
  bool _disposed = false;

  UpdateReminderController({ReleaseUpdateService? service})
      : _injectedService = service;

  AppUpdate? get availableUpdate => _availableUpdate;
  bool get hasUpdate => _availableUpdate != null;

  static String _encodeUpdate(AppUpdate update) => jsonEncode({
        'version': update.version,
        'notes': update.notes,
        'releasePage': update.releasePage.toString(),
        if (update.download != null)
          'download': {
            'uri': update.download!.uri.toString(),
            'label': update.download!.label,
          },
      });

  static AppUpdate? _decodeUpdate(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final version = decoded['version'];
      final releasePage = decoded['releasePage'];
      if (version is! String || releasePage is! String) return null;
      final rawDownload = decoded['download'];
      ({Uri uri, String label})? download;
      if (rawDownload is Map &&
          rawDownload['uri'] is String &&
          rawDownload['label'] is String) {
        download = (
          uri: Uri.parse(rawDownload['uri'] as String),
          label: rawDownload['label'] as String,
        );
      }
      return AppUpdate(
        version: version,
        notes: decoded['notes'] as String? ?? '',
        releasePage: Uri.parse(releasePage),
        download: download,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> _persistUpdate(
    SharedPreferences prefs,
    AppUpdate? update,
    DateTime now,
  ) async {
    await prefs.setInt(lastCheckedKey, now.millisecondsSinceEpoch);
    if (update == null) {
      await prefs.remove(cachedUpdateKey);
    } else {
      await prefs.setString(cachedUpdateKey, _encodeUpdate(update));
    }
  }

  Future<void> checkIfDue({
    DateTime? now,
    String? currentVersion,
    TargetPlatform? platform,
  }) async {
    final current = now ?? DateTime.now();
    try {
      final prefs = await SharedPreferences.getInstance();
      final version =
          currentVersion ?? (await PackageInfo.fromPlatform()).version;
      final ignored = prefs.getString(ignoredVersionKey);
      final lastChecked = prefs.getInt(lastCheckedKey);
      if (lastChecked != null &&
          current.millisecondsSinceEpoch - lastChecked <
              checkInterval.inMilliseconds) {
        final cached = _decodeUpdate(prefs.getString(cachedUpdateKey));
        if (!_disposed &&
            cached != null &&
            cached.version != ignored &&
            ReleaseUpdateService.isNewerVersion(cached.version, version)) {
          _availableUpdate = cached;
          notifyListeners();
        }
        return;
      }
      final service = _injectedService ?? ReleaseUpdateService();
      try {
        final update = await service.check(
          version,
          platform ?? defaultTargetPlatform,
          cancelToken: _cancelToken,
        );
        await _persistUpdate(prefs, update, current);
        if (_disposed) return;
        _availableUpdate =
            (update != null && update.version != ignored) ? update : null;
        notifyListeners();
      } finally {
        if (_injectedService == null) service.dispose();
      }
    } catch (_) {
      // 静默检查失败不打扰用户（离线启动等常见场景）。
    }
  }

  /// 同步手动「检查更新」的结果到提醒状态与本地缓存。
  Future<void> recordCheckResult(AppUpdate? update, {DateTime? now}) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await _persistUpdate(prefs, update, now ?? DateTime.now());
      final ignored = prefs.getString(ignoredVersionKey);
      if (_disposed) return;
      _availableUpdate =
          (update != null && update.version != ignored) ? update : null;
      notifyListeners();
    } catch (_) {
      // 手动结果缓存失败不影响弹窗展示。
    }
  }

  Future<void> ignoreCurrentUpdate() async {
    final update = _availableUpdate;
    if (update == null) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(ignoredVersionKey, update.version);
      await prefs.remove(cachedUpdateKey);
    } catch (_) {
      // 持久化失败时仍隐藏当前会话提示，避免报错打断交互。
    }
    _availableUpdate = null;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancelToken.cancel();
    super.dispose();
  }
}
