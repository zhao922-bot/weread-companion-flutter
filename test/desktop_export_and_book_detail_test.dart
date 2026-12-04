import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:weread_companion/models/book.dart';
import 'package:weread_companion/models/bookmark.dart';
import 'package:weread_companion/pages/book_detail_page.dart';
import 'package:weread_companion/pages/cards_page.dart';
import 'package:weread_companion/pages/notes_page.dart';
import 'package:weread_companion/providers/app_config_provider.dart';
import 'package:weread_companion/providers/notes_provider.dart';
import 'package:weread_companion/services/backup_service.dart';
import 'package:weread_companion/services/card_image_renderer.dart';
import 'package:weread_companion/services/config.dart';
import 'package:weread_companion/services/database.dart';
import 'package:weread_companion/services/export_service.dart';
import 'package:weread_companion/services/file_action_service.dart';
import 'package:weread_companion/widgets/reading_tag_widgets.dart';
import 'package:weread_companion/widgets/settings/backup_settings_section.dart';

import 'support/wait_until.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.path);
  final String path;
  @override
  Future<String?> getTemporaryPath() async => path;
  @override
  Future<String?> getApplicationDocumentsPath() async => path;
  @override
  Future<String?> getApplicationSupportPath() async => path;
}

class _FakeFileSelector extends FileSelectorPlatform {
  Future<XFile?> Function()? onOpenFile;
  Future<FileSaveLocation?> Function(SaveDialogOptions options)?
      onSaveLocation;
  Future<String?> Function(FileDialogOptions options)? onDirectoryPath;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) =>
      onOpenFile?.call() ?? Future.value(null);

  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) =>
      onSaveLocation?.call(options) ?? Future.value(null);

  @override
  Future<String?> getDirectoryPathWithOptions(FileDialogOptions options) =>
      onDirectoryPath?.call(options) ?? Future.value(null);
}

class _FakeAppConfigProvider extends AppConfigProvider {
  _FakeAppConfigProvider() : super(config: AppConfig());
  @override
  bool get isLoaded => true;
  @override
  bool get canBrowseLocal => true;
  @override
  bool get isLoggedIn => true;
}

class _FakeImage implements ui.Image {
  final Uint8List bytes;
  _FakeImage(this.bytes);

  @override
  Future<ByteData?> toByteData(
          {ui.ImageByteFormat format = ui.ImageByteFormat.rawRgba}) async =>
      ByteData.sublistView(bytes);

  @override
  void dispose() {}

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeRenderer extends CardImageRenderer {
  int captures = 0;

  @override
  Future<ui.Image> capture(
      CardRenderBoundary boundary, Rect region, double ratio) async {
    captures++;
    return _FakeImage(Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, captures]));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
  const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');

