import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:file_selector_platform_interface/file_selector_platform_interface.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:weread_companion/main.dart';
import 'package:weread_companion/models/ai_summary.dart';
import 'package:weread_companion/models/book.dart';
import 'package:weread_companion/models/bookmark.dart';
import 'package:weread_companion/models/bookshelf_filter.dart';
import 'package:weread_companion/pages/ai_summary_page.dart';
import 'package:weread_companion/pages/book_detail_page.dart';
import 'package:weread_companion/pages/bookshelf_page.dart';
import 'package:weread_companion/pages/cards_page.dart';
import 'package:weread_companion/pages/notes_page.dart';
import 'package:weread_companion/pages/report_page.dart';
import 'package:weread_companion/pages/sync_page.dart';
import 'package:weread_companion/providers/app_config_provider.dart';
import 'package:weread_companion/providers/bookshelf_provider.dart';
import 'package:weread_companion/providers/notes_provider.dart';
import 'package:weread_companion/providers/theme_controller.dart';
import 'package:weread_companion/services/ai_service.dart';
import 'package:weread_companion/services/api.dart';
import 'package:weread_companion/services/config.dart';
import 'package:weread_companion/services/database.dart';
import 'package:weread_companion/services/file_action_service.dart';
import 'package:weread_companion/services/release_update_service.dart';
import 'package:weread_companion/services/sync_service.dart';
import 'package:weread_companion/services/update_reminder_service.dart';
import 'package:weread_companion/widgets/highlighted_text.dart';
import 'package:weread_companion/widgets/reading_tag_widgets.dart';
import 'package:weread_companion/widgets/settings/about_settings_section.dart';

import 'mobile_auth_test.dart' show AuthAdapter, jsonResponse;
import 'support/observed_database.dart';
import 'support/wait_until.dart';

class _FaultPrefsStore extends InMemorySharedPreferencesStore {
  _FaultPrefsStore(super.data) : super.withData();
  bool throwOnWrite = false;
  Future<void> Function()? onWrite;
  Future<void> Function()? onRead;

  @override
  Future<Map<String, Object>> getAll() async {
    await onRead?.call();
    return super.getAll();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    await onWrite?.call();
    if (throwOnWrite) throw StateError('prefs write failed');
    return super.setValue(valueType, key, value);
  }
}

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
  Future<FileSaveLocation?> Function(SaveDialogOptions options)?
      onSaveLocation;
  @override
  Future<FileSaveLocation?> getSaveLocation({
    List<XTypeGroup>? acceptedTypeGroups,
    SaveDialogOptions options = const SaveDialogOptions(),
  }) =>
      onSaveLocation?.call(options) ?? Future.value(null);
}

class _StubAppConfigProvider extends AppConfigProvider {
  _StubAppConfigProvider() : super(config: AppConfig());
  @override
  bool get isLoaded => true;
  @override
  bool get canBrowseLocal => true;
  @override
  bool get isLoggedIn => true;
  @override
  bool get canVerifyForSync => true;
  @override
  bool get needsOnlineSync => false;
}

class _StubAI extends AIService {
  SummaryStyle? lastStyle;
  bool? lastStreamed;
  String insightResult;

  _StubAI(AppConfig config, {this.insightResult = '你偏好认知科学与方法论'})
      : super(config: config);

  @override
  bool get isConfigured => true;

  @override
  Future<String> analyzeReading(List<String> bookTitles, int bookmarkCount) async =>
      insightResult;

  @override
  Future<AISummary> summarizeBook(
    String title,
    String author,
    List<NoteItem> notes, {
    SummaryStyle style = SummaryStyle.standard,
    void Function(String)? onDelta,
    CancelToken? cancelToken,
  }) async {
    lastStyle = style;
    lastStreamed = onDelta != null;
    onDelta?.call('流式片段 ');
    return AISummary(
      createdAt: 1700000000000,
      title: title,
      text: '按 ${style.label} 生成的摘要',
      references: [
        SummaryReference.fromNote(notes.first, 0),
      ],
    );
  }
}

class _RecordingSync extends SyncService {
  bool? lastIncremental;
  _RecordingSync()
      : super(
          loadBooks: () async => [Book(bookId: 'b1', title: '测试书')],
          loadBookmarks: (_) async => 1,
          loadNotes: (_) async => 0,
          isCancelled: () => false,
          onChanged: () {},
        );

  @override
  Future<SyncResult> syncAll({
    void Function(int)? onBooks,
    void Function(BookSyncResult, int)? onProgress,
    bool incremental = false,
  }) async {
    lastIncremental = incremental;
    onBooks?.call(1);
    final result = BookSyncResult(Book(bookId: 'b1', title: '测试书'), 1, 0, []);
    onProgress?.call(result, 1);
    return SyncResult([result], 1, skippedCount: incremental ? 2 : 0);
  }
}

class _FakeApi implements WeReadApi {
  @override
  final DatabaseService db;
  List<Book> shelfBooks;
  final List<String> fetchedBookmarks = [];
  final List<String> fetchedNotes = [];

  _FakeApi(this.db, this.shelfBooks);

  @override
  bool get syncCancelled => false;

  @override
  Future<List<Book>> fetchBookshelf({
    CancelToken? cancelToken,
    void Function(bool complete)? onCompleteness,
  }) async {
    onCompleteness?.call(true);
    return shelfBooks;
  }

  @override
  Future<List<Bookmark>> fetchBookmarks(
    String bookId,
    String bookTitle, {
    String synckey = '0',
    CancelToken? cancelToken,
    void Function(String? cursor, List<String> deleted)? onDelta,
  }) async {
    fetchedBookmarks.add(bookId);
    onDelta?.call('k_$bookId', const []);
    return [
      Bookmark(
        bookmarkId: 'bm_$bookId',
        bookId: bookId,
        bookTitle: bookTitle,
        markText: '划线 $bookId',
        chapterTitle: '第一章',
        createdAt: 100,
      ),
    ];
  }

