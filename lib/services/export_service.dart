import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';
import '../models/note_item.dart';
import '../utils/date_format.dart';
import 'database.dart';
import 'export_snapshot.dart';
import 'export_writer.dart';

List<String> _decodeExportTags(Object? raw) {
  if (raw is! String || raw.isEmpty) return const [];
  return (jsonDecode(raw) as List).cast<String>()..sort();
}

String _formatInlineTags(Object? raw) {
  final tags = _decodeExportTags(raw);
  if (tags.isEmpty) return '';
  return ' ${tags.map((t) => '#${t.replaceAll(RegExp(r'\s+'), '_')}').join(' ')}';
}

String _formatEntryLine(Map<String, Object?> row) {
  final inlineTags = _formatInlineTags(row['tags']);
  final content = '${row['content'] ?? ''}'
      .replaceAll('\r\n', '\n')
      .replaceAll('\n', '\n  ');
  return '- ${row['source'] == 'bookmark' ? '📝' : '💭'} $content$inlineTags\n';
}

String _formatBatch(Map<String, dynamic> input) {
  final out = StringBuffer();
  String? chapter = input['chapter'] as String?;
  int? book = input['book'] as int?;
  for (final row in input['rows'] as List<Map<String, dynamic>>) {
    if (row['book_position'] != book) {
      book = row['book_position'] as int;
      chapter = null;
      final rawTitle = row['title'] as String?;
      final title = (rawTitle == null || rawTitle.isEmpty) ? '未知书籍' : rawTitle;
      out.write('\n\n## 📖 $title\n\n');
    }
    final ch = row['chapter_title'] as String? ?? '';
    if (ch.isNotEmpty && ch != chapter) {
      chapter = ch;
      out.write('\n**$ch**\n\n');
    }
    out.write(_formatEntryLine(row));
  }
  return jsonEncode({'text': out.toString(), 'chapter': chapter, 'book': book});
}

class _ExportGuard {
  Object? failure;
  StackTrace? failureStack;

  void record(Object error, StackTrace stack) {
    failure ??= error;
    failureStack ??= stack;
  }

  Future<void> clean(Future<void> Function() action) async {
    try {
      await action();
    } catch (error, stack) {
      record(error, stack);
    }
  }
}

class VaultExportResult {
  final int books;
  final int entries;
  final String directoryPath;

  const VaultExportResult({
    required this.books,
    required this.entries,
    required this.directoryPath,
  });

  String get summary => '已按书导出 $books 本书（共 $entries 条）';
}

class ExportService {
  static final _snapshots = <ExportSnapshot>{};
  static final _writers = <ExportWriter>{};
  static final _failedCardExports = <String>{};

