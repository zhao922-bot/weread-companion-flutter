import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../services/font_service.dart';

/// Device appearance is independent of account credentials and logout cleanup.
class ThemeController extends ChangeNotifier {
  static const preferenceKey = 'readamber_theme_mode';
  static const fontPreferenceKey = 'readamber_font_id';
  final Future<SharedPreferences> Function() _preferences;
  final FontService _fontService;
  ThemeController({
    Future<SharedPreferences> Function()? preferences,
    FontService? fontService,
  })  : _preferences = preferences ?? SharedPreferences.getInstance,
        _fontService = fontService ?? FontService();

  ThemeMode _mode = ThemeMode.light;
  String? _fontId;
  Set<String> _downloadedFonts = {};
  String? _downloadingFontId;
  double _downloadProgress = 0;
  bool _busy = false;
  bool _disposed = false;
  int _fontRequest = 0;
  CancelToken? _downloadToken;
  String? _error;
  String? _fontError;

  ThemeMode get mode => _mode;
  String? get fontId => _fontId;
  String? get fontFamily => OpenSourceFont.byId(_fontId)?.family;
  Set<String> get downloadedFonts => _downloadedFonts;
  String? get downloadingFontId => _downloadingFontId;
  double get downloadProgress => _downloadProgress;
  bool get isBusy => _busy;
  String? get error => _error;
  String? get fontError => _fontError;

  Future<void> load() async {
    if (_disposed || _busy) return;
    _busy = true;
    _error = null;
    notifyListeners();
    String? savedFontId;
    try {
      final preferences = await _preferences();
      await preferences.reload();
      if (_disposed) return;
      _mode = switch (preferences.getString(preferenceKey)) {
        'dark' => ThemeMode.dark,
        'system' => ThemeMode.system,
        _ => ThemeMode.light,
      };
      savedFontId = preferences.getString(fontPreferenceKey);
    } catch (_) {
      _error = '主题读取失败，可重试或重新选择';
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
    if (!_disposed && _error == null) {
      await _loadFontPreference(savedFontId, ++_fontRequest);
    }
  }

  bool _isStaleFontRequest(int request) => _disposed || request != _fontRequest;

  Future<void> _loadFontPreference(String? savedId, int request) async {
    try {
      final downloaded = await _fontService.listDownloadedIds();
      if (_isStaleFontRequest(request)) return;
      _downloadedFonts = downloaded;
      final saved = OpenSourceFont.byId(savedId);
      if (saved != null && downloaded.contains(saved.id)) {
        await _fontService.loadFont(saved);
        if (_isStaleFontRequest(request)) return;
        _fontId = saved.id;
      } else {
        _fontId = null;
      }
      notifyListeners();
    } catch (_) {
      // 字体目录不可用时静默回退系统默认字体，不影响主题加载。
      if (!_isStaleFontRequest(request)) _fontId = null;
    }
  }

  Future<void> setMode(ThemeMode mode) async {
    // Serialize interaction by disabling the selector until persistence settles.
    if (_disposed || _busy) return;
    _busy = true;
    _error = null;
    notifyListeners();
    try {
      final preferences = await _preferences();
      if (_disposed) return;
      if (!await preferences.setString(preferenceKey, mode.name)) {
        throw StateError('Theme preference write failed');
      }
      if (_disposed) return;
      _mode = mode;
    } catch (_) {
      _error = '主题保存失败，请重新选择';
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> setFont(String? fontId) async {
    if (_disposed || _downloadingFontId != null) return;
    final request = ++_fontRequest;
    _fontError = null;
    try {
      final font = OpenSourceFont.byId(fontId);
      if (font != null) {
        await _fontService.loadFont(font);
      }
      final preferences = await _preferences();
      if (_isStaleFontRequest(request)) return;
      final saved = font == null
          ? await preferences.remove(fontPreferenceKey)
          : await preferences.setString(fontPreferenceKey, font.id);
      if (!saved) throw StateError('Font preference write failed');
      if (_isStaleFontRequest(request)) return;
      _fontId = font?.id;
    } catch (_) {
      if (!_isStaleFontRequest(request)) {
        _fontError = '字体切换失败，请重试';
      }
    } finally {
      if (!_isStaleFontRequest(request)) notifyListeners();
    }
  }

  Future<void> downloadAndApplyFont(OpenSourceFont font) async {
    if (_disposed || _downloadingFontId != null) return;
    final request = ++_fontRequest;
    final token = _downloadToken = CancelToken();
    _downloadingFontId = font.id;
    _downloadProgress = 0;
    _fontError = null;
    notifyListeners();
    var downloaded = false;
    try {
      await _fontService.downloadFont(
        font,
        cancelToken: token,
        onProgress: (p) {
          if (!_isStaleFontRequest(request)) {
            _downloadProgress = p;
            notifyListeners();
          }
        },
      );
      downloaded = true;
      if (_isStaleFontRequest(request)) return;
      _downloadedFonts = {..._downloadedFonts, font.id};
      final preferences = await _preferences();
      if (!await preferences.setString(fontPreferenceKey, font.id)) {
        throw StateError('Font preference write failed');
      }
      if (_isStaleFontRequest(request)) return;
      _fontId = font.id;
    } catch (_) {
      if (!_isStaleFontRequest(request)) {
        _fontError = downloaded
            ? '${font.name} 已下载，但偏好保存失败，请重试'
            : '${font.name} 下载失败，请检查网络后重试';
      }
    } finally {
      if (identical(_downloadToken, token)) _downloadToken = null;
      _downloadingFontId = null;
      _downloadProgress = 0;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> deleteFont(OpenSourceFont font) async {
    if (_disposed || _downloadingFontId != null) return;
    final request = ++_fontRequest;
    _fontError = null;
    try {
      await _fontService.deleteFont(font);
      if (_isStaleFontRequest(request)) return;
      _downloadedFonts = {..._downloadedFonts}..remove(font.id);
      if (_fontId == font.id) {
        final preferences = await _preferences();
        if (!await preferences.remove(fontPreferenceKey)) {
          throw StateError('Font preference clear failed');
        }
        if (_isStaleFontRequest(request)) return;
        _fontId = null;
      }
    } catch (_) {
      if (!_isStaleFontRequest(request)) {
        _fontError = '${font.name} 删除失败，请重试';
      }
    } finally {
      if (!_isStaleFontRequest(request)) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _fontRequest++;
    _downloadToken?.cancel();
    super.dispose();
  }
}
