import 'dart:async';
import 'package:sqflite/sqflite.dart';
import '../models/note_item.dart';
import 'database.dart';

/// An immutable, disk-backed export snapshot. Only one page crosses into Dart.
class ExportSnapshot {
  static const pageSize = 500;
  static Future<void> _captureQueue = Future<void>.value();
  static const _schema = 'weread_export_snapshot';
  static final _attached = <Database>{};
  final String path;
  Future<Database>? _opening;
  Future<void>? _closing;
  bool _closed = false;

  ExportSnapshot._(this.path);

  static Future<void> _detach(Database db) async {
    if (db.isOpen) await db.execute('DETACH DATABASE $_schema');
    _attached.remove(db);
  }

  static Future<void> _releaseAttachments() async {
    Object? failure;
    StackTrace? failureStack;
    for (final db in _attached.toList()) {
      try {
        await _detach(db);
      } catch (error, stack) {
        failure ??= error;
        failureStack ??= stack;
      }
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
  }

  /// Failed DETACH operations retain the connection until cleanup succeeds.
  /// Queue cleanup with captures so it cannot detach an in-progress snapshot.
  static Future<void> releaseAttachments() async {
    final previous = _captureQueue;
    final done = Zone.root.run(Completer<void>.new);
    _captureQueue = done.future;
    try {
      await previous;
      await _releaseAttachments();
    } finally {
      done.complete();
    }
  }

  static Future<ExportSnapshot> capture(
    DatabaseService owner,
    String path, {
    String? bookId,
    String query = '',
    ReadingFilter filter = ReadingFilter.all,
    String? tag,
  }) async {
    // Attach/detach is connection-scoped. Serialize captures so concurrent
    // exports cannot exhaust SQLite's attached-database limit.
    final previous = _captureQueue;
    final done = Zone.root.run(Completer<void>.new);
    _captureQueue = done.future;
    try {
      await previous;
      await _releaseAttachments();
      owner.requireActive();
      final db = await owner.database;
      owner.requireActive();
      const schema = _schema;
      final clauses = <String>[];
      final filterArgs = <Object?>[];
      if (bookId != null) {
        clauses.add('book_id = ?');
        filterArgs.add(bookId);
      }
      if (query.isNotEmpty) {
        final escaped = query
            .replaceAll('\\', '\\\\')
            .replaceAll('%', '\\%')
            .replaceAll('_', '\\_');
        clauses.add(
          "(content LIKE ? ESCAPE '\\' OR book_title LIKE ? ESCAPE '\\' OR chapter_title LIKE ? ESCAPE '\\')",
        );
        filterArgs.addAll(List.filled(3, '%$escaped%'));
      }
      if (filter == ReadingFilter.notes) clauses.add("source = 'note'");
      if (filter == ReadingFilter.favorites) clauses.add('is_fav = 1');
      if (tag != null) {
        clauses.add(
          "source || ':' || id IN (SELECT source || ':' || item_id FROM main.reading_tags WHERE tag = ?)",
        );
        filterArgs.add(tag);
      }
      final whereSql = clauses.isEmpty ? '' : 'WHERE ${clauses.join(' AND ')}';
      const unified = '''
        SELECT book_id, bookmark_id AS id, book_title, mark_text AS content,
          chapter_title, created_at, is_fav, 0 AS priority, 'bookmark' AS source
        FROM main.bookmarks
        UNION ALL
        SELECT book_id, note_id AS id, book_title, content,
          chapter_title, created_at, is_fav, 1 AS priority, 'note' AS source
        FROM main.notes
      ''';
      await db.execute('ATTACH DATABASE ? AS $schema', [path]);
      _attached.add(db);
      try {
        await db.transaction((txn) async {
          // CTAS assigns ascending rowids in SELECT order. These tables are
          // never modified after capture, making rowid a stable paging cursor.
          // https://www.sqlite.org/lang_createtable.html#createtableas
          await txn.execute('''
            CREATE TABLE $schema.books AS
            SELECT book_id, MIN(priority) AS priority,
              COALESCE(MAX(CASE WHEN priority = 0 THEN created_at END), MAX(created_at)) AS newest
            FROM ($unified) AS i
            $whereSql
            GROUP BY book_id ORDER BY priority, newest DESC, book_id DESC
          ''', filterArgs);
          if ((await txn.rawQuery('SELECT 1 FROM $schema.books LIMIT 1'))
              .isEmpty) {
            throw Exception('暂无数据可导出');
          }
          await txn
              .execute('CREATE INDEX $schema.export_book_id ON books(book_id)');
          await txn.execute('ALTER TABLE $schema.books ADD COLUMN title TEXT');
          await txn.execute('''
            UPDATE $schema.books SET title = CASE
              WHEN EXISTS (SELECT 1 FROM main.bookmarks WHERE book_id = books.book_id)
              THEN (SELECT book_title FROM main.bookmarks WHERE book_id = books.book_id
                ORDER BY created_at DESC, bookmark_id DESC LIMIT 1)
              ELSE (SELECT book_title FROM main.notes WHERE book_id = books.book_id
                ORDER BY created_at DESC, note_id DESC LIMIT 1)
              END
          ''');
          await txn.execute('ALTER TABLE $schema.books ADD COLUMN author TEXT');
          await txn
              .execute('ALTER TABLE $schema.books ADD COLUMN progress INTEGER');
          await txn
              .execute('ALTER TABLE $schema.books ADD COLUMN book_tags TEXT');
          await txn.execute('''
            UPDATE $schema.books SET
              author = COALESCE((SELECT author FROM main.books WHERE book_id = books.book_id), ''),
              progress = COALESCE((SELECT progress FROM main.books WHERE book_id = books.book_id), 0),
              book_tags = (
                SELECT '[' || group_concat(DISTINCT t.encoded_tag) || ']'
                FROM (SELECT * FROM ($unified) $whereSql) AS e
                JOIN main.reading_tags AS t
                  ON t.source = e.source AND t.item_id = e.id AND t.book_id = e.book_id
                WHERE e.book_id = books.book_id
              )
          ''', filterArgs);
          await txn.execute('''
            CREATE TABLE $schema.entries AS
            SELECT b.rowid AS book_position, i.book_id, i.id AS item_id,
              i.content, i.chapter_title, i.source,
              (SELECT '[' || group_concat(t.encoded_tag) || ']'
                FROM main.reading_tags AS t
                WHERE t.source = i.source AND t.item_id = i.id AND t.book_id = i.book_id) AS tags
            FROM (SELECT * FROM ($unified) $whereSql) AS i
            JOIN $schema.books AS b ON b.book_id = i.book_id
            ORDER BY b.rowid, i.created_at ASC, i.source ASC, i.id DESC
          ''', filterArgs);
          owner.requireActive();
        });
      } finally {
        // Session shutdown may have closed the connection after the capture.
        try {
          await _detach(db);
        } catch (_) {
          if (owner.isActive) rethrow;
        }
      }
      owner.requireActive();
      return ExportSnapshot._(path);
    } finally {
      done.complete();
    }
  }

  Future<List<Map<String, Object?>>> readPage({int after = 0}) async {
    if (_closed) throw StateError('导出快照已关闭');
    final opening =
        _opening ??= openReadOnlyDatabase(path, singleInstance: false);
    final Database db;
    try {
      db = await opening;
    } catch (_) {
      if (identical(_opening, opening)) _opening = null;
      rethrow;
    }
    if (_closed) throw StateError('导出快照已关闭');
    return db.rawQuery('''
      SELECT e.rowid AS position, e.book_position, b.book_id, e.content,
        e.chapter_title, e.source, e.tags, b.title, b.author, b.progress, b.book_tags
      FROM entries AS e JOIN books AS b ON b.rowid = e.book_position
      WHERE e.rowid > ? ORDER BY e.rowid LIMIT ?
    ''', [after, pageSize]);
  }

  Future<void> close() =>
      _closing ??= _close().whenComplete(() => _closing = null);

  Future<void> _close() async {
    _closed = true;
    final opening = _opening;
    if (opening == null) return;
    final Database db;
    try {
      db = await opening;
    } catch (_) {
      return;
    }
    if (db.isOpen) await db.close();
    _opening = null;
  }
}