  /// Keep failed deletions reachable so the next export/logout can retry them.
  static Future<void> removeCardExports(Iterable<String> paths) async {
    Object? failure;
    StackTrace? failureStack;
    for (final path in paths.toList()) {
      try {
        await _deleteIfPresent(File(path));
        _failedCardExports.remove(path);
      } catch (error, stack) {
        _failedCardExports.add(path);
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }

  static Future<void> retryFailedCardExports() =>
      removeCardExports(_failedCardExports.toList());

  static Future<void> _deleteIfPresent(FileSystemEntity entry,
      {bool recursive = false}) async {
    try {
      await entry.delete(recursive: recursive);
    } on FileSystemException {
      // Export completion and logout can clean the same task concurrently.
      if (await FileSystemEntity.type(entry.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        rethrow;
      }
    }
  }

  static Future<void> clearLocalExports() async {
    Object? failure;
    StackTrace? failureStack;
    Future<void> clean(Future<void> Function() action) async {
      try {
        await action();
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }

    // Release failed captures and readers before deleting files on Windows.
    await clean(retryFailedCardExports);
    await clean(ExportSnapshot.releaseAttachments);
    for (final snapshot in _snapshots.toList()) {
      await clean(() async {
        await snapshot.close();
        _snapshots.remove(snapshot);
      });
    }
    for (final writer in _writers.toList()) {
      await clean(writer.close);
    }
    final visited = <String>{};
    for (final locate in [
      getApplicationDocumentsDirectory,
      getTemporaryDirectory
    ]) {
      await clean(() async {
        final directory = await locate();
        if (!visited.add(directory.absolute.path) ||
            !await directory.exists()) {
          return;
        }
        await for (final entry in directory.list(followLinks: false)) {
          final name = p.basename(entry.path);
          if (entry is Directory && name.startsWith('.weread-export-')) {
            await clean(() => _deleteIfPresent(entry, recursive: true));
            continue;
          }
          if (entry is File &&
              (RegExp(r'^微信读书笔记_(?:[0-9]+|[0-9]{8}_[0-9]{6}_[a-f0-9]{32})\.md$')
                      .hasMatch(name) ||
                  RegExp(r'^weread_card_[0-9]+(?:(?:_[a-f0-9]{32})?_[0-9]+)?\.png$')
                      .hasMatch(name) ||
                  RegExp(r'^readamber_backup_[0-9]{8}_[0-9]{6}\.json$')
                      .hasMatch(name) ||
                  name.startsWith('readamber_share_'))) {
            await clean(() => _deleteIfPresent(entry));
          }
        }
      });
    }
    if (failure != null) Error.throwWithStackTrace(failure!, failureStack!);
  }

  static String _escapeYaml(String value) => jsonEncode(value);

  static final _windowsReservedName = RegExp(
    r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)',
    caseSensitive: false,
  );

  static void _writeObsidianFrontmatter(
    ExportWriter sink,
    String formattedTime, {
    String? title,
    String author = '',
    int progress = 0,
    Iterable<String> extraTags = const [],
  }) {
    sink.write('---\n');
    sink.write('source: ReadAmber\n');
    sink.write('exported_at: "$formattedTime"\n');
    if (title != null) {
      sink.write('title: ${_escapeYaml(title)}\n');
      sink.write('author: ${_escapeYaml(author)}\n');
      sink.write('progress: $progress%\n');
    }
    final tags = <String>{'weread', 'reading-notes', ...extraTags};
    sink.write('tags:\n');
    for (final tag in tags) {
      sink.write('  - ${_escapeYaml(tag)}\n');
    }
    sink.write('---\n\n');
  }

  static String _sanitizeFileName(String raw, String bookId) {
    final cleaned = raw
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]+'), '_')
        .trim()
        .replaceAll(RegExp(r'^\.+|\.+$'), '');
    if (cleaned.isEmpty) return 'book_$bookId';
    final truncated = String.fromCharCodes(cleaned.runes.take(80));
    return _windowsReservedName.hasMatch(truncated) ? '_$truncated' : truncated;
  }

  static Future<String> exportToMarkdown({
    String? bookId,
    String query = '',
    ReadingFilter filter = ReadingFilter.all,
    String? tag,
    bool obsidianFrontmatter = false,
  }) async {
    final db = DatabaseService.instance;
    Directory? staging;
    Directory? snapshotDirectory;
    ExportSnapshot? snapshot;
    File? output;
    final guard = _ExportGuard();

    try {
      final temporary = await getTemporaryDirectory();
      db.requireActive();
      Map<String, dynamic>? bookMeta;
      List<String> extraTags = const [];
      if (obsidianFrontmatter) {
        if (bookId != null) {
          bookMeta = await db.getBook(bookId);
          db.requireActive();
        }
        extraTags = tag != null
            ? [tag]
            : await db.getReadingTags(bookId: bookId);
        db.requireActive();
      }
      snapshotDirectory =
          await temporary.createTemp('.weread-export-snapshot-');
      snapshot = await ExportSnapshot.capture(
        db,
        p.join(snapshotDirectory.path, 'snapshot.db'),
        bookId: bookId,
        query: query,
        filter: filter,
        tag: tag,
      );
      _snapshots.add(snapshot);
      db.requireActive();
      final now = DateTime.now();
      final dir = await getApplicationDocumentsDirectory();
      db.requireActive();
      final random = Random.secure();
      final taskId = List.generate(
              16, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'))
          .join();
      final file = output = File(
          '${dir.path}/微信读书笔记_${ReadAmberDateFormat.formatFileStamp(now)}_$taskId.md');
      staging = await dir.createTemp('.weread-export-');
      db.requireActive();
      final pending = File('${staging.path}/notes.md');
      final sink = ExportWriter(pending.openWrite(encoding: utf8));
      _writers.add(sink);
      try {
        final formattedTime = ReadAmberDateFormat.formatDateTime(now);
        if (obsidianFrontmatter) {
          _writeObsidianFrontmatter(
            sink,
            formattedTime,
            title: bookMeta?['title'] as String?,
            author: bookMeta?['author'] as String? ?? '',
            progress: bookMeta?['progress'] as int? ?? 0,
            extraTags: extraTags,
          );
        }
        sink.write('# 📚 微信读书笔记\n\n导出时间: $formattedTime\n');
        String? chapter;
        int? book;
        var after = 0;
        while (true) {
          db.requireActive();
          final rows = await snapshot.readPage(after: after);
          db.requireActive();
          if (rows.isEmpty) break;
          final formatted = jsonDecode(await compute(_formatBatch, {
            'rows': rows,
            'chapter': chapter,
            'book': book
          })) as Map<String, dynamic>;
          db.requireActive();
          sink.write(formatted['text']);
          chapter = formatted['chapter'] as String?;
          book = formatted['book'] as int?;
          after = rows.last['position'] as int;
          await sink.flush();
        }
        await sink.flush();
        db.requireActive();
      } catch (error, stack) {
        guard.record(error, stack);
      } finally {
        await guard.clean(sink.close);
        _writers.remove(sink);
      }
      if (guard.failure != null) {
        Error.throwWithStackTrace(guard.failure!, guard.failureStack!);
      }
      db.requireActive();
      // Both files are on the same filesystem: publish only the complete file.
      await pending.rename(file.path);
      db.requireActive();
    } catch (error, stack) {
      guard.record(error, stack);
    }
    // Cleanup can fail or yield to logout. Do not publish a success until all
    // resources are released and the owning session has been checked again.
    await guard.clean(() async {
      await snapshot?.close();
      _snapshots.remove(snapshot);
    });
    if (staging != null) {
      await guard.clean(() => _deleteIfPresent(staging!, recursive: true));
    }
    if (snapshotDirectory != null) {
      await guard
          .clean(() => _deleteIfPresent(snapshotDirectory!, recursive: true));
    }
    if (!db.isActive) {
      guard.record(StateError('账号会话已结束'), StackTrace.current);
    }
    if (guard.failure != null) {
      // A rename may have completed before reporting an error. Roll back only
      // this task's unique output; cleanup failures must not hide its cause.
      if (output != null) await guard.clean(() => _deleteIfPresent(output!));
      Error.throwWithStackTrace(guard.failure!, guard.failureStack!);
    }
    return output!.path;
  }

  /// 按书拆分导出为独立的 Obsidian Markdown 文件到指定目录（原子替换，带 YAML Frontmatter 与标签）。
  static Future<VaultExportResult> exportBooksToDirectory(
    String directoryPath, {
    bool obsidianFrontmatter = true,
    String query = '',
    ReadingFilter filter = ReadingFilter.all,
    String? tag,
  }) async {
    if (directoryPath.startsWith('content://')) {
      throw UnsupportedError('当前平台目录路径不可直接写入，请使用「导出 Obsidian Markdown」分享保存');
    }
    final db = DatabaseService.instance;
    final targetDir = Directory(directoryPath);
    Directory? staging;
    Directory? snapshotDirectory;
    ExportSnapshot? snapshot;
    ExportWriter? activeWriter;
    final guard = _ExportGuard();
    var bookCount = 0;
    var entryCount = 0;

    try {
      await targetDir.create(recursive: true);
      final temporary = await getTemporaryDirectory();
      db.requireActive();
      snapshotDirectory =
          await temporary.createTemp('.weread-export-snapshot-');
      snapshot = await ExportSnapshot.capture(
        db,
        p.join(snapshotDirectory.path, 'snapshot.db'),
        query: query,
        filter: filter,
        tag: tag,
      );
      _snapshots.add(snapshot);
      db.requireActive();
      staging = await targetDir.createTemp('.weread-export-');
      final formattedTime = ReadAmberDateFormat.formatDateTime(DateTime.now());
      final usedNames = <String>{};
      int? currentBookPos;
      File? pendingFile;
      String? finalFilePath;
      String? chapter;

      Future<void> commitCurrentBook() async {
        final writer = activeWriter;
        if (writer == null) return;
        await writer.flush();
        await writer.close();
        _writers.remove(writer);
        activeWriter = null;
        db.requireActive();
        final destination = File(finalFilePath!);
        await _deleteIfPresent(destination);
        await pendingFile!.rename(destination.path);
        bookCount++;
      }

      var after = 0;
      while (true) {
        db.requireActive();
        final rows = await snapshot.readPage(after: after);
        db.requireActive();
        if (rows.isEmpty) break;
        for (final row in rows) {
          final pos = row['book_position'] as int;
          if (pos != currentBookPos) {
            await commitCurrentBook();
            currentBookPos = pos;
            chapter = null;
            final bookId = row['book_id'] as String;
            final rawTitle = row['title'] as String? ?? '';
            final title =
                rawTitle.trim().isNotEmpty ? rawTitle : 'book_$bookId';
            final baseName = _sanitizeFileName(title, bookId);
            final safeBookId =
                bookId.replaceAll(RegExp(r'[^0-9A-Za-z_-]+'), '_');
            var candidate = baseName;
            if (!usedNames.add(candidate.toLowerCase())) {
              candidate = '${baseName}_$safeBookId';
              var suffix = 2;
              while (!usedNames.add(candidate.toLowerCase())) {
                candidate = '${baseName}_${safeBookId}_${suffix++}';
              }
            }
            final fileName = '$candidate.md';
            finalFilePath = p.join(targetDir.path, fileName);
            pendingFile = File(p.join(staging.path, 'book_$pos.md'));
            final writer = ExportWriter(pendingFile.openWrite(encoding: utf8));
            activeWriter = writer;
            _writers.add(writer);
            if (obsidianFrontmatter) {
              _writeObsidianFrontmatter(
                writer,
                formattedTime,
                title: title,
                author: row['author'] as String,
                progress: row['progress'] as int,
                extraTags: _decodeExportTags(row['book_tags']),
              );
            }
            writer.write('# 📖 $title\n\n导出时间: $formattedTime\n\n');
          }
          final ch = row['chapter_title'] as String? ?? '';
          if (ch.isNotEmpty && ch != chapter) {
            chapter = ch;
            activeWriter!.write('\n## $ch\n\n');
          }
          activeWriter!.write(_formatEntryLine(row));
          entryCount++;
        }
        after = rows.last['position'] as int;
      }
      await commitCurrentBook();
    } catch (error, stack) {
      guard.record(error, stack);
    }
    final dangling = activeWriter;
    if (dangling != null) {
      await guard.clean(dangling.close);
      _writers.remove(dangling);
    }
    await guard.clean(() async {
      await snapshot?.close();
      _snapshots.remove(snapshot);
    });
    if (staging != null) {
      await guard.clean(() => _deleteIfPresent(staging!, recursive: true));
    }
    if (snapshotDirectory != null) {
      await guard
          .clean(() => _deleteIfPresent(snapshotDirectory!, recursive: true));
    }
    if (!db.isActive) {
      guard.record(StateError('账号会话已结束'), StackTrace.current);
    }
    if (guard.failure != null) {
      Error.throwWithStackTrace(guard.failure!, guard.failureStack!);
    }
    return VaultExportResult(
      books: bookCount,
      entries: entryCount,
      directoryPath: targetDir.path,
    );
  }

  static Future<void> exportAndShare({
    String? bookId,
    String query = '',
    ReadingFilter filter = ReadingFilter.all,
    String? tag,
    bool obsidianFrontmatter = false,
  }) async {
    final db = DatabaseService.instance;
    final path = await exportToMarkdown(
      bookId: bookId,
      query: query,
      filter: filter,
      tag: tag,
      obsidianFrontmatter: obsidianFrontmatter,
    );
    db.requireActive();
    await Share.shareXFiles([XFile(path)], text: '微信读书笔记导出');
  }
}