  @override
  Future<List<Map<String, dynamic>>> fetchNotes(
    String bookId,
    String bookTitle, {
    String synckey = '0',
    CancelToken? cancelToken,
    void Function(String? cursor, List<String> deleted)? onDelta,
  }) async {
    fetchedNotes.add(bookId);
    onDelta?.call('nk_$bookId', const []);
    return const [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const launcherChannel = MethodChannel('plugins.flutter.io/url_launcher');
  const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
  const secureChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  late Directory dir;
  late DatabaseService db;
  late PathProviderPlatform originalPaths;
  late FileSelectorPlatform originalFileSelector;
  late _FakeFileSelector fakeSelector;
  late List<MethodCall> launcherCalls;

  setUp(() async {
    sqfliteFfiInit();
    dir = await Directory.systemTemp.createTemp('readamber-v4-seven-');
    await databaseFactoryFfiNoIsolate.setDatabasesPath(dir.path);
    databaseFactory = databaseFactoryFfiNoIsolate;
    originalPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _TestPaths(dir.path);
    originalFileSelector = FileSelectorPlatform.instance;
    fakeSelector = _FakeFileSelector();
    FileSelectorPlatform.instance = fakeSelector;
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'ReadAmber',
      packageName: 'com.example.weread_companion',
      version: '2.10.1',
      buildNumber: '25',
      buildSignature: '',
    );
    launcherCalls = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, (call) async {
      launcherCalls.add(call);
      return true;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, (_) async => 'ok');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (_) async => null);
    await DatabaseService.selectAccount('9001');
    db = DatabaseService.instance;
    await db.database;
  });

  tearDown(() async {
    await DatabaseService.endSession();
    PathProviderPlatform.instance = originalPaths;
    FileSelectorPlatform.instance = originalFileSelector;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(launcherChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, null);
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
  });

  group('1. AI 摘要风格选择、流式预览、Markdown 导出与历史删除', () {
    testWidgets('NotesPage 与 BookDetailPage 触发风格选择与流式摘要，支持取消与完成',
        (tester) async {
      final notes = NotesProvider();
      addTearDown(notes.dispose);
      late _StubAI stubAi;
      await tester.runAsync(() async {
        await db.insertBook({
          'book_id': 'b1',
          'title': '方法论',
          'author': '作者甲',
          'progress': 50,
          'updated_at': 10,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '方法论',
          'mark_text': '核心摘录内容',
          'chapter_title': '第一章',
          'created_at': 20,
        });
      });

      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: MaterialApp(
          home: NotesPage(
            aiServiceFactory: (c) => stubAi = _StubAI(c),
          ),
        ),
      ));
      await pumpUntil(tester, () => !notes.isLoading);

      // 打开风格选择后取消
      await tester.tap(find.byTooltip('AI 摘要'));
      await pumpUntil(
          tester, () => find.text('选择 AI 摘要风格').evaluate().isNotEmpty);
      expect(find.text('选择 AI 摘要风格'), findsOneWidget);
      Navigator.of(tester.element(find.text('选择 AI 摘要风格'))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(AISummaryPage), findsNothing);

      // 打开风格选择并选择「核心论点」
      await tester.tap(find.byTooltip('AI 摘要'));
      await pumpUntil(
          tester, () => find.text('核心论点').evaluate().isNotEmpty);
      await tester.tap(find.text('核心论点'));
      await pumpUntil(
          tester, () => find.byType(AISummaryPage).evaluate().isNotEmpty);
      expect(stubAi.lastStyle, SummaryStyle.keyPoints);
      expect(stubAi.lastStreamed, isTrue);
      expect(find.textContaining('按 核心论点 生成的摘要'), findsOneWidget);

      // BookDetailPage 同样触发风格选择与流式摘要
      await tester.pumpWidget(MaterialApp(
        home: BookDetailPage(
          book: Book(bookId: 'b1', title: '方法论', author: '作者甲'),
          database: db,
          aiServiceFactory: (c) => stubAi = _StubAI(c),
        ),
      ));
      await pumpUntil(tester, () => find.text('1条').evaluate().isNotEmpty);
      await tester.tap(find.byTooltip('AI 摘要'));
      await pumpUntil(
          tester, () => find.text('书评草稿').evaluate().isNotEmpty);
      await tester.tap(find.text('书评草稿'));
      await pumpUntil(
          tester, () => find.byType(AISummaryPage).evaluate().isNotEmpty);
      expect(stubAi.lastStyle, SummaryStyle.bookReview);
      expect(stubAi.lastStreamed, isTrue);
    });