  late Directory dir;
  late DatabaseService db;
  late PathProviderPlatform originalPaths;
  late FileSelectorPlatform originalFileSelector;
  late _FakeFileSelector fakeSelector;
  late List<MethodCall> launcherCalls;
  late List<String> sharedPaths;

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('readamber-desktop-export-');
    await databaseFactoryFfiNoIsolate.setDatabasesPath(dir.path);
    databaseFactory = databaseFactoryFfiNoIsolate;
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(dir.path);
    originalFileSelector = FileSelectorPlatform.instance;
    fakeSelector = _FakeFileSelector();
    FileSelectorPlatform.instance = fakeSelector;
    SharedPreferences.setMockInitialValues({});
    launcherCalls = [];
    sharedPaths = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, (call) async {
      final args = call.arguments;
      if (args is Map && args['paths'] is List) {
        sharedPaths.addAll((args['paths'] as List).cast<String>());
      }
      return 'ok';
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, (call) async {
      launcherCalls.add(call);
      return true;
    });
    await DatabaseService.selectAccount('8801');
    db = DatabaseService.instance;
    await db.database;
  });

  tearDown(() async {
    await ExportService.clearLocalExports();
    await DatabaseService.endSession();
    PathProviderPlatform.instance = originalPaths;
    FileSelectorPlatform.instance = originalFileSelector;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, null);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });

  Future<void> clearSnackBars(WidgetTester tester) async {
    ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
        .clearSnackBars();
    await tester.pump();
  }

  group('FileActionService 与本地备份另存为', () {
    test('pickJsonFileText / pickDirectory / saveJsonFile / savePngFiles / openDirectory',
        () async {
      // Cancelled cases
      expect(await FileActionService.pickJsonFileText(), isNull);
      expect(await FileActionService.pickDirectory(), isNull);
      expect(await FileActionService.saveJsonFile('b.json', '{}'), isNull);
      expect(
          await FileActionService.savePngFiles('c.png', [
            [1, 2, 3]
          ]),
          isNull);

      // pickJsonFileText selected
      final sampleJson = File(p.join(dir.path, 'sample.json'));
      await sampleJson.writeAsString('{"version":1}');
      fakeSelector.onOpenFile = () async => XFile(sampleJson.path);
      expect(await FileActionService.pickJsonFileText(), '{"version":1}');

      // pickDirectory selected
      fakeSelector.onDirectoryPath = (_) async => dir.path;
      expect(await FileActionService.pickDirectory(), dir.path);

      // saveJsonFile with & without .json suffix
      final withExt = p.join(dir.path, 'explicit.json');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(withExt);
      expect(
          await FileActionService.saveJsonFile('explicit.json', '{"a":1}'),
          withExt);
      expect(await File(withExt).readAsString(), '{"a":1}');

      final withoutExt = p.join(dir.path, 'auto_ext');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(withoutExt);
      final savedAuto =
          await FileActionService.saveJsonFile('auto_ext.json', '{"a":2}');
      expect(savedAuto, '$withoutExt.json');
      expect(await File(savedAuto!).readAsString(), '{"a":2}');

      // savePngFiles single page with & without .png suffix
      final pngWithExt = p.join(dir.path, 'card.png');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(pngWithExt);
      final singleWithExt = await FileActionService.savePngFiles('card.png', [
        [1, 2, 3]
      ]);
      expect(singleWithExt, [pngWithExt]);
      expect(await File(pngWithExt).readAsBytes(), [1, 2, 3]);

      final pngNoExt = p.join(dir.path, 'card_noext');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(pngNoExt);
      final singleNoExt = await FileActionService.savePngFiles('card.png', [
        [4, 5]
      ]);
      expect(singleNoExt, ['$pngNoExt.png']);
      expect(await File('$pngNoExt.png').readAsBytes(), [4, 5]);

      // savePngFiles multi-page
      final multiTarget = p.join(dir.path, 'long_card.png');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(multiTarget);
      final multi = await FileActionService.savePngFiles('long_card.png', [
        [10],
        [20],
      ]);
      expect(multi, [
        p.join(dir.path, 'long_card_1.png'),
        p.join(dir.path, 'long_card_2.png'),
      ]);
      expect(await File(multi![0]).readAsBytes(), [10]);
      expect(await File(multi[1]).readAsBytes(), [20]);

      // openDirectory & openContainingDirectory
      expect(await FileActionService.openDirectory(dir.path), isTrue);
      expect(
          await FileActionService.openContainingDirectory(pngWithExt), isTrue);
      expect(launcherCalls.length, 2);
      expect(
        (launcherCalls.first.arguments as Map)['url'],
        Uri.directory(dir.path).toString(),
      );
      expect(
        (launcherCalls.last.arguments as Map)['url'],
        Uri.directory(dir.path).toString(),
      );

      // BackupService.saveBackupToFile cancelled & saved
      fakeSelector.onSaveLocation = null;
      expect(await BackupService.saveBackupToFile(database: db), isNull);

      final backupPath = p.join(dir.path, 'my_backup.json');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(backupPath);
      final actual = await BackupService.saveBackupToFile(database: db);
      expect(actual, backupPath);
      final decoded = jsonDecode(await File(backupPath).readAsString()) as Map;
      expect(decoded['version'], BackupService.currentVersion);
    });
  });

  group('ExportService 筛选导出、行内标签与按书 Obsidian 批量导出', () {
    Future<void> seedExportData() async {
      await db.insertBook({
        'book_id': 'b1',
        'title': '读 "深度" 工作',
        'author': '卡尔',
        'progress': 80,
        'updated_at': 100,
      });
      await db.insertBook({
        'book_id': 'b2',
        'title': '重名:书?',
        'author': '甲',
        'progress': 40,
        'updated_at': 90,
      });
      await db.insertBook({
        'book_id': 'b3',
        'title': '重名*书|',
        'author': '乙',
        'progress': 20,
        'updated_at': 80,
      });
      await db.insertBook({
        'book_id': 'b4',
        'title': '   ',
        'author': '',
        'progress': 0,
        'updated_at': 70,
      });
      await db.insertBook({
        'book_id': 'b5',
        'title': '...',
        'author': '',
        'progress': 0,
        'updated_at': 60,
      });
      await db.insertBookmark({
        'bookmark_id': 'bm1',
        'book_id': 'b1',
        'book_title': '读 "深度" 工作',
        'mark_text': '100%_深度专注\\核心',
        'chapter_title': '第一章',
        'created_at': 10,
        'is_fav': 1,
      });
      await db.insertNote({
        'note_id': 'n1',
        'book_id': 'b1',
        'book_title': '读 "深度" 工作',
        'content': '我的核心想法',
        'chapter_title': '第二章',
        'created_at': 20,
        'is_fav': 0,
      });
      await db.insertBookmark({
        'bookmark_id': 'bm2',
        'book_id': 'b2',
        'book_title': '重名:书?',
        'mark_text': '重名书一内容',
        'chapter_title': '序',
        'created_at': 15,
        'is_fav': 0,
      });
      await db.insertBookmark({
        'bookmark_id': 'bm3',
        'book_id': 'b3',
        'book_title': '重名*书|',
        'mark_text': '重名书二内容',
        'chapter_title': '',
        'created_at': 14,
        'is_fav': 0,
      });
      await db.insertBookmark({
        'bookmark_id': 'bm4',
        'book_id': 'b4',
        'book_title': '   ',
        'mark_text': '空白书名内容',
        'chapter_title': '',
        'created_at': 13,
        'is_fav': 0,
      });
      await db.insertBookmark({
        'bookmark_id': 'bm5',
        'book_id': 'b5',
        'book_title': '...',
        'mark_text': '纯点号书名内容',
        'chapter_title': '',
        'created_at': 12,
        'is_fav': 0,
      });
      final items = (await db.getReadingItems()).map(NoteItem.fromRow).toList();
      final bm1 = items.firstWhere((e) => e.id == 'bm1');
      final n1 = items.firstWhere((e) => e.id == 'n1');
      await db.setReadingTags(bm1, {'效率 提升', '必读'});
      await db.setReadingTags(n1, {'复盘'});
    }

    test('exportToMarkdown 支持筛选、行内标签与 Obsidian Frontmatter tags', () async {
      await seedExportData();

      // 单书 + Obsidian Frontmatter（自动汇总该书标签）
      final singlePath = await ExportService.exportToMarkdown(
        bookId: 'b1',
        obsidianFrontmatter: true,
      );
      final singleContent = await File(singlePath).readAsString();
      expect(singleContent, contains('title: "读 \\"深度\\" 工作"'));
      expect(singleContent, contains('author: "卡尔"'));
      expect(singleContent, contains('progress: 80%'));
      expect(singleContent, contains('- "效率 提升"'));
      expect(singleContent, contains('- "必读"'));
      expect(singleContent, contains('- "复盘"'));
      expect(singleContent, contains('#效率_提升'));
      expect(singleContent, contains('#必读'));
      expect(singleContent, contains('#复盘'));

      // 按 tag + query（含 % _ \）+ favorites 筛选
      final favTaggedPath = await ExportService.exportToMarkdown(
        query: '100%_深度专注\\',
        filter: ReadingFilter.favorites,
        tag: '必读',
        obsidianFrontmatter: true,
      );
      final favTagged = await File(favTaggedPath).readAsString();
      expect(favTagged, contains('- "必读"'));
      expect(favTagged, isNot(contains('- "复盘"')));
      expect(favTagged, contains('100%_深度专注\\核心'));
      expect(favTagged, isNot(contains('我的核心想法')));

      // 按 notes 类型筛选
      final notesOnlyPath = await ExportService.exportToMarkdown(
        filter: ReadingFilter.notes,
      );
      final notesOnly = await File(notesOnlyPath).readAsString();
      expect(notesOnly, contains('我的核心想法'));
      expect(notesOnly, isNot(contains('100%_深度专注\\核心')));
    });

    test('exportBooksToDirectory 按书拆分、冲突消歧、异常清理与会话中断', () async {
      await seedExportData();

      final vaultDir = p.join(dir.path, 'obsidian_vault');
      final result = await ExportService.exportBooksToDirectory(vaultDir);
      expect(result.books, 5);
      expect(result.entries, 6);
      expect(result.directoryPath, vaultDir);
      expect(result.summary, '已按书导出 5 本书（共 6 条）');

      final files = Directory(vaultDir)
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toSet();
      expect(files, contains('读 _深度_ 工作.md'));
      expect(files, contains('重名_书_.md'));
      expect(files, contains('重名_书__b3.md'));
      expect(files, contains('book_b4.md'));
      expect(files, contains('book_b5.md'));

      final book1 = await File(p.join(vaultDir, '读 _深度_ 工作.md')).readAsString();
      expect(book1, contains('source: ReadAmber'));
      expect(book1, contains('author: "卡尔"'));
      expect(book1, contains('## 第一章'));
      expect(book1, contains('## 第二章'));
      expect(book1, contains('#效率_提升'));
      expect(book1, contains('#复盘'));

      // 关闭 Frontmatter + 按标签筛选 + 原子覆盖已有文件
      final plainDir = p.join(dir.path, 'plain_vault');
      final plainResult = await ExportService.exportBooksToDirectory(
        plainDir,
        obsidianFrontmatter: false,
        tag: '复盘',
      );
      expect(plainResult.books, 1);
      expect(plainResult.entries, 1);
      final plainContent =
          await File(p.join(plainDir, '读 _深度_ 工作.md')).readAsString();
      expect(plainContent, isNot(contains('source: ReadAmber')));
      expect(plainContent, contains('我的核心想法'));

      // 无匹配数据抛错（staging == null, snapshotDirectory != null）
      await expectLater(
        ExportService.exportBooksToDirectory(
          p.join(dir.path, 'empty_vault'),
          query: '不存在的关键词',
        ),
        throwsA(isA<Exception>()),
      );

      // 目标路径被普通文件占用导致 create 失败（staging == null, snapshotDirectory == null）
      final blocker = File(p.join(dir.path, 'not_a_dir'));
      await blocker.writeAsString('block');
      await expectLater(
        ExportService.exportBooksToDirectory(blocker.path),
        throwsA(isA<FileSystemException>()),
      );

      // 超过单页 500 条并在分页写入中途关闭会话，覆盖 dangling writer 与 !db.isActive 清理
      await db.insertBookmarks([
        for (var i = 0; i < 510; i++)
          {
            'bookmark_id': 'bulk_$i',
            'book_id': 'b_bulk',
            'book_title': '超长书籍',
            'mark_text': '批量划线 $i',
            'chapter_title': '第1章',
            'created_at': 1000 + i,
          }
      ]);
      // 用 IOOverrides 在超长书（跨分页）打开 book_1.md 时触发会话结束，覆盖 dangling writer 与 !db.isActive 清理
      var ended = false;
      final sessionDir = p.join(dir.path, 'session_closed_vault');
      final nativeZone = Zone.current;
      await IOOverrides.runZoned(
        () async {
          await expectLater(
            ExportService.exportBooksToDirectory(sessionDir),
            throwsA(isA<StateError>()),
          );
        },
        createFile: (path) {
          if (!ended && path.endsWith('book_1.md')) {
            ended = true;
            unawaited(DatabaseService.endSession());
          }
          return nativeZone.run(() => File(path));
        },
      );
    });
  });

  group('BackupSettingsSection 桌面导出、另存与文件恢复', () {
    testWidgets('按书批量导出、本地另存与选择文件恢复全链路', (tester) async {
      final config = _FakeAppConfigProvider();
      addTearDown(config.dispose);
      await tester.runAsync(() async {
        await db.insertBook({
          'book_id': 'b1',
          'title': '设置备份书',
          'author': '作者',
          'progress': 50,
          'updated_at': 1,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '设置备份书',
          'mark_text': '设置页划线',
          'chapter_title': '一',
          'created_at': 10,
        });
      });

      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: config,
        child: const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: BackupSettingsSection()),
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // 1. 按书批量导出：取消 -> 成功 -> 打开文件夹
      fakeSelector.onDirectoryPath = (_) async => null;
      await tester.tap(find.text('按书批量导出到 Obsidian 目录'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已按书导出'), findsNothing);

      final vaultDir = p.join(dir.path, 'ui_vault');
      fakeSelector.onDirectoryPath = (_) async => vaultDir;
      await clearSnackBars(tester);
      await tester.tap(find.text('按书批量导出到 Obsidian 目录'));
      await pumpUntil(
        tester,
        () => find.text('已按书导出 1 本书（共 1 条）').evaluate().isNotEmpty,
        timeout: const Duration(seconds: 15),
      );
      await tester.tap(find.text('打开文件夹'));
      await tester.pump();
      expect(launcherCalls, isNotEmpty);

      // 2. 另存完整备份到本地文件：取消 -> 成功 -> 打开文件夹
      fakeSelector.onSaveLocation = (_) async => null;
      await clearSnackBars(tester);
      await tester.tap(find.text('另存完整备份到本地文件'));
      await pumpUntil(
        tester,
        () => tester
            .widget<ListTile>(find.ancestor(
                of: find.text('另存完整备份到本地文件'), matching: find.byType(ListTile)))
            .enabled,
      );
      expect(find.text('已保存完整 JSON 备份'), findsNothing);

      final savedBackup = p.join(dir.path, 'ui_backup.json');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(savedBackup);
      await clearSnackBars(tester);
      await tester.tap(find.text('另存完整备份到本地文件'));
      await pumpUntil(
        tester,
        () => find.text('已保存完整 JSON 备份').evaluate().isNotEmpty,
      );
      expect(File(savedBackup).existsSync(), isTrue);
      final beforeCalls = launcherCalls.length;
      await tester.tap(find.text('打开文件夹'));
      await tester.pump();
      expect(launcherCalls.length, beforeCalls + 1);

      // 3. 从 JSON 恢复备份：选择文件 -> 取消 -> 选择刚刚保存的文件恢复
      fakeSelector.onOpenFile = () async => null;
      await clearSnackBars(tester);
      await tester.tap(find.text('从 JSON 恢复备份'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('选择文件'));
      await tester.pumpAndSettle();
      expect(find.textContaining('已恢复'), findsNothing);

      fakeSelector.onOpenFile = () async => XFile(savedBackup);
      await clearSnackBars(tester);
      await tester.tap(find.text('从 JSON 恢复备份'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('选择文件'));
      await pumpUntil(
        tester,
        () => find.textContaining('已恢复 1 本书').evaluate().isNotEmpty,
      );
      expect(find.textContaining('已恢复 1 本书'), findsOneWidget);
    });
  });

  group('CardsPage 金句卡片本地保存', () {
    testWidgets('支持取消保存、单张保存与多张长图保存并打开文件夹', (tester) async {
      final renderer = _FakeRenderer();
      final shortQuote = Bookmark(
        bookmarkId: 'q1',
        bookId: 'b1',
        bookTitle: '金句书',
        markText: '简短金句',
        chapterTitle: '第一章',
        createdAt: 1,
      );
      final tallQuote = Bookmark(
        bookmarkId: 'q2',
        bookId: 'b1',
        bookTitle: '金句书',
        markText: List.filled(180, '这是一段很长的阅读摘录内容，用于测试多页长图切分保存。').join('\n'),
        chapterTitle: '第二章',
        createdAt: 2,
      );

      late Bookmark activeQuote;
      activeQuote = shortQuote;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showQuoteCardSheet(
                context,
                activeQuote,
                database: db,
                renderer: renderer,
              ),
              child: const Text('打开卡片'),
            ),
          ),
        ),
      ));

      final saveButton = find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '保存到本地');

      // 1. 打开短卡片：取消保存
      await tester.tap(find.text('打开卡片'));
      await tester.pumpAndSettle();
      await pumpUntil(
        tester,
        () =>
            saveButton.evaluate().isNotEmpty &&
            tester.widget<IconButton>(saveButton).onPressed != null,
      );
      fakeSelector.onSaveLocation = (_) async => null;
      await tester.tap(saveButton);
      await tester.pumpAndSettle();
      expect(find.text('卡片已保存到本地'), findsNothing);

      // 2. 单张保存成功 + 打开文件夹
      final cardPath = p.join(dir.path, 'saved_card.png');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(cardPath);
      await tester.tap(saveButton);
      await pumpUntil(
        tester,
        () => find.text('卡片已保存到本地').evaluate().isNotEmpty,
      );
      expect(File(cardPath).existsSync(), isTrue);
      final beforeCalls = launcherCalls.length;
      await tester.tap(find.text('打开文件夹'));
      await tester.pump();
      expect(launcherCalls.length, beforeCalls + 1);

      // 关闭弹窗并打开超长卡片（触发多页切分保存）
      Navigator.of(tester.element(find.byType(DraggableScrollableSheet))).pop();
      await tester.pumpAndSettle();

      activeQuote = tallQuote;
      final longCardPath = p.join(dir.path, 'tall_card.png');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(longCardPath);
      await clearSnackBars(tester);
      await tester.tap(find.text('打开卡片'));
      await tester.pumpAndSettle();
      await pumpUntil(
        tester,
        () =>
            saveButton.evaluate().isNotEmpty &&
            tester.widget<IconButton>(saveButton).onPressed != null,
      );
      await tester.tap(saveButton);
      await pumpUntil(
        tester,
        () => find.textContaining('张卡片到本地').evaluate().isNotEmpty,
      );
      expect(File(p.join(dir.path, 'tall_card_1.png')).existsSync(), isTrue);
      expect(File(p.join(dir.path, 'tall_card_2.png')).existsSync(), isTrue);
    });
  });

  group('BookDetailPage 标签筛选、金句卡片与 NotesPage 筛选导出', () {
    testWidgets('BookDetailPage 标签编辑、书内筛选、按书标签选择器与做成金句卡片',
        (tester) async {
      await tester.runAsync(() async {
        await db.insertBook({
          'book_id': 'b1',
          'title': '思考快与慢',
          'author': '卡尼曼',
          'progress': 60,
          'updated_at': 10,
        });
        await db.insertBook({
          'book_id': 'b2',
          'title': '其他书',
          'author': '别人',
          'progress': 10,
          'updated_at': 5,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '思考快与慢',
          'mark_text': '系统一与系统二',
          'chapter_title': '第一章',
          'created_at': 20,
          'is_fav': 1,
        });
        await db.insertNote({
          'note_id': 'n1',
          'book_id': 'b1',
          'book_title': '思考快与慢',
          'content': '我的未收藏想法',
          'chapter_title': '第二章',
          'created_at': 10,
          'is_fav': 0,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm_other',
          'book_id': 'b2',
          'book_title': '其他书',
          'mark_text': '别的书划线',
          'chapter_title': '序',
          'created_at': 5,
          'is_fav': 0,
        });
        final all = (await db.getReadingItems()).map(NoteItem.fromRow).toList();
        await db.setReadingTags(
            all.firstWhere((i) => i.id == 'bm_other'), {'他书专属标签'});
      });

      final book = Book(
        bookId: 'b1',
        title: '思考快与慢',
        author: '卡尼曼',
        progress: 60,
      );
      await tester.pumpWidget(MaterialApp(
        home: BookDetailPage(book: book, database: db),
      ));
      await pumpUntil(tester, () => find.text('2条').evaluate().isNotEmpty);

      // 1. 编辑标签并验证实时显示与持久化
      final tagBtn = find.byKey(const ValueKey('tags-bookmark:bm1'));
      await tester.ensureVisible(tagBtn);
      await tester.pumpAndSettle();
      expect(find.text('系统一与系统二'), findsOneWidget);
      await tester.tap(tagBtn);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '心理学');
      await tester.tap(find.text('保存'));
      await pumpUntil(tester, () => find.text('#心理学').evaluate().isNotEmpty);
      expect(find.text('#心理学'), findsOneWidget);

      // 2. 做成金句卡片
      final cardBtn = find.byKey(const ValueKey('card-bookmark:bm1'));
      await tester.tap(cardBtn);
      await tester.pumpAndSettle();
      expect(find.text('—— 思考快与慢'), findsOneWidget);
      Navigator.of(tester.element(find.byType(DraggableScrollableSheet))).pop();
      await tester.pumpAndSettle();

      // 3. 筛选：仅收藏（点击两次验证幂等）-> 全部 -> 按标签筛选（仅显示本书标签，不含他书专属标签）
      await tester.ensureVisible(find.text('仅收藏'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('仅收藏'));
      await pumpUntil(tester, () => find.text('1条').evaluate().isNotEmpty);
      expect(find.text('我的未收藏想法'), findsNothing);
      // 再次点击当前已选筛选，覆盖 _setFilter 早退分支
      await tester.tap(find.text('仅收藏'));
      await tester.pump();

      await tester.tap(find.text('全部'));
      await pumpUntil(tester, () => find.text('2条').evaluate().isNotEmpty);

      // 按标签筛选：先关闭取消，再选中「心理学」，再清空回「全部标签」
      await tester.tap(find.text('按标签筛选'));
      await tester.pumpAndSettle();
      expect(find.text('心理学'), findsOneWidget);
      expect(find.text('他书专属标签'), findsNothing);
      // 取消选择
      Navigator.of(tester.element(find.byType(ReadingTagPicker))).pop();
      await tester.pumpAndSettle();
      expect(find.text('按标签筛选'), findsOneWidget);

      await tester.tap(find.text('按标签筛选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('心理学'));
      await pumpUntil(
          tester, () => find.text('标签：心理学').evaluate().isNotEmpty);
      expect(find.text('我的未收藏想法'), findsNothing);

      // 结合书内筛选导出本书 Markdown（应只包含带「心理学」标签的条目）
      sharedPaths.clear();
      await tester.tap(find.byTooltip('导出本书 Markdown'));
      await pumpUntil(
          tester, () => find.text('本书 Markdown 已导出').evaluate().isNotEmpty);
      final exported = File(sharedPaths.last).readAsStringSync();
      expect(exported, contains('系统一与系统二'));
      expect(exported, contains('#心理学'));
      expect(exported, isNot(contains('我的未收藏想法')));

      // 回到全部标签
      await tester.tap(find.text('标签：心理学'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('全部标签'));
      await pumpUntil(tester, () => find.text('2条').evaluate().isNotEmpty);
    });

    testWidgets('NotesPage 导出遵循当前标签筛选条件', (tester) async {
      final notes = NotesProvider();
      addTearDown(notes.dispose);
      await tester.runAsync(() async {
        await db.insertBook({
          'book_id': 'b1',
          'title': '原则',
          'author': '达利欧',
          'progress': 30,
          'updated_at': 10,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '原则',
          'mark_text': '带标签的重点划线',
          'chapter_title': '第一章',
          'created_at': 20,
          'is_fav': 1,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm2',
          'book_id': 'b1',
          'book_title': '原则',
          'mark_text': '普通未标记划线',
          'chapter_title': '第一章',
          'created_at': 10,
          'is_fav': 0,
        });
        final all = (await db.getReadingItems()).map(NoteItem.fromRow).toList();
        await db.setReadingTags(all.firstWhere((i) => i.id == 'bm1'), {'置顶'});
      });

      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: const MaterialApp(home: NotesPage()),
      ));
      await pumpUntil(tester, () => !notes.isLoading);
      await tester.runAsync(() => notes.setTagFilter('置顶'));
      await tester.pumpAndSettle();

      sharedPaths.clear();
      final exportBtn = find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '导出笔记');
      await tester.tap(exportBtn);
      await pumpUntil(
          tester, () => find.text('笔记已导出并分享').evaluate().isNotEmpty);
      final content = File(sharedPaths.last).readAsStringSync();
      expect(content, contains('带标签的重点划线'));
      expect(content, contains('#置顶'));
      expect(content, isNot(contains('普通未标记划线')));
    });
  });
}
