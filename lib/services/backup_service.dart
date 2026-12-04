import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import '../models/ai_summary.dart';
import '../utils/date_format.dart';
import 'database.dart';
import 'file_action_service.dart';
import 'sync_service.dart';

class BackupRestoreResult {
  final int books;
  final int bookmarks;
  final int notes;
  final int summaries;

  const BackupRestoreResult({
    required this.books,
    required this.bookmarks,
    required this.notes,
    required this.summaries,
  });

  String get summary =>
      '已恢复 $books 本书、$bookmarks 条划线、$notes 条笔记、$summaries 条摘要';
}

/// 本地 JSON 完整备份与恢复服务（保留收藏状态、标签、回顾进度、阅读洞察与 AI 摘要历史）。
abstract final class BackupService {
  static const int currentVersion = 1;

  static Future<String> buildBackupJson(DatabaseService db) async {
    db.requireActive();
    final books = await db.getAllBooks();
    final bookmarks = await db.getAllBookmarks(limit: 1000000);
    final notes = await db.getAllNotes(limit: 1000000);
    final summaries = await db.getSummaries();
    final preferences = await db.getReadingPreferences();
    db.requireActive();
    return jsonEncode({
      'version': currentVersion,
      'exportedAt': DateTime.now().millisecondsSinceEpoch,
      'books': books,
      'bookmarks': bookmarks,
      'notes': notes,
      'summaries': summaries.reversed.map((s) => s.toJson()).toList(),
      ...preferences,
    });
  }

  static Future<String> exportBackupFile({DatabaseService? database}) async {
    final db = database ?? DatabaseService.instance;
    final payload = await buildBackupJson(db);
    final dir = await getApplicationDocumentsDirectory();
    db.requireActive();
    final stamp = ReadAmberDateFormat.formatFileStamp(DateTime.now());
    final target = File(p.join(dir.path, 'readamber_backup_$stamp.json'));
    final staging = await dir.createTemp('.weread-export-');
    try {
      final staged = File(p.join(staging.path, 'backup.json'));
      await staged.writeAsString(payload);
      db.requireActive();
      if (await target.exists()) await target.delete();
      await staged.rename(target.path);
      return target.path;
    } finally {
      if (await staging.exists()) await staging.delete(recursive: true);
    }
  }

  static Future<void> exportAndShare({DatabaseService? database}) async {
    final db = database ?? DatabaseService.instance;
    final path = await exportBackupFile(database: db);
    db.requireActive();
    await Share.shareXFiles([XFile(path)], text: '阅珀 ReadAmber 完整数据备份');
  }

  /// 将完整 JSON 备份直接另存为用户选择的本地文件路径；取消或走系统分享返回 null。
  static Future<String?> saveBackupToFile({DatabaseService? database}) async {
    final db = database ?? DatabaseService.instance;
    final payload = await buildBackupJson(db);
    final stamp = ReadAmberDateFormat.formatFileStamp(DateTime.now());
    final savedPath = await FileActionService.saveJsonFile(
      'readamber_backup_$stamp.json',
      payload,
    );
    db.requireActive();
    return savedPath;
  }

  static Future<BackupRestoreResult> restoreFromJson(
    String jsonText, {
    DatabaseService? database,
  }) async {
    final db = database ?? DatabaseService.instance;
    db.requireActive();
    final decoded = jsonDecode(jsonText);
    if (decoded is! Map<String, dynamic> ||
        decoded['version'] != currentVersion) {
      throw const FormatException('不支持的备份文件格式或版本');
    }
    final books = _validateRows(
      _castRows(decoded['books']),
      requiredStrings: const ['book_id', 'title'],
      label: 'books',
    );
    final bookmarks = _validateRows(
      _castRows(decoded['bookmarks']),
      requiredStrings: const ['bookmark_id', 'book_id'],
      label: 'bookmarks',
    );
    final notes = _validateRows(
      _castRows(decoded['notes']),
      requiredStrings: const ['note_id', 'book_id'],
      label: 'notes',
    );
    final summaries = <AISummary>[];
    for (final raw in _castRows(decoded['summaries'])) {
      try {
        summaries.add(AISummary.fromJson(raw));
      } catch (_) {
        throw const FormatException('备份中的 AI 摘要格式无效');
      }
    }
    final cardBookTitles = _validateRows(
      _castRows(decoded['cardBookTitles']),
      requiredStrings: const ['book_id', 'title'],
      label: 'cardBookTitles',
    );
    final readingTags = _validateRows(
      _castRows(decoded['readingTags']),
      requiredStrings: const ['source', 'item_id', 'book_id', 'tag'],
      label: 'readingTags',
    );
    final readingReviews = _validateRows(
      _castRows(decoded['readingReviews']),
      requiredStrings: const ['source', 'item_id', 'book_id'],
      requiredInts: const ['reviewed_at'],
      label: 'readingReviews',
    );
    final readingInsights = _validateRows(
      _castRows(decoded['readingInsights']),
      requiredStrings: const ['key', 'content'],
      requiredInts: const ['updated_at'],
      label: 'readingInsights',
    );

    final restoredSummaries = await db.restoreBackup(
      books: books,
      bookmarks: bookmarks,
      notes: notes,
      summaries: summaries,
      cardBookTitles: cardBookTitles,
      readingTags: readingTags,
      readingReviews: readingReviews,
      readingInsights: readingInsights,
    );
    db.requireActive();
    SyncService.changes.publish(db, kind: SyncChangeKind.all);
    return BackupRestoreResult(
      books: books.length,
      bookmarks: bookmarks.length,
      notes: notes.length,
      summaries: restoredSummaries,
    );
  }

  static List<Map<String, dynamic>> _validateRows(
    List<Map<String, dynamic>> rows, {
    List<String> requiredStrings = const [],
    List<String> requiredInts = const [],
    required String label,
  }) {
    for (final row in rows) {
      for (final field in requiredStrings) {
        final value = row[field];
        if (value is! String || value.isEmpty) {
          throw FormatException('备份字段 $label.$field 无效');
        }
      }
      for (final field in requiredInts) {
        if (row[field] is! int) {
          throw FormatException('备份字段 $label.$field 无效');
        }
      }
    }
    return rows;
  }

  static List<Map<String, dynamic>> _castRows(Object? value) {
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((m) => Map<String, dynamic>.from(m))
        .toList();
  }
}