    testWidgets('AISummaryPage 保存 Markdown 与 AISummaryHistoryPage 删除历史摘要',
        (tester) async {
      await tester.runAsync(() async {
        await db.saveSummary(AISummary(
          createdAt: 1700000000000,
          title: '///',
          text: '# 标题\n正文内容',
          references: [
            SummaryReference(
              label: 'R1',
              noteId: 'bm1',
              bookId: 'b1',
              bookTitle: '测试书',
              chapterTitle: '',
              source: NoteSource.bookmark,
              content: '引文',
            ),
          ],
        ));
        await db.saveSummary(AISummary(
          createdAt: 1700000001000,
          title: '第二条摘要',
          text: '无引用正文',
          references: const [],
        ));
      });

      await tester.pumpWidget(MaterialApp(
        home: AISummaryHistoryPage(database: db),
      ));
      await pumpUntil(tester, () => find.text('第二条摘要').evaluate().isNotEmpty);

      // 列表行删除：取消 -> 确认删除
      final rowDeleteButtons = find.byTooltip('删除摘要');
      await tester.tap(rowDeleteButtons.first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('第二条摘要'), findsOneWidget);

      await tester.tap(rowDeleteButtons.first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await pumpUntil(tester, () => find.text('第二条摘要').evaluate().isEmpty);

      // 打开详情页：测试保存 Markdown（取消 / 失败 / 成功 + 打开文件夹）与详情页内删除
      await tester.tap(find.text('///'));
      await pumpUntil(
          tester, () => find.byType(AISummaryPage).evaluate().isNotEmpty);

      // 取消保存
      fakeSelector.onSaveLocation = (_) async => null;
      await tester.tap(find.byTooltip('保存为 Markdown'));
      await tester.pumpAndSettle();
      expect(find.text('摘要已保存到本地'), findsNothing);

      // 保存报错
      fakeSelector.onSaveLocation = (_) async => throw StateError('disk full');
      await tester.tap(find.byTooltip('保存为 Markdown'));
      await pumpUntil(
          tester, () => find.textContaining('保存摘要失败').evaluate().isNotEmpty);

      // 保存成功（无 .md 后缀自动补全）+ 打开文件夹
      ScaffoldMessenger.of(tester.element(find.byType(AISummaryPage)))
          .clearSnackBars();
      final saveNoExt = p.join(dir.path, 'summary_export');
      fakeSelector.onSaveLocation = (opts) async {
        expect(opts.suggestedName, '__AI摘要.md');
        return FileSaveLocation(saveNoExt);
      };
      await tester.tap(find.byTooltip('保存为 Markdown'));
      await pumpUntil(
          tester, () => find.text('摘要已保存到本地').evaluate().isNotEmpty);
      final savedFile = File('$saveNoExt.md');
      expect(savedFile.existsSync(), isTrue);
      final md = savedFile.readAsStringSync();
      expect(md, contains('## 来源引用'));
      expect(md, contains('未注明章节'));
      await tester.tap(find.text('打开文件夹'));
      await tester.pump();
      expect(launcherCalls, isNotEmpty);

      // 也覆盖 saveMarkdownFile 已有 .md 扩展名
      final directMd = p.join(dir.path, 'direct.md');
      fakeSelector.onSaveLocation = (_) async => FileSaveLocation(directMd);
      expect(
        await tester.runAsync(
            () => FileActionService.saveMarkdownFile('a.md', '# hi')),
        directMd,
      );
      expect(File(directMd).readAsStringSync(), '# hi');

      // 详情页删除：取消 -> 确认删除并自动返回历史页移除条目
      await tester.tap(find.byTooltip('删除摘要'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.byType(AISummaryPage), findsOneWidget);

      await tester.tap(find.byTooltip('删除摘要'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await pumpUntil(tester, () => find.text('暂无历史摘要').evaluate().isNotEmpty);
    });
  });

  group('2. 增量同步（SyncService 与 SyncPage）', () {
    test('SyncService 增量同步仅同步新增、变更及未建立游标的书籍', () async {
      final api = _FakeApi(db, [
        Book(bookId: 'b1', title: '旧书一', progress: 50),
        Book(bookId: 'b2', title: '旧书二', progress: 20),
      ]);
      final service = SyncService.forApi(api);
      // 首次同步：两本书均为新增，全部同步
      final first = await service.syncAll(incremental: true);
      expect(first.successCount, 2);
      expect(first.skippedCount, 0);
      expect(first.summary, isNot(contains('跳过')));

      // 再写入一本无 sync_cursors 的本地书 b3，并修改 b2 进度，b1 保持不变
      await db.insertBook({
        'book_id': 'b3',
        'title': '无游标旧书',
        'progress': 10,
        'updated_at': 1,
      });
      api.fetchedBookmarks.clear();
      api.shelfBooks = [
        Book(bookId: 'b1', title: '旧书一', progress: 50),
        Book(bookId: 'b2', title: '旧书二', progress: 80),
        Book(bookId: 'b3', title: '无游标旧书', progress: 10),
      ];
      final second = await service.syncAll(incremental: true);
      expect(second.skippedCount, 1);
      expect(second.successCount, 2);
      expect(api.fetchedBookmarks, unorderedEquals(['b2', 'b3']));
      expect(second.summary, contains('跳过 1 本未变更'));
      final replaced = second.replace(second.books.first);
      expect(replaced.skippedCount, 1);
    });

    testWidgets('SyncPage 支持在增量同步与全量同步间切换', (tester) async {
      final config = _StubAppConfigProvider();
      addTearDown(config.dispose);
      final sync = _RecordingSync();

      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: config,
        child: MaterialApp(
          home: SyncPage(
            serviceConnector: ({config, isCancelled}) async => sync,
          ),
        ),
      ));
      await tester.pumpAndSettle();

      // 默认选中全量同步（推荐）
      await tester.tap(find.text('开始同步'));
      await pumpUntil(
          tester, () => find.textContaining('开始全量同步').evaluate().isNotEmpty);
      expect(sync.lastIncremental, isFalse);

      // 切换为快速同步（仅变动书）
      await tester.tap(find.text('快速同步（仅变动书）'));
      await tester.pumpAndSettle();
      expect(find.textContaining('跳过书架进度未变化的已同步书籍'), findsOneWidget);
      await tester.tap(find.text('开始同步'));
      await pumpUntil(
          tester, () => find.textContaining('跳过 2 本未变更').evaluate().isNotEmpty);
      expect(sync.lastIncremental, isTrue);

      // 再切回全量同步覆盖 ChoiceChip 两个回调
      await tester.tap(find.text('全量同步（推荐）'));
      await tester.pumpAndSettle();
    });
  });

  group('3. 标签快捷点选与全局重命名/合并/删除', () {
    test('DatabaseService 标签统计、重命名合并与删除边界', () async {
      await db.insertBookmark({
        'bookmark_id': 'bm1',
        'book_id': 'b1',
        'book_title': '书',
        'mark_text': '一',
        'created_at': 1,
      });
      await db.insertBookmark({
        'bookmark_id': 'bm2',
        'book_id': 'b1',
        'book_title': '书',
        'mark_text': '二',
        'created_at': 2,
      });
      final items = (await db.getReadingItems()).map(NoteItem.fromRow).toList();
      await db.setReadingTags(items[0], {'心理', '心理学'});
      await db.setReadingTags(items[1], {'心理'});

      final counts = await db.getReadingTagCounts();
      expect(counts.first, (tag: '心理', count: 2));
      expect((await db.getReadingTagCounts(limit: 1)).length, 1);

      expect(await db.renameReadingTag('心理', '   '), 0);
      expect(await db.renameReadingTag('心理', '心理'), 0);
      expect(await db.renameReadingTag('不存在', '新名'), 0);
      // 合并「心理」到已存在的「心理学」，不应主键冲突
      expect(await db.renameReadingTag('心理', '心理学'), 2);
      expect(await db.getReadingTags(), ['心理学']);
      expect((await db.getReadingTagCounts()).single, (tag: '心理学', count: 2));
      expect(await db.deleteReadingTag('心理学'), 2);
      expect(await db.getReadingTags(), isEmpty);
    });

    testWidgets('ReadingTagsEditor 已有标签快捷添加 & ReadingTagPicker 全局重命名与删除',
        (tester) async {
      await tester.runAsync(() async {
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '书',
          'mark_text': '一',
          'created_at': 1,
        });
        final item = NoteItem.fromRow((await db.getReadingItems()).single);
        await db.setReadingTags(item, {'历史', '经济'});
      });

      // 1. ReadingTagsEditor 展示已有标签并可一键点选添加
      Set<String>? saved;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showDialog<void>(
                context: context,
                builder: (_) => ReadingTagsEditor(
                  database: db,
                  tags: const ['历史'],
                  onSave: (tags) async => saved = tags,
                ),
              ),
              child: const Text('打开编辑标签'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('打开编辑标签'));
      await tester.pumpAndSettle();
      await pumpUntil(
          tester, () => find.text('已有标签（点击快速添加）').evaluate().isNotEmpty);
      await tester.tap(find.widgetWithText(ActionChip, '经济'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(saved, {'历史', '经济'});

      // 2. ReadingTagPicker 重命名（未选中项 -> 刷新列表；已选中项 -> 携带新名返回）与删除
      ({String? tag})? picked;
      String? currentSelected = '历史';
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                picked = await showModalBottomSheet<({String? tag})>(
                  context: context,
                  builder: (_) => ReadingTagPicker(
                    database: db,
                    selectedTag: currentSelected,
                  ),
                );
              },
              child: const Text('打开标签筛选'),
            ),
          ),
        ),
      ));

      // 打开筛选：重命名未选中的「经济」-> 取消 -> 重命名为「金融」
      await tester.tap(find.text('打开标签筛选'));
      await tester.pumpAndSettle();
      await pumpUntil(tester, () => find.text('经济').evaluate().isNotEmpty);

      final menus = find.byTooltip('管理标签');
      await tester.tap(menus.last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名 / 合并'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.tap(menus.last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名 / 合并'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '金融');
      await tester.tap(find.text('确定'));
      await pumpUntil(tester, () => find.text('金融').evaluate().isNotEmpty);

      // 删除未选中的「金融」：取消 -> 确认删除
      await tester.tap(find.byTooltip('管理标签').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('管理标签').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await pumpUntil(tester, () => find.text('金融').evaluate().isEmpty);

      // 重命名当前选中的「历史」-> 弹窗直接返回新标签名「世界史」
      await tester.tap(find.byTooltip('管理标签').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名 / 合并'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '世界史');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(picked, (tag: '世界史'));

      // 重新打开并删除当前选中的「世界史」-> 弹窗返回 null
      currentSelected = '世界史';
      await tester.tap(find.text('打开标签筛选'));
      await tester.pumpAndSettle();
      await pumpUntil(tester, () => find.text('世界史').evaluate().isNotEmpty);
      await tester.tap(find.byTooltip('管理标签').first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(picked, (tag: null));
    });
  });

  group('4. 每日回顾增强卡片', () {
    testWidgets('每日回顾展示今日计数、标签，并支持收藏、编辑标签、金句卡片、复制、查看本书与已回顾',
        (tester) async {
      final notes = NotesProvider();
      addTearDown(notes.dispose);
      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText = (call.arguments as Map)['text'] as String?;
        }
        return null;
      });
      addTearDown(() => TestDefaultBinaryMessengerBinding
          .instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));

      await tester.runAsync(() async {
        await db.insertBook({
          'book_id': 'b1',
          'title': '刻意练习',
          'author': '艾利克森',
          'progress': 70,
          'updated_at': 10,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '刻意练习',
          'mark_text': '有目的的练习才有复利',
          'chapter_title': '第一章',
          'created_at': 20,
          'is_fav': 0,
        });
        await db.insertNote({
          'note_id': 'n1',
          'book_id': 'b1',
          'book_title': '刻意练习',
          'content': '我的复盘笔记',
          'chapter_title': '第二章',
          'created_at': 10,
          'is_fav': 0,
        });
      });

      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: const MaterialApp(home: NotesPage()),
      ));
      await pumpUntil(tester, () => !notes.isLoading);

      await tester.tap(find.byTooltip('每日回顾'));
      await pumpUntil(
          tester, () => find.text('今日已回顾 0 条').evaluate().isNotEmpty);

      final inSheet = find.byType(BottomSheet);

      // 收藏两条（覆盖 bookmark 和 note 两个分支）
      await tester.tap(
          find.descendant(of: inSheet, matching: find.byTooltip('收藏')).first);
      await tester.pumpAndSettle();
      await tester.tap(
          find.descendant(of: inSheet, matching: find.byTooltip('收藏')).first);
      await tester.pumpAndSettle();
      expect(
          find.descendant(of: inSheet, matching: find.byTooltip('取消收藏')),
          findsNWidgets(2));

      // 编辑标签并验证立即显示 #精读
      await tester.tap(
          find.descendant(of: inSheet, matching: find.byTooltip('编辑标签')).first);
      await tester.pumpAndSettle();
      await tester.enterText(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.byType(TextField)),
          '精读');
      await tester.tap(find.text('保存'));
      await pumpUntil(tester, () => find.text('#精读').evaluate().isNotEmpty);

      // 复制正文
      await tester.tap(
          find.descendant(of: inSheet, matching: find.byTooltip('复制正文')).first);
      await tester.pumpAndSettle();
      expect(copiedText, '有目的的练习才有复利');

      // 做成金句卡片
      await tester.tap(find
          .descendant(of: inSheet, matching: find.byTooltip('做成金句卡片'))
          .first);
      await tester.pumpAndSettle();
      expect(find.text('—— 刻意练习'), findsOneWidget);
      Navigator.of(tester.element(find.byType(DraggableScrollableSheet))).pop();
      await tester.pumpAndSettle();

      // 点击「已回顾」后今日计数 +1
      await tester.tap(
          find.descendant(of: inSheet, matching: find.text('已回顾')).first);
      await pumpUntil(
          tester, () => find.text('今日已回顾 1 条').evaluate().isNotEmpty);

      // 点击「查看本书」跳转到书籍详情页
      await tester.tap(
          find.descendant(of: inSheet, matching: find.byTooltip('查看本书')).first);
      await pumpUntil(
          tester, () => find.byType(BookDetailPage).evaluate().isNotEmpty);
    });
  });

  group('5. 搜索高亮、偏好记忆与桌面快捷键', () {
    testWidgets('HighlightedText 覆盖空查询、多次大小写匹配与无匹配', (tester) async {
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              HighlightedText('Plain text', query: '   '),
              HighlightedText('Hello Dart and dart world', query: 'DART'),
              HighlightedText('No match here', query: 'xyz'),
            ],
          ),
        ),
      ));
      expect(find.text('Plain text'), findsOneWidget);
      expect(find.textContaining('Hello Dart', findRichText: true), findsOneWidget);
      expect(find.textContaining('No match here', findRichText: true), findsOneWidget);
    });

    testWidgets('BookshelfPage 记住排序方式 & CardsPage 记住模板/字号/排版开关',
        (tester) async {
      final config = _StubAppConfigProvider();
      final shelf = BookshelfProvider();
      addTearDown(config.dispose);
      addTearDown(shelf.dispose);

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
        ],
        child: const MaterialApp(home: BookshelfPage()),
      ));
      await tester.pumpAndSettle();

      // 切换排序并持久化
      await tester.tap(find.byIcon(Icons.sort_rounded));
      await tester.pumpAndSettle();
      await tester.tap(
        find.text(BookshelfSort.progressDesc.label),
        warnIfMissed: false,
      );
      await tester.pumpAndSettle();
      expect(shelf.sort, BookshelfSort.progressDesc);
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));

      // 重新挂载新 BookshelfProvider 验证自动恢复保存的排序
      final shelf2 = BookshelfProvider();
      addTearDown(shelf2.dispose);
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf2),
        ],
        child: const MaterialApp(
          home: BookshelfPage(key: ValueKey('shelf2')),
        ),
      ));
      await pumpUntil(tester, () => shelf2.sort == BookshelfSort.progressDesc);
      expect(shelf2.sort, BookshelfSort.progressDesc);

      // CardsPage 记住模板、对齐、章节、水印与字号
      final quote = Bookmark(
        bookmarkId: 'q1',
        bookId: 'b1',
        bookTitle: '偏好书',
        markText: '金句偏好测试',
        chapterTitle: '第一章',
        createdAt: 1,
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showQuoteCardSheet(context, quote, database: db),
              child: const Text('开卡片'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('开卡片'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('墨青'));
      await tester.tap(find.byTooltip('切换左对齐'));
      await tester.tap(find.byTooltip('隐藏章节'));
      await tester.tap(find.byTooltip('隐藏水印'));
      await tester.drag(find.byType(Slider), const Offset(40, 0));
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(DraggableScrollableSheet))).pop();
      await tester.pumpAndSettle();

      // 再次打开卡片：应自动恢复墨青模板、左对齐、隐藏章节、隐藏水印
      await tester.tap(find.text('开卡片'));
      await tester.pumpAndSettle();
      await pumpUntil(
          tester, () => find.byTooltip('切换居中对齐').evaluate().isNotEmpty);
      expect(find.byTooltip('显示章节'), findsOneWidget);
      expect(find.byTooltip('显示水印'), findsOneWidget);
      expect(
          tester
              .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '墨青'))
              .selected,
          isTrue);
    });

    testWidgets('MainScreen 桌面快捷键 Ctrl+1..4 / Ctrl+F / Ctrl+R / F5 与信号替换',
        (tester) async {
      final config = _StubAppConfigProvider();
      final shelf = BookshelfProvider(isActive: false);
      final notes = NotesProvider(isActive: false);
      final theme = ThemeController();
      final reminder = UpdateReminderController(
        service: ReleaseUpdateService(
          dio: Dio()
            ..httpClientAdapter = AuthAdapter(
              (_) => jsonResponse({'tag_name': 'v2.10.1', 'assets': []}),
            ),
        ),
      );
      addTearDown(config.dispose);
      addTearDown(shelf.dispose);
      addTearDown(notes.dispose);
      addTearDown(theme.dispose);
      addTearDown(reminder.dispose);

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeController>.value(value: theme),
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
          ChangeNotifierProvider<NotesProvider>.value(value: notes),
        ],
        child: MaterialApp(home: MainScreen(updateReminder: reminder)),
      ));
      await tester.pumpAndSettle();

      // Ctrl+F 聚焦书架搜索框
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      // Ctrl+R & F5 触发书架刷新
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.f5);
      await tester.pump();

      // Ctrl+2 切换到笔记页并 Ctrl+F / Ctrl+R
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(find.byType(NotesPage), findsOneWidget);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyF);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();

      // Ctrl+3 切到报告，Ctrl+4 切到设置，Ctrl+1 切回书架
      for (final key in [
        LogicalKeyboardKey.digit3,
        LogicalKeyboardKey.digit4,
        LogicalKeyboardKey.digit1,
      ]) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pumpAndSettle();
      }
      expect(find.byType(BookshelfPage), findsOneWidget);

      // 覆盖 BookshelfPage 与 NotesPage 的 didUpdateWidget signal 替换分支
      final s1 = ValueNotifier<int>(0);
      final s2 = ValueNotifier<int>(0);
      final r1 = ValueNotifier<int>(0);
      final r2 = ValueNotifier<int>(0);
      addTearDown(s1.dispose);
      addTearDown(s2.dispose);
      addTearDown(r1.dispose);
      addTearDown(r2.dispose);
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
          ChangeNotifierProvider<NotesProvider>.value(value: notes),
        ],
        child: MaterialApp(
          home: Row(
            children: [
              Expanded(
                child: BookshelfPage(focusSearchSignal: s1, refreshSignal: r1),
              ),
              Expanded(
                child: NotesPage(focusSearchSignal: s1, refreshSignal: r1),
              ),
            ],
          ),
        ),
      ));
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
          ChangeNotifierProvider<NotesProvider>.value(value: notes),
        ],
        child: MaterialApp(
          home: Row(
            children: [
              Expanded(
                child: BookshelfPage(focusSearchSignal: s2, refreshSignal: r2),
              ),
              Expanded(
                child: NotesPage(focusSearchSignal: s2, refreshSignal: r2),
              ),
            ],
          ),
        ),
      ));
      await tester.pump();
    });
  });

  group('6. ReportPage 洞察持久化、Top5 跳转与标签分布直达笔记', () {
    testWidgets('持久化阅读洞察、点击 Top5 跳转书籍详情、点击标签直达笔记筛选',
        (tester) async {
      await tester.runAsync(() async {
        await db.insertBook({
          'book_id': 'b1',
          'title': '高光之书',
          'author': '作者一',
          'progress': 90,
          'updated_at': 10,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '高光之书',
          'mark_text': '第一条划线',
          'created_at': 1700000000,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm2',
          'book_id': 'b_orphan',
          'book_title': '无书架记录的书',
          'mark_text': '孤立划线',
          'created_at': 1700000000,
        });
        final all = (await db.getReadingItems()).map(NoteItem.fromRow).toList();
        await db.setReadingTags(all.firstWhere((e) => e.id == 'bm1'), {'系统思维'});
      });

      String? selectedTag;
      await tester.pumpWidget(MaterialApp(
        home: ReportPage(
          aiServiceFactory: (c) => _StubAI(c, insightResult: '持久化的洞察结论'),
          onSelectTag: (tag) => selectedTag = tag,
        ),
      ));
      await pumpUntil(tester, () => find.text('高光之书').evaluate().isNotEmpty);

      // 点击标签分布芯片
      final tagChip = find.text('#系统思维 (1)');
      await tester.scrollUntilVisible(tagChip, 250);
      await tester.ensureVisible(tagChip);
      await tester.pumpAndSettle();
      await tester.tap(tagChip);
      await tester.pump();
      expect(selectedTag, '系统思维');

      // 生成并持久化 AI 洞察
      final genBtn = find.text('生成洞察');
      await tester.scrollUntilVisible(genBtn, 250);
      await tester.ensureVisible(genBtn);
      await tester.pumpAndSettle();
      await tester.tap(genBtn);
      await pumpUntil(
          tester, () => find.text('持久化的洞察结论').evaluate().isNotEmpty);
      expect(find.textContaining('更新于 '), findsOneWidget);

      // 重新挂载 ReportPage（不触发生成），自动恢复持久化的洞察
      await tester.pumpWidget(MaterialApp(
        home: ReportPage(onSelectTag: (tag) => selectedTag = tag),
      ));
      await pumpUntil(
          tester, () => find.text('持久化的洞察结论').evaluate().isNotEmpty);

      // 点击 Top5 书籍（覆盖存在于 books 表和不存在于 books 表两条路径）
      await tester.scrollUntilVisible(find.text('高光之书'), -250);
      await tester.ensureVisible(find.text('高光之书'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('高光之书'));
      await pumpUntil(
          tester, () => find.byType(BookDetailPage).evaluate().isNotEmpty);
      Navigator.of(tester.element(find.byType(BookDetailPage))).pop();
      await tester.pumpAndSettle();

      await tester.ensureVisible(find.text('无书架记录的书'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('无书架记录的书'));
      await pumpUntil(
          tester, () => find.byType(BookDetailPage).evaluate().isNotEmpty);
      Navigator.of(tester.element(find.byType(BookDetailPage))).pop();
      await tester.pumpAndSettle();

      // 在 MainScreen 中验证点击标签分布跨 Tab 跳转至 NotesPage 并激活标签筛选
      final config = _StubAppConfigProvider();
      final shelf = BookshelfProvider(isActive: false);
      final notes = NotesProvider(isActive: false);
      final reminder = UpdateReminderController(
        service: ReleaseUpdateService(
          dio: Dio()
            ..httpClientAdapter = AuthAdapter(
              (_) => jsonResponse({'tag_name': 'v2.10.1', 'assets': []}),
            ),
        ),
      );
      addTearDown(config.dispose);
      addTearDown(shelf.dispose);
      addTearDown(notes.dispose);
      addTearDown(reminder.dispose);

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
          ChangeNotifierProvider<NotesProvider>.value(value: notes),
        ],
        child: MaterialApp(home: MainScreen(updateReminder: reminder)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('报告'));
      await pumpUntil(
          tester, () => find.text('高光之书').evaluate().isNotEmpty);
      await tester.scrollUntilVisible(find.text('#系统思维 (1)'), 250);
      await tester.ensureVisible(find.text('#系统思维 (1)'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('#系统思维 (1)'));
      await pumpUntil(tester, () => notes.selectedTag == '系统思维');
      expect(find.byType(NotesPage), findsOneWidget);
    });
  });

  group('7. 启动静默更新提醒（24h 节流、忽略版本与红点提示）', () {
    test('UpdateReminderController 24小时节流、忽略版本、错误静默与销毁保护', () async {
      var requests = 0;
      ReleaseUpdateService makeService({bool fail = false, String tag = 'v2.11.0'}) =>
          ReleaseUpdateService(
            dio: Dio()
              ..httpClientAdapter = AuthAdapter((_) {
                requests++;
                if (fail) throw StateError('offline');
                return jsonResponse({'tag_name': tag, 'body': '更新说明', 'assets': []});
              }),
          );

      final t0 = DateTime(2026, 12, 4, 10, 0);
      final c1 = UpdateReminderController(service: makeService());
      await c1.ignoreCurrentUpdate(); // 无更新时为空操作
      await c1.checkIfDue(now: t0);
      expect(requests, 1);
      expect(c1.hasUpdate, isTrue);
      expect(c1.availableUpdate?.version, 'v2.11.0');

      // 24 小时内不再重复请求
      await c1.checkIfDue(now: t0.add(const Duration(hours: 2)));
      expect(requests, 1);

      // 忽略当前版本后清空状态，24 小时后再次检查仍保持忽略
      await c1.ignoreCurrentUpdate();
      expect(c1.hasUpdate, isFalse);
      await c1.checkIfDue(now: t0.add(const Duration(hours: 25)));
      expect(requests, 2);
      expect(c1.hasUpdate, isFalse);
      c1.dispose();

      // 网络异常静默忽略
      SharedPreferences.setMockInitialValues({});
      final cFail = UpdateReminderController(service: makeService(fail: true));
      await cFail.checkIfDue(now: t0);
      expect(cFail.hasUpdate, isFalse);
      cFail.dispose();

      // 请求返回前被销毁不触发通知
      SharedPreferences.setMockInitialValues({});
      final gate = Completer<void>();
      final cDisposed = UpdateReminderController(
        service: ReleaseUpdateService(
          dio: Dio()
            ..httpClientAdapter = AuthAdapter((_) async {
              await gate.future;
              return jsonResponse({'tag_name': 'v2.12.0', 'assets': []});
            }),
        ),
      );
      final pending = cDisposed.checkIfDue(now: t0);
      cDisposed.dispose();
      gate.complete();
      await pending;
      expect(cDisposed.hasUpdate, isFalse);
    });

    testWidgets('MainScreen 窄屏/宽屏红点与 AboutSettingsSection 忽略此版本交互',
        (tester) async {
      final config = _StubAppConfigProvider();
      final shelf = BookshelfProvider(isActive: false);
      final notes = NotesProvider(isActive: false);
      final service = ReleaseUpdateService(
        dio: Dio()
          ..httpClientAdapter = AuthAdapter(
            (_) => jsonResponse({'tag_name': 'v2.11.0', 'body': '新特性', 'assets': []}),
          ),
      );
      final reminder = UpdateReminderController(service: service);
      addTearDown(config.dispose);
      addTearDown(shelf.dispose);
      addTearDown(notes.dispose);
      addTearDown(reminder.dispose);
      addTearDown(service.dispose);

      // 窄屏 + 宽屏均渲染设置 Tab 红点
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
          ChangeNotifierProvider<NotesProvider>.value(value: notes),
        ],
        child: MaterialApp(home: MainScreen(updateReminder: reminder)),
      ));
      await pumpUntil(tester, () => reminder.hasUpdate);
      expect(find.byType(Badge), findsAtLeastNWidgets(1));

      // 宽屏模式（>= 840px）同样显示红点
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1024, 720);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpAndSettle();
      expect(find.byType(Badge), findsAtLeastNWidgets(1));

      // AboutSettingsSection 显示发现新版本并支持点击「忽略此版本」
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AboutSettingsSection(
              updateService: service,
              updateReminder: reminder,
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.text('发现新版本 v2.11.0'), findsOneWidget);
      await tester.tap(find.text('忽略此版本'));
      await tester.pumpAndSettle();
      expect(find.text('发现新版本 v2.11.0'), findsNothing);
      expect(reminder.hasUpdate, isFalse);
    });
  });

  group('8. 并发销毁与存储失败分支覆盖', () {
    test('DatabaseService.getReadingInsight 直接读写与 UpdateReminderController 写入期间销毁',
        () async {
      expect(await db.getReadingInsight(), isNull);
      await db.saveReadingInsight('缓存洞察', 123456);
      expect(await db.getReadingInsight(),
          (content: '缓存洞察', updatedAt: 123456));

      final store = _FaultPrefsStore({});
      final originalStore = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() => SharedPreferencesStorePlatform.instance = originalStore);

      late UpdateReminderController controller;
      store.onWrite = () async {
        controller.dispose();
      };
      controller = UpdateReminderController(
        service: ReleaseUpdateService(
          dio: Dio()
            ..httpClientAdapter = AuthAdapter(
              (_) => jsonResponse({'tag_name': 'v2.99.0', 'assets': []}),
            ),
        ),
      );
      await controller.checkIfDue(now: DateTime(2026, 12, 4, 12, 0));
      expect(controller.hasUpdate, isFalse);
    });

    testWidgets('偏好写入失败、卡片加载前退出、非活跃笔记页快捷键、以及会话结束中途操作保护',
        (tester) async {
      // 1. NotesPage 非活跃时忽略搜索和刷新快捷键
      final notes = NotesProvider(isActive: false);
      final focusSig = ValueNotifier<int>(0);
      final refreshSig = ValueNotifier<int>(0);
      addTearDown(notes.dispose);
      addTearDown(focusSig.dispose);
      addTearDown(refreshSig.dispose);
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: MaterialApp(
          home: NotesPage(
            isActive: false,
            focusSearchSignal: focusSig,
            refreshSignal: refreshSig,
          ),
        ),
      ));
      focusSig.value++;
      refreshSig.value++;
      await tester.pump();

      // 2. SharedPreferences 写入失败（BookshelfPage._setSort & CardsPage._saveStylePrefs）
      // 与 CardsPage._loadStylePrefs 在读取完成前即被修改/卸载
      final store = _FaultPrefsStore({});
      final originalStore = SharedPreferencesStorePlatform.instance;
      SharedPreferencesStorePlatform.instance = store;
      addTearDown(() => SharedPreferencesStorePlatform.instance = originalStore);

      final config = _StubAppConfigProvider();
      final shelf = BookshelfProvider();
      addTearDown(config.dispose);
      addTearDown(shelf.dispose);
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: config),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
        ],
        child: const MaterialApp(home: BookshelfPage()),
      ));
      await tester.pumpAndSettle();
      store.throwOnWrite = true;
      await tester.tap(find.byIcon(Icons.sort_rounded));
      await tester.pumpAndSettle();
      await tester.tap(find.text(BookshelfSort.progressDesc.label),
          warnIfMissed: false);
      await tester.pumpAndSettle();
      expect(shelf.sort, BookshelfSort.progressDesc);

      // CardsPage: _loadStylePrefs 延迟返回期间用户已修改样式 + 保存抛错
      final readGate = Completer<void>();
      final delayedStore = _FaultPrefsStore({'flutter.card_template': 'dark'})
        ..throwOnWrite = true
        ..onRead = () => readGate.future;
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = delayedStore;
      final quote = Bookmark(
        bookmarkId: 'q_fault',
        bookId: 'b1',
        bookTitle: '书',
        markText: '金句',
        chapterTitle: '',
        createdAt: 1,
      );
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showQuoteCardSheet(context, quote, database: db),
              child: const Text('开故障卡片'),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('开故障卡片'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('极简'));
      await tester.pump();
      readGate.complete();
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '极简'))
            .selected,
        isTrue,
      );
      Navigator.of(tester.element(find.byType(DraggableScrollableSheet))).pop();
      await tester.pumpAndSettle();

      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = originalStore;

      // 3. ObservedFactory 覆盖 ReportPage._openBook / ReadingTagPicker / _DailyReviewSheet 会话结束守卫
      final probe = DatabaseProbe();
      await tester.runAsync(() async {
        await DatabaseService.endSession();
        databaseFactory = ObservedFactory(databaseFactoryFfiNoIsolate, probe);
        db = await DatabaseService.selectAccount('9002');
        await db.insertBook({
          'book_id': 'b1',
          'title': '会话保护书',
          'updated_at': 1,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '会话保护书',
          'mark_text': '会话保护划线',
          'created_at': 10,
        });
        final item = NoteItem.fromRow((await db.getReadingItems()).single);
        await db.setReadingTags(item, {'旧标'});
      });
      addTearDown(() => databaseFactory = databaseFactoryFfiNoIsolate);

      // 3a. ReportPage._openBook 期间销毁
      final bookGate = Completer<void>();
      final bookEntered = Completer<void>();
      await tester.pumpWidget(const MaterialApp(home: ReportPage()));
      await pumpUntil(tester, () => find.text('会话保护书').evaluate().isNotEmpty);
      probe.afterRead = (sql) async {
        if (sql == 'books' && !bookEntered.isCompleted) {
          bookEntered.complete();
          await bookGate.future;
        }
      };
      await tester.ensureVisible(find.text('会话保护书'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('会话保护书'));
      await tester.runAsync(() => bookEntered.future);
      await tester.pumpWidget(const SizedBox());
      probe.afterRead = null;
      bookGate.complete();
      await tester.pumpAndSettle();

      // 3b. ReadingTagPicker 重命名后立即结束会话
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ReadingTagPicker(database: db)),
      ));
      await pumpUntil(tester, () => find.text('旧标').evaluate().isNotEmpty);
      probe.afterCommit = () {
        probe.afterCommit = null;
        unawaited(DatabaseService.endSession());
      };
      await tester.tap(find.byTooltip('管理标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名 / 合并'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '新标');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();

      // 3c. ReadingTagPicker 删除后立即结束会话
      await tester.runAsync(() async {
        db = await DatabaseService.selectAccount('9002');
        await db.database;
      });
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: ReadingTagPicker(
                key: const ValueKey('picker-delete'), database: db)),
      ));
      await pumpUntil(tester, () => find.text('新标').evaluate().isNotEmpty);
      probe.afterCommit = () {
        probe.afterCommit = null;
        unawaited(DatabaseService.endSession());
      };
      await tester.tap(find.byTooltip('管理标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();

      // 3d. _DailyReviewSheet 收藏与编辑标签期间结束会话
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        db = await DatabaseService.selectAccount('9002');
        await db.database;
      });
      final notes2 = NotesProvider();
      addTearDown(notes2.dispose);
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes2,
        child: const MaterialApp(home: NotesPage()),
      ));
      await pumpUntil(tester, () => !notes2.isLoading);
      await tester.tap(find.byTooltip('每日回顾'));
      await pumpUntil(
          tester, () => find.text('会话保护划线').evaluate().isNotEmpty);
      final inSheet = find.byType(BottomSheet);
      probe.afterUpdate = (table) {
        if (table == 'bookmarks') {
          probe.afterUpdate = null;
          unawaited(DatabaseService.endSession());
        }
      };
      await tester.tap(
          find.descendant(of: inSheet, matching: find.byTooltip('收藏')).first);
      await tester.pumpAndSettle();

      // 重新开会话测试 _DailyReviewSheet 编辑标签保存时会话结束
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(() async {
        db = await DatabaseService.selectAccount('9002');
        await db.database;
      });
      final notes3 = NotesProvider();
      addTearDown(notes3.dispose);
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes3,
        child: const MaterialApp(home: NotesPage(key: ValueKey('notes-tag-close'))),
      ));
      await pumpUntil(tester, () => !notes3.isLoading);
      await tester.tap(find.byTooltip('每日回顾'));
      await pumpUntil(
          tester, () => find.text('会话保护划线').evaluate().isNotEmpty);
      probe.afterCommit = () {
        probe.afterCommit = null;
        unawaited(DatabaseService.endSession());
      };
      await tester.tap(find
          .descendant(of: find.byType(BottomSheet), matching: find.byTooltip('编辑标签'))
          .first);
      await tester.pumpAndSettle();
      await tester.enterText(
          find.descendant(
              of: find.byType(AlertDialog), matching: find.byType(TextField)),
          '末标');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
    });
  });
}
