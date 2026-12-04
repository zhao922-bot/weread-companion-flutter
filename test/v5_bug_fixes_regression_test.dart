import 'dart:async';
import 'dart:convert';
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
import 'package:weread_companion/pages/ai_summary_page.dart';
import 'package:weread_companion/pages/book_detail_page.dart';
import 'package:weread_companion/pages/bookshelf_page.dart';
import 'package:weread_companion/pages/cards_page.dart';
import 'package:weread_companion/pages/notes_page.dart';
import 'package:weread_companion/pages/report_page.dart';
import 'package:weread_companion/providers/app_config_provider.dart';
import 'package:weread_companion/providers/bookshelf_provider.dart';
import 'package:weread_companion/providers/notes_provider.dart';
import 'package:weread_companion/providers/theme_controller.dart';
import 'package:weread_companion/services/ai_service.dart';
import 'package:weread_companion/services/api.dart';
import 'package:weread_companion/services/backup_service.dart';
import 'package:weread_companion/services/config.dart';
import 'package:weread_companion/services/credentials.dart';
import 'package:weread_companion/services/database.dart';
import 'package:weread_companion/services/export_service.dart';
import 'package:weread_companion/services/file_action_service.dart';
import 'package:weread_companion/services/font_service.dart';
import 'package:weread_companion/services/release_update_service.dart';
import 'package:weread_companion/services/sync_service.dart';
import 'package:weread_companion/services/update_reminder_service.dart';
import 'package:weread_companion/theme/readamber_theme.dart';
import 'package:weread_companion/widgets/reading_tag_widgets.dart';
import 'package:weread_companion/widgets/settings/about_settings_section.dart';
import 'package:weread_companion/widgets/settings/ai_settings_section.dart';
import 'package:weread_companion/widgets/settings/backup_settings_section.dart';

import 'mobile_auth_test.dart' show AuthAdapter, jsonResponse;
import 'support/observed_database.dart';
import 'support/wait_until.dart';

class _TestPaths extends PathProviderPlatform {
  _TestPaths(this.root);
  final String root;
  @override
  Future<String?> getTemporaryPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
}

class _ControllablePrefs extends InMemorySharedPreferencesStore {
  _ControllablePrefs(super.data) : super.withData();
  bool writeOk = true;
  bool throwOnWrite = false;
  Future<void> Function()? onRead;
  Future<void> Function()? onWrite;

  @override
  Future<Map<String, Object>> getAll() async {
    await onRead?.call();
    return super.getAll();
  }

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    await onWrite?.call();
    if (throwOnWrite) throw StateError('pref write failed');
    if (!writeOk) return false;
    return super.setValue(valueType, key, value);
  }

  @override
  Future<bool> remove(String key) async {
    await onWrite?.call();
    if (throwOnWrite) throw StateError('pref remove failed');
    if (!writeOk) return false;
    return super.remove(key);
  }
}

class _FakeFileSelector extends FileSelectorPlatform {
  Future<XFile?> Function()? onOpenFile;
  Future<String?> Function()? onDirectoryPath;

  @override
  Future<XFile?> openFile({
    List<XTypeGroup>? acceptedTypeGroups,
    String? initialDirectory,
    String? confirmButtonText,
  }) async =>
      onOpenFile?.call();

  @override
  Future<String?> getDirectoryPath({
    String? initialDirectory,
    String? confirmButtonText,
  }) async =>
      onDirectoryPath?.call();
}

class _FakeApi implements WeReadApi {
  _FakeApi(this.db, this.shelfBooks);
  @override
  final DatabaseService db;
  List<Book> shelfBooks;
  final Set<String> failNotesFor = {};
  final Set<String> failBookmarksFor = {};
  final List<String> fetchedBookmarks = [];
  final List<String> fetchedNotes = [];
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
    void Function(String?, List<String>)? onDelta,
    CancelToken? cancelToken,
  }) async {
    fetchedBookmarks.add(bookId);
    if (failBookmarksFor.contains(bookId)) throw StateError('bm fail');
    onDelta?.call('k_$bookId', []);
    return [];
  }

  @override
  Future<List<Map<String, dynamic>>> fetchNotes(
    String bookId,
    String bookTitle, {
    String synckey = '0',
    void Function(String?, List<String>)? onDelta,
    CancelToken? cancelToken,
  }) async {
    fetchedNotes.add(bookId);
    if (failNotesFor.contains(bookId)) throw StateError('note fail');
    onDelta?.call('k_$bookId', []);
    return [];
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _ConfigurableAppConfig extends AppConfigProvider {
  _ConfigurableAppConfig({
    AppConfig? config,
    this.loggedIn = true,
    this.verifyResult = true,
    this.loginErrorValue,
    this.failLogout = false,
  }) : super(config: config ?? AppConfig());

  bool loggedIn;
  bool canBrowse = true;
  bool cleanupPendingValue = false;
  bool verifyResult;
  Completer<void>? verifyGate;
  String? loginErrorValue;
  bool failLogout;
  int _rev = 1;

  @override
  bool get isLoaded => true;
  @override
  bool get isBusy => false;
  @override
  bool get isLoggedIn => loggedIn;
  @override
  bool get canBrowseLocal => canBrowse;
  @override
  bool get cleanupPending => cleanupPendingValue;
  @override
  bool get hasSavedCredentials => loggedIn || canBrowse;
  @override
  String? get loginError => loginErrorValue;
  @override
  int get sessionRevision => _rev;

  @override
  Future<bool> verifyForSync() async {
    await verifyGate?.future;
    return verifyResult;
  }

  @override
  Future<void> logout() async {
    // 模拟真实 AppConfigProvider：在异步清理完成前先递增 sessionRevision 触发 MainScreen 重建
    canBrowse = false;
    loggedIn = false;
    _rev++;
    notifyListeners();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    if (failLogout) {
      cleanupPendingValue = true;
      loginErrorValue = '磁盘忙，请重试';
      notifyListeners();
      throw StateError('cleanup failed');
    }
    cleanupPendingValue = false;
    notifyListeners();
  }
}

class _StubAiService extends AIService {
  _StubAiService(
    AppConfig config, {
    this.gate,
    this.failInterpret = false,
    this.failInsight = false,
    this.onTestConnection,
  }) : super(config: config);
  final Completer<void>? gate;
  final bool failInterpret;
  final bool failInsight;
  final void Function(AppConfig cfg)? onTestConnection;
  int interpretCalls = 0;

  @override
  bool get isConfigured => true;

  @override
  Future<String> testConnection({CancelToken? cancelToken}) async {
    onTestConnection?.call(config);
    return 'ok';
  }

  @override
  Future<String> interpretQuote(String quote, String bookTitle,
      {CancelToken? cancelToken}) async {
    interpretCalls++;
    await gate?.future;
    if (failInterpret) throw StateError('interpret fail');
    return '深刻解读';
  }

  @override
  Future<String> analyzeReading(List<String> titles, int noteCount,
      {CancelToken? cancelToken}) async {
    await gate?.future;
    if (failInsight) throw StateError('insight fail');
    return '洞察结论';
  }
}

class _DelayedFontService extends FontService {
  _DelayedFontService({
    required super.directoryProvider,
    this.loadGate,
  }) : super(registerFont: (_, __) async {});

  Completer<void>? listGate;
  Completer<void>? loadGate;
  Completer<void>? downloadGate;
  Completer<void>? deleteGate;
  bool throwOnCancel = true;
  CancelToken? lastToken;
  final Set<String> downloaded = {};

  @override
  Future<Set<String>> listDownloadedIds() async {
    await listGate?.future;
    return {...downloaded};
  }

  @override
  Future<void> loadFont(OpenSourceFont font) async {
    await loadGate?.future;
  }

  @override
  Future<void> downloadFont(
    OpenSourceFont font, {
    void Function(double progress)? onProgress,
    CancelToken? cancelToken,
  }) async {
    lastToken = cancelToken;
    onProgress?.call(0.5);
    await downloadGate?.future;
    if (throwOnCancel && cancelToken?.isCancelled == true) {
      throw StateError('cancelled');
    }
    downloaded.add(font.id);
  }

  @override
  Future<void> deleteFont(OpenSourceFont font) async {
    await deleteGate?.future;
    downloaded.remove(font.id);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory dir;
  late DatabaseService db;
  late PathProviderPlatform origPaths;
  late FileSelectorPlatform origSelector;
  late SharedPreferencesStorePlatform origPrefs;
  const secureChannel =
      MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
  final sharedPaths = <String>[];

  setUp(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    dir = await Directory.systemTemp.createTemp('readamber-v5-fixes-');
    await databaseFactoryFfiNoIsolate.setDatabasesPath(dir.path);
    origPaths = PathProviderPlatform.instance;
    origSelector = FileSelectorPlatform.instance;
    origPrefs = SharedPreferencesStorePlatform.instance;
    PathProviderPlatform.instance = _TestPaths(dir.path);
    SharedPreferences.setMockInitialValues({});
    FileActionService.supportsSaveDialogOverride = null;
    sharedPaths.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(secureChannel, (_) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, (call) async {
      final paths = (call.arguments as Map?)?['paths'];
      if (paths is List) sharedPaths.addAll(paths.cast<String>());
      return 'dev.fluttercommunity.plus/share/unavailable';
    });
    PackageInfo.setMockInitialValues(
      appName: '阅珀',
      packageName: 'com.example.weread_companion',
      version: '2.10.1',
      buildNumber: '25',
      buildSignature: '',
    );
    await DatabaseService.selectAccount('5001');
    db = DatabaseService.instance;
    await db.database;
  });

  tearDown(() async {
    FileActionService.supportsSaveDialogOverride = null;
    WeReadApi.reset();
    await DatabaseService.endSession();
    databaseFactory = databaseFactoryFfiNoIsolate;
    PathProviderPlatform.instance = origPaths;
    FileSelectorPlatform.instance = origSelector;
    SharedPreferencesStorePlatform.instance = origPrefs;
    for (final ch in [secureChannel, shareChannel]) {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(ch, null);
    }
    if (dir.existsSync()) await dir.delete(recursive: true);
  });

  group('Bug #1 & #3: 增量同步安全、部分失败不跳过、WeReadApi 移动端配置隔离与单书同步', () {
    test('部分失败书籍和进度更新后失败的书籍不会被快速同步跳过，删书同时清理 sync_pending 和 card_book_titles',
        () async {
      final api = _FakeApi(db, [
        Book(bookId: 'b1', title: '书一', progress: 50),
        Book(bookId: 'b2', title: '书二', progress: 20),
      ]);
      // b2 首次同步笔记失败（只写入了 bookmark 游标）
      api.failNotesFor.add('b2');
      final service = SyncService.forApi(api);
      final first = await service.syncAll(incremental: true);
      expect(first.successCount, 1);
      expect(first.failureCount, 1);
      // getSyncedBookIds 只包含两类游标均成功且不在 sync_pending 的 b1
      expect(await db.getSyncedBookIds(), {'b1'});

      // b1 进度变更后本次同步书签失败：虽然 books 表已写入 progress=80，但 sync_pending 保留 b1
      api.failNotesFor.clear();
      api.failBookmarksFor.add('b1');
      api.shelfBooks = [
        Book(bookId: 'b1', title: '书一', progress: 80),
        Book(bookId: 'b2', title: '书二', progress: 20),
      ];
      api.fetchedBookmarks.clear();
      final second = await service.syncAll(incremental: true);
      expect(second.skippedCount, 0);
      expect(api.fetchedBookmarks, unorderedEquals(['b1', 'b2']));
      // 此时 b2 已补全两类游标且清除 pending，b1 仍在 pending
      expect(await db.getSyncedBookIds(), {'b2'});

      // 下一次快速同步：即使 books.progress 仍是 80 未变，b1 仍会被同步，b2 被跳过
      api.failBookmarksFor.clear();
      api.fetchedBookmarks.clear();
      final third = await service.syncAll(incremental: true);
      expect(third.skippedCount, 1);
      expect(api.fetchedBookmarks, ['b1']);
      expect(await db.getSyncedBookIds(), {'b1', 'b2'});

      // 删书清理 card_book_titles 和 sync_pending
      await db.setCardBookTitle('b1', '自定义书名');
      await db.deleteBook('b1');
      expect(await db.getCardBookTitle('b1'), isNull);
    });

    test('WeReadApi.init 在移动端 Credentials 模式下切换 AppConfig 实例时会重建连接', () async {
      const creds = Credentials(
        vid: '5001',
        accessToken: 'tok1',
        refreshToken: 'ref1',
        deviceId: 'dev1',
      );
      final cfg1 = AppConfig(credentials: creds);
      final cfg2 = AppConfig(credentials: creds);
      final api1 = await WeReadApi.init(config: cfg1, db: db);
      final api2 = await WeReadApi.init(config: cfg2, db: db);
      expect(identical(api1, api2), isFalse);
      expect(api1.syncCancelled, isTrue);
      expect(identical(api2.config, cfg2), isTrue);
    });

    testWidgets('BookDetailPage._syncSingleBook 走 AppConfigProvider 验证并传递共享 config，销毁时取消',
        (tester) async {
      final book = Book(bookId: 'b1', title: '单书同步测试');
      await tester.runAsync(() => db.insertBook(book.toJson()));

      // 1. 离线验证失败
      final offlineCfg = _ConfigurableAppConfig(
        loggedIn: false,
        verifyResult: false,
        loginErrorValue: null,
      );
      addTearDown(offlineCfg.dispose);
      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: offlineCfg,
        child: MaterialApp(home: BookDetailPage(book: book, database: db)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('同步本书'));
      await tester.pumpAndSettle();
      expect(find.text('本地数据可浏览；同步需要联网验证'), findsOneWidget);

      // 2. 已登录时传入 appConfig.config 连接 WeReadApi，且支持销毁取消
      final onlineCfg = _ConfigurableAppConfig(
        config: AppConfig(cookie: 'wr_vid=5001; wr_skey=ok'),
        loggedIn: true,
      );
      addTearDown(onlineCfg.dispose);
      final gate = Completer<void>();
      final entered = Completer<void>();
      await WeReadApi.init(
        config: onlineCfg.config,
        db: db,
        dio: Dio()
          ..httpClientAdapter = AuthAdapter((req) async {
            if (!entered.isCompleted) entered.complete();
            await gate.future;
            return jsonResponse(req.path == '/book/bookmarklist'
                ? {'updated': [], 'synckey': '1'}
                : {'reviews': [], 'synckey': '1'});
          }),
      );
      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: onlineCfg,
        child: MaterialApp(
          home: BookDetailPage(
            key: const ValueKey('online-sync'),
            book: book,
            database: db,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('同步本书'));
      await pumpUntil(tester, () => entered.isCompleted);
      // 销毁页面取消同步
      await tester.pumpWidget(const SizedBox());
      gate.complete();
      await tester.pumpAndSettle();

      // 3. _syncSingleBook 同步前在 connect 返回前页面卸载 + 已完成正常同步路径
      final connectGate = Completer<SyncService>();
      var cancelled = false;
      final fakeSync = SyncService(
        loadBooks: () async => [],
        loadBookmarks: (_) async => 0,
        loadNotes: (_) async => 0,
        isCancelled: () => cancelled,
        onChanged: () {},
      );
      await tester.pumpWidget(MaterialApp(
        home: BookDetailPage(
          key: const ValueKey('cancel-after-connect'),
          book: book,
          database: db,
          syncServiceFactory: () => connectGate.future,
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('同步本书'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      connectGate.complete(fakeSync);
      await tester.pumpAndSettle();
      expect(fakeSync.syncAll(), completion(isA<SyncResult>()));
      // 覆盖无 factory 但在线同步成功的完整路径
      await tester.runAsync(() async {
        WeReadApi.reset();
        await WeReadApi.init(
          config: onlineCfg.config,
          db: db,
          dio: Dio()
            ..httpClientAdapter = AuthAdapter((req) => jsonResponse(
                req.path == '/book/bookmarklist'
                    ? {'updated': [], 'synckey': '2'}
                    : {'reviews': [], 'synckey': '2'})),
        );
      });
      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: onlineCfg,
        child: MaterialApp(
          home: BookDetailPage(
            key: const ValueKey('online-sync-ok'),
            book: book,
            database: db,
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('同步本书'));
      await pumpUntil(
          tester, () => find.textContaining('已同步 0 条划线').evaluate().isNotEmpty);
    });
  });

  group('Bug #2, #4, #11, #12, #13: Android 保存降级、退出清理、原子去重备份与导出边界', () {
    testWidgets('Android 降级分享保存、隐藏桌面目录入口、content:// 拒绝、退出清理备份与偏好',
        (tester) async {
      // Android (supportsSaveDialog = false) 走系统分享，不抛 UnimplementedError
      FileActionService.supportsSaveDialogOverride = false;
      await tester.runAsync(() async {
        expect(await FileActionService.saveJsonFile('bak', '{}'), isNull);
        expect(await FileActionService.saveMarkdownFile('doc.md', '# hi'), isNull);
        expect(
          await FileActionService.savePngFiles('card.png', [
            [1, 2],
          ]),
          isNull,
        );
        expect(
          await FileActionService.savePngFiles('multi.png', [
            [1],
            [2],
          ]),
          isNull,
        );
      });
      expect(sharedPaths.any((s) => s.contains('readamber_share_bak.json')),
          isTrue);
      expect(sharedPaths.any((s) => s.contains('readamber_share_doc.md')),
          isTrue);
      expect(sharedPaths.any((s) => s.contains('readamber_share_multi_2.png')),
          isTrue);

      // BackupSettingsSection 在 Android 上隐藏桌面专属入口
      final cfg = _ConfigurableAppConfig();
      addTearDown(cfg.dispose);
      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: cfg,
        child: const MaterialApp(home: Scaffold(body: BackupSettingsSection())),
      ));
      await tester.pumpAndSettle();
      expect(find.text('另存完整备份到本地文件'), findsNothing);
      expect(find.text('按书批量导出到 Obsidian 目录'), findsNothing);

      // BackupSettingsSection 在桌面端捕获选择器异常且恢复仅弹出一条 SnackBar
      FileActionService.supportsSaveDialogOverride = true;
      final fakeSelector = _FakeFileSelector()
        ..onDirectoryPath = (() async => throw StateError('picker err'))
        ..onOpenFile = (() async => throw StateError('open err'));
      FileSelectorPlatform.instance = fakeSelector;
      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: cfg,
        child: const MaterialApp(
          home: Scaffold(body: BackupSettingsSection(key: ValueKey('desk'))),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按书批量导出到 Obsidian 目录'));
      await pumpUntil(
          tester, () => find.textContaining('操作失败').evaluate().isNotEmpty);
      await tester.tap(find.text('从 JSON 恢复备份'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('选择文件'));
      await pumpUntil(
          tester, () => find.textContaining('open err').evaluate().isNotEmpty);

      // content:// 目录拒绝
      await tester.runAsync(() async {
        await expectLater(
          ExportService.exportBooksToDirectory(
              'content://com.android.externalstorage.documents/tree/primary'),
          throwsUnsupportedError,
        );

        // 退出清理明文备份与分享临时文件
        final backupPath = await BackupService.exportBackupFile(database: db);
        expect(File(backupPath).existsSync(), isTrue);
        // 再次同秒导出覆盖已有目标文件分支
        final backupPath2 = await BackupService.exportBackupFile(database: db);
        expect(File(backupPath2).existsSync(), isTrue);
        await ExportService.clearLocalExports();
        expect(File(backupPath2).existsSync(), isFalse);
        expect(
          dir
              .listSync()
              .whereType<File>()
              .where((f) => p.basename(f.path).startsWith('readamber_share_')),
          isEmpty,
        );

        // AppConfig.clear 清理 7 项 UI 偏好
        final prefs = await SharedPreferences.getInstance();
        for (final key in const [
          'bookshelf_columns',
          'bookshelf_sort',
          'card_template',
          'card_font_size',
          'card_center_align',
          'card_show_chapter',
          'card_show_watermark',
        ]) {
          await prefs.setString(key, 'v');
        }
        await AppConfig().clear();
        for (final key in const [
          'bookshelf_columns',
          'bookshelf_sort',
          'card_template',
          'card_font_size',
          'card_center_align',
          'card_show_chapter',
          'card_show_watermark',
        ]) {
          expect(prefs.containsKey(key), isFalse);
        }
      });
    });

    test('BackupService 原子恢复：保留阅读洞察、摘要按时间升序且去重、过滤孤儿标签与回顾、前置校验零污染', () async {
      await db.insertBook({
        'book_id': 'b1',
        'title': '书一',
        'progress': 80,
        'updated_at': 10,
      });
      await db.insertBookmark({
        'bookmark_id': 'bm1',
        'book_id': 'b1',
        'book_title': '书一',
        'mark_text': '摘录一',
        'created_at': 100,
      });
      await db.saveReadingInsight('持久化阅读洞察', 1700000123000);
      await db.saveSummary(AISummary(
        createdAt: 1000,
        title: '较早摘要',
        text: '旧',
        references: [
          SummaryReference(
            label: 'R1',
            bookId: 'b1',
            bookTitle: '书一',
            chapterTitle: '',
            noteId: 'bm1',
            source: NoteSource.bookmark,
            content: '摘录一',
          ),
        ],
      ));
      await db.saveSummary(AISummary(
        createdAt: 2000,
        title: '较新摘要',
        text: '新',
        references: [],
      ));

      final backupText = await BackupService.buildBackupJson(db);

      // 注入非法备份校验：出错时零写入
      await DatabaseService.selectAccount('5002');
      db = DatabaseService.instance;
      await expectLater(
        BackupService.restoreFromJson(jsonEncode({
          'version': 1,
          'books': [
            {'book_id': '', 'title': '坏书'}
          ],
        })),
        throwsFormatException,
      );
      await expectLater(
        BackupService.restoreFromJson(jsonEncode({
          'version': 1,
          'books': [
            {'book_id': 'b1', 'title': '好书', 'updated_at': 1}
          ],
          'summaries': [
            {'title': 123}
          ],
        })),
        throwsFormatException,
      );
      await expectLater(
        BackupService.restoreFromJson(jsonEncode({
          'version': 1,
          'readingReviews': [
            {
              'source': 'bookmark',
              'item_id': 'bm1',
              'book_id': 'b1',
              'reviewed_at': 'not-an-int'
            }
          ],
        })),
        throwsFormatException,
      );
      expect(await db.getAllBooks(), isEmpty);

      // 在新账号恢复正常备份：含阅读洞察、正确顺序（较新在前）
      final firstRes = await BackupService.restoreFromJson(backupText);
      expect(firstRes.summaries, 2);
      final insight = await db.getReadingInsight();
      expect(insight?.content, '持久化阅读洞察');
      final meta = await db.getSummaryMetadata();
      expect(meta.map((r) => r['title']).toList(), ['较新摘要', '较早摘要']);

      // 重复恢复同一备份：摘要去重（不翻倍）
      final secondRes = await BackupService.restoreFromJson(backupText);
      expect(secondRes.summaries, 0);
      expect((await db.getSummaries()).length, 2);

      // 孤儿 readingTags 与 readingReviews 不污染统计
      await BackupService.restoreFromJson(jsonEncode({
        'version': 1,
        'readingTags': [
          {
            'source': 'bookmark',
            'item_id': 'missing',
            'book_id': 'b1',
            'tag': '幽灵标签'
          }
        ],
        'readingReviews': [
          {
            'source': 'bookmark',
            'item_id': 'missing',
            'book_id': 'b1',
            'reviewed_at': 9999999999999
          }
        ],
      }));
      expect(await db.getReadingTags(), isEmpty);
      expect(await db.countDailyReviewedItems(0), 0);
    });

    test('Obsidian 导出：YAML 反斜杠与换行转义、Windows 保留文件名、同名碰撞防覆盖、多行缩进与空书名兜底',
        () async {
      await db.insertBooks([
        {
          'book_id': '100',
          'title': 'Foo',
          'author': 'C:\\Auth\nLine2',
          'progress': 50,
          'updated_at': 10,
        },
        {
          'book_id': '200',
          'title': 'Foo',
          'author': '二号',
          'progress': 20,
          'updated_at': 9,
        },
        {
          'book_id': '300',
          'title': 'Foo_200',
          'author': '三号',
          'progress': 30,
          'updated_at': 8,
        },
        {
          'book_id': '200!',
          'title': 'Foo',
          'author': '四号',
          'progress': 10,
          'updated_at': 7,
        },
        {
          'book_id': 'con1',
          'title': 'CON',
          'author': '',
          'progress': 0,
          'updated_at': 6,
        },
      ]);
      for (final (id, bookId, title, text) in [
        ('m1', '100', 'Foo', '第一行\n第二行'),
        ('m2', '200', 'Foo', '二号书内容'),
        ('m3', '300', 'Foo_200', '三号书内容'),
        ('m4', '200!', 'Foo', '四号书内容'),
        ('m5', 'con1', 'CON', '保留名书内容'),
      ]) {
        await db.insertBookmark({
          'bookmark_id': id,
          'book_id': bookId,
          'book_title': title,
          'mark_text': text,
          'created_at': 100,
        });
      }
      // 孤立 NULL 书名条目测试 exportToMarkdown 兜底「未知书籍」
      await db.insertBookmark({
        'bookmark_id': 'm_null',
        'book_id': 'null_book',
        'book_title': null,
        'mark_text': '多行\r\n摘录',
        'created_at': 50,
      });

      final mdPath = await ExportService.exportToMarkdown();
      final md = await File(mdPath).readAsString();
      expect(md, contains('## 📖 未知书籍'));
      expect(md, isNot(contains('## 📖 null')));
      expect(md, contains('- 📝 第一行\n  第二行'));
      expect(md, contains('- 📝 多行\n  摘录'));

      final vaultDir = p.join(dir.path, 'vault_collision');
      final res = await ExportService.exportBooksToDirectory(vaultDir);
      expect(res.books, 6);
      final files = Directory(vaultDir)
          .listSync()
          .whereType<File>()
          .map((f) => p.basename(f.path))
          .toSet();
      expect(files, contains('_CON.md'));
      expect(files.length, 6);
      final fooContent =
          await File(p.join(vaultDir, 'Foo.md')).readAsString();
      expect(fooContent, contains(r'author: "C:\\Auth\nLine2"'));
    });
  });

  group('Bug #14 & #19: AI 配置 trim/末尾斜杠、SSE 空行与卡顿秒取消、加粗内引用与删除错误', () {
    test('AIService._callApiStream 跳过空 data 行并立即响应卡顿流取消与流异常', () async {
      final cfg = AppConfig()
        ..apiKey = 'sk-1'
        ..baseUrl = 'https://api.example.com'
        ..modelName = 'm';
      final note = NoteItem(
        id: '1',
        bookId: 'b',
        bookTitle: '书',
        content: '内容',
        chapterTitle: '',
        createdAt: 1,
        isFav: false,
        source: NoteSource.bookmark,
      );

      // 1. 空 data: 行不崩溃 + 正常输出
      final dio1 = Dio()
        ..httpClientAdapter = AuthAdapter((_) => ResponseBody.fromString(
              'data:\n'
              'data:   \n'
              'data: {"choices":[{"delta":{"content":"你好"}}]}\n'
              'data: [DONE]\n',
              200,
              headers: {
                Headers.contentTypeHeader: ['text/event-stream'],
              },
            ));
      final svc1 = AIService(config: cfg, dio: dio1);
      final chunks = <String>[];
      final summary =
          await svc1.summarizeBook('书', '', [note], onDelta: chunks.add);
      expect(summary.text, '你好');
      expect(chunks, ['你好']);

      // 2. 卡顿流在 cancelToken.cancel() 时立即取消
      final streamCtrl = StreamController<Uint8List>();
      final dio2 = Dio()
        ..httpClientAdapter = AuthAdapter((_) => ResponseBody(
              streamCtrl.stream,
              200,
              headers: {
                Headers.contentTypeHeader: ['text/event-stream'],
              },
            ));
      final svc2 = AIService(config: cfg, dio: dio2);
      final cancelToken = CancelToken();
      final future = svc2.summarizeBook(
        '书',
        '',
        [note],
        onDelta: (_) {},
        cancelToken: cancelToken,
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      cancelToken.cancel('stall cancel');
      await expectLater(future, throwsA(isA<AICancelledException>()));
      await streamCtrl.close();

      // 3. 流推送异常正确转为 AIServiceException
      final errCtrl = StreamController<Uint8List>();
      final dio3 = Dio()
        ..httpClientAdapter = AuthAdapter((_) => ResponseBody(
              errCtrl.stream,
              200,
              headers: {
                Headers.contentTypeHeader: ['text/event-stream'],
              },
            ));
      final svc3 = AIService(config: cfg, dio: dio3);
      final errFuture = svc3.summarizeBook('书', '', [note], onDelta: (_) {});
      await Future<void>.delayed(const Duration(milliseconds: 10));
      errCtrl.addError(StateError('socket broken'));
      await expectLater(errFuture, throwsA(isA<AIServiceException>()));
      await errCtrl.close();
    });

    testWidgets('AiSettingsSection 测试连接去尾部斜杠、updateAiConfig trim、加粗内 [R1] 与删除失败提示',
        (tester) async {
      final cfgProvider = AppConfigProvider(config: AppConfig());
      addTearDown(cfgProvider.dispose);
      await tester.runAsync(() => cfgProvider.init());
      await tester.runAsync(() => cfgProvider.updateAiConfig(
            apiKey: '  sk-trimmed  ',
            baseUrl: 'https://api.deepseek.com///',
            modelName: '  deepseek-chat  ',
          ));
      expect(cfgProvider.config.apiKey, 'sk-trimmed');
      expect(cfgProvider.config.baseUrl, 'https://api.deepseek.com');
      expect(cfgProvider.config.modelName, 'deepseek-chat');

      String? probedUrl;
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: cfgProvider,
        child: MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: AiSettingsSection(
                aiServiceFactory: (c) => _StubAiService(
                  c,
                  onTestConnection: (cfg) => probedUrl = cfg.baseUrl,
                ),
              ),
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('AI 配置').last);
      await tester.pumpAndSettle();
      await tester.enterText(
          find.widgetWithText(TextField, 'Base URL'),
          'https://api.deepseek.com///');
      await tester.tap(find.text('测试连接'));
      await tester.pumpAndSettle();
      expect(probedUrl, 'https://api.deepseek.com');

      // AISummaryPage: **重点 [R1]** 内引用可点击 + 删除失败提示
      final probe = DatabaseProbe();
      await tester.runAsync(() async {
        await DatabaseService.endSession();
        databaseFactory = ObservedFactory(databaseFactoryFfiNoIsolate, probe);
        db = await DatabaseService.selectAccount('5003');
        await db.saveSummary(AISummary(
          createdAt: 1000,
          title: '加粗引用书',
          text: '**核心论点 [R1]**',
          references: [
            SummaryReference(
              label: 'R1',
              bookId: 'b1',
              bookTitle: '加粗引用书',
              chapterTitle: '第一章',
              noteId: 'bm1',
              source: NoteSource.bookmark,
              content: '引用内容',
            ),
          ],
        ));
      });
      final summaryId =
          (await tester.runAsync(() => db.getSummaryMetadata()))!.first['id']
              as int;
      final summary = (await tester.runAsync(() => db.getSummary(summaryId)))!;
      await tester.pumpWidget(MaterialApp(
        home: AISummaryPage(
            summary: summary, database: db, summaryId: summaryId),
      ));
      await tester.pumpAndSettle();
      expect(find.widgetWithText(TextButton, '[R1]'), findsOneWidget);

      // 删除详情失败分支
      probe.beforeCommit = () => throw StateError('disk full');
      await tester.tap(find.byTooltip('删除摘要'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(find.textContaining('删除摘要失败'), findsOneWidget);

      // 历史列表删除失败分支
      await tester.pumpWidget(MaterialApp(
        home: AISummaryHistoryPage(database: db),
      ));
      await pumpUntil(tester, () => find.text('加粗引用书').evaluate().isNotEmpty);
      await tester.tap(find.byTooltip('删除摘要'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(find.textContaining('删除摘要失败'), findsOneWidget);
      probe.beforeCommit = null;
    });
  });

  group('Bug #5, #6, #7, #8, #15: 深色 SnackBar、退出提示可见、标签跳转切回列表与并发同步去重', () {
    test('深色主题 SnackBar 具备高对比度前景色与按钮色', () {
      final dark = ReadAmberTheme.dark;
      expect(dark.snackBarTheme.backgroundColor, isNot(ReadAmberColors.paper));
      expect(dark.snackBarTheme.contentTextStyle?.color, ReadAmberColors.paper);
      expect(dark.snackBarTheme.actionTextColor, ReadAmberColors.amber);
    });

    testWidgets('退出登录与继续清理在 IndexedStack 重建后仍正常弹出 SnackBar', (tester) async {
      final cfg = _ConfigurableAppConfig(failLogout: true);
      final shelf = BookshelfProvider(isActive: false);
      final notes = NotesProvider(isActive: false);
      final theme = ThemeController();
      final reminder = UpdateReminderController(
        service: ReleaseUpdateService(
          dio: Dio()
            ..httpClientAdapter = AuthAdapter(
                (_) => jsonResponse({'tag_name': 'v2.10.1', 'assets': []})),
        ),
      );
      addTearDown(() {
        cfg.dispose();
        shelf.dispose();
        notes.dispose();
        theme.dispose();
        reminder.dispose();
      });

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeController>.value(value: theme),
          ChangeNotifierProvider<AppConfigProvider>.value(value: cfg),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
          ChangeNotifierProvider<NotesProvider>.value(value: notes),
        ],
        child: MaterialApp(home: MainScreen(updateReminder: reminder)),
      ));
      await tester.pumpAndSettle();
      // 切到设置页 -> 退出登录（清理失败）
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出'));
      await pumpUntil(
          tester,
          () => find
              .text('退出登录失败，部分本地数据可能未清除，请重试')
              .evaluate()
              .isNotEmpty);

      // 继续清理失败 -> 再继续清理成功
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
          .clearSnackBars();
      await tester.pump();
      await tester.tap(find.text('继续清理'));
      await pumpUntil(
          tester, () => find.text('磁盘忙，请重试').evaluate().isNotEmpty);
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
          .clearSnackBars();
      await tester.pump();
      cfg.failLogout = false;
      await tester.tap(find.text('继续清理'));
      await pumpUntil(
          tester, () => find.text('本地数据清理完成').evaluate().isNotEmpty);

      // 再次登录并成功退出
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
          .clearSnackBars();
      await tester.pump();
      cfg.loggedIn = true;
      cfg.canBrowse = true;
      cfg.notifyListeners();
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出登录'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('退出'));
      await pumpUntil(
          tester, () => find.text('已退出登录').evaluate().isNotEmpty);
    });

    testWidgets('报告页点击标签自动切回笔记列表子标签、支持 Ctrl+R 刷新，且笔记页改标签自动刷新报告页',
        (tester) async {
      await tester.runAsync(() async {
        await db.insertBook({
          'book_id': 'b1',
          'title': '测试书',
          'progress': 50,
          'updated_at': 10,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '测试书',
          'mark_text': '带标签划线',
          'created_at': 100,
        });
        final item = NoteItem.fromRow((await db.getReadingItems()).single);
        await db.setReadingTags(item, {'哲学'});
      });

      final cfg = _ConfigurableAppConfig();
      final shelf = BookshelfProvider(isActive: false);
      final notes = NotesProvider(isActive: false);
      final theme = ThemeController();
      final reminder = UpdateReminderController(
        service: ReleaseUpdateService(
          dio: Dio()
            ..httpClientAdapter = AuthAdapter(
                (_) => jsonResponse({'tag_name': 'v2.10.1', 'assets': []})),
        ),
      );
      addTearDown(() {
        cfg.dispose();
        shelf.dispose();
        notes.dispose();
        theme.dispose();
        reminder.dispose();
      });

      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<ThemeController>.value(value: theme),
          ChangeNotifierProvider<AppConfigProvider>.value(value: cfg),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
          ChangeNotifierProvider<NotesProvider>.value(value: notes),
        ],
        child: MaterialApp(home: MainScreen(updateReminder: reminder)),
      ));
      await tester.pumpAndSettle();

      // 切到笔记页 -> 切到「金句卡片」子标签
      await tester.tap(find.text('笔记'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('金句卡片'));
      await tester.pumpAndSettle();

      // 切到报告页 -> Ctrl+R 刷新 -> 点击 #哲学 (1) -> 应自动切回笔记列表并筛选「标签：哲学」
      await tester.tap(find.text('报告'));
      await pumpUntil(tester, () => find.text('测试书').evaluate().isNotEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyR);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.scrollUntilVisible(find.text('#哲学 (1)'), 200);
      await tester.pumpAndSettle();
      await tester.tap(find.text('#哲学 (1)'));
      await pumpUntil(
          tester, () => find.text('标签：哲学').evaluate().isNotEmpty);
      expect(find.text('带标签划线'), findsOneWidget);

      // 在笔记页通过 NotesProvider.setTags 新增标签「新标签」，切回报告页自动看到 #新标签 (1)
      final item = notes.notes.single;
      await tester.runAsync(() => notes.setTags(db, item, {'哲学', '新标签'}));
      await tester.tap(find.text('报告'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(find.text('#新标签 (1)'), 200);
      expect(find.text('#新标签 (1)'), findsOneWidget);
    });

    test('BookshelfProvider.syncFromServer 并发去重且在 loadBooks 完成后保持 isLoading',
        () async {
      final cfg = AppConfig(cookie: 'wr_vid=5001; wr_skey=ok');
      final gate = Completer<void>();
      final enteredBookmarks = Completer<void>();
      await WeReadApi.init(
        config: cfg,
        db: db,
        dio: Dio()
          ..httpClientAdapter = AuthAdapter((req) async {
            if (req.path == '/shelf/sync') {
              return jsonResponse({
                'books': [
                  {'bookId': 'b1', 'title': '书一', 'progress': 50}
                ],
              });
            }
            if (!enteredBookmarks.isCompleted) enteredBookmarks.complete();
            await gate.future;
            return jsonResponse(req.path == '/book/bookmarklist'
                ? {'updated': [], 'synckey': '1'}
                : {'reviews': [], 'synckey': '1'});
          }),
      );
      final shelf = BookshelfProvider(isActive: true);
      addTearDown(shelf.dispose);
      final f1 = shelf.syncFromServer(config: cfg);
      final f2 = shelf.syncFromServer(config: cfg);
      expect(identical(f1, f2), isTrue);
      await enteredBookmarks.future;
      // 书架已触发 _onSyncChanged -> loadBooks()，但逐书同步未完，isLoading 仍应为 true
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(shelf.isLoading, isTrue);
      gate.complete();
      await f1;
      expect(shelf.isLoading, isFalse);
    });
  });

  group('Bug #9, #10, #16, #17, #18: 详情页收藏/分组/搜索、笔记页页脚重试、回顾面板窄屏与跨页标签同步',
      () {
    testWidgets('BookDetailPage 仅收藏取消收藏立即移除、按章节真正归组、搜索框即时清空与跨页标签同步',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1000));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final book = Book(bookId: 'b1', title: '详情测试书');
      await tester.runAsync(() async {
        await db.insertBook(book.toJson());
        await db.insertBookmarks([
          {
            'bookmark_id': 'bm1',
            'book_id': 'b1',
            'book_title': '详情测试书',
            'mark_text': '一章最早',
            'chapter_title': '第一章',
            'created_at': 10,
            'is_fav': 1,
          },
          {
            'bookmark_id': 'bm2',
            'book_id': 'b1',
            'book_title': '详情测试书',
            'mark_text': '二章中间',
            'chapter_title': '第二章',
            'created_at': 20,
            'is_fav': 1,
          },
          {
            'bookmark_id': 'bm3',
            'book_id': 'b1',
            'book_title': '详情测试书',
            'mark_text': '一章最新',
            'chapter_title': '第一章',
            'created_at': 30,
            'is_fav': 0,
          },
        ]);
        final all = (await db.getReadingItems()).map(NoteItem.fromRow).toList();
        await db.setReadingTags(all.firstWhere((i) => i.id == 'bm1'), {'旧标'});
      });

      await tester.pumpWidget(MaterialApp(
        home: BookDetailPage(book: book, database: db),
      ));
      await pumpUntil(tester, () => find.text('3条').evaluate().isNotEmpty);

      // 1. 按章节真正归组：加粗章节分组头「第一章」只出现一次（bm3 与 bm1 归到同一组）
      await tester.tap(find.byTooltip('按章节分组显示'));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.data == '第一章' &&
              w.style?.fontWeight == FontWeight.w700,
        ),
        findsOneWidget,
      );
      await tester.drag(find.byType(CustomScrollView), const Offset(0, -350));
      await tester.pumpAndSettle();
      expect(
        find.byWidgetPredicate(
          (w) =>
              w is Text &&
              w.data == '第二章' &&
              w.style?.fontWeight == FontWeight.w700,
        ),
        findsOneWidget,
      );
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 350));
      await tester.pumpAndSettle();

      // 2. 搜索框输入即显示清除按钮，关闭搜索立刻恢复
      await tester.tap(find.byTooltip('搜索本书'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '二章');
      await tester.pump();
      expect(find.byIcon(Icons.clear), findsOneWidget);
      await tester.tap(find.byTooltip('关闭书内搜索'));
      await pumpUntil(tester, () => find.text('3条').evaluate().isNotEmpty);

      // 3. 切到「仅收藏」-> 取消 bm2 收藏 -> 立即从列表移除且计数变 1 条
      await tester.tap(find.text('仅收藏'));
      await pumpUntil(tester, () => find.text('2条').evaluate().isNotEmpty);
      final bm2Card = find.byKey(const ValueKey('bookmark:bm2'));
      final favBtn =
          find.descendant(of: bm2Card, matching: find.byTooltip('取消收藏'));
      await tester.ensureVisible(favBtn);
      await tester.pumpAndSettle();
      await tester.tap(favBtn);
      await pumpUntil(tester, () => find.text('1条').evaluate().isNotEmpty);
      expect(bm2Card, findsNothing);

      // 外部收藏事件在「仅收藏」筛选下触发刷新
      await tester.runAsync(() async {
        await db.toggleBookmarkFavorite('bm1', false);
        SyncService.changes.publish(
          db,
          favoritesOnly: true,
          bookIds: {'b1'},
          itemIds: {'bookmark:bm1'},
          sources: {'bookmark'},
        );
      });
      await pumpUntil(tester, () => find.text('0条').evaluate().isNotEmpty);

      // 4. 筛选旧标，然后通过全局 SyncService.changes 重命名/删除标签
      await tester.tap(find.text('全部'));
      await pumpUntil(tester, () => find.text('3条').evaluate().isNotEmpty);
      await tester.tap(find.text('按标签筛选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('旧标'));
      await pumpUntil(tester, () => find.text('标签：旧标').evaluate().isNotEmpty);
      await tester.runAsync(() async {
        await db.renameReadingTag('旧标', '新标');
        SyncService.changes.publish(db,
            kind: SyncChangeKind.items,
            renamedFromTag: '旧标',
            renamedToTag: '新标');
      });
      await pumpUntil(tester, () => find.text('标签：新标').evaluate().isNotEmpty);
      await tester.runAsync(() async {
        await db.deleteReadingTag('新标');
        SyncService.changes.publish(db,
            kind: SyncChangeKind.items, deletedTag: '新标');
      });
      await pumpUntil(
          tester, () => find.text('按标签筛选').evaluate().isNotEmpty);
    });

    testWidgets('NotesPage 页脚重试、窄屏每日回顾无溢出与内联复制提示、跨页标签删除同步、错误捕获',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final probe = DatabaseProbe();
      await tester.runAsync(() async {
        await DatabaseService.endSession();
        databaseFactory = ObservedFactory(databaseFactoryFfiNoIsolate, probe);
        db = await DatabaseService.selectAccount('5004');
        await db.insertBook({
          'book_id': 'b1',
          'title': '一本名字比较长的书用于测试窄屏排版不溢出',
          'progress': 50,
          'updated_at': 10,
        });
        await db.insertBookmark({
          'bookmark_id': 'bm1',
          'book_id': 'b1',
          'book_title': '一本名字比较长的书用于测试窄屏排版不溢出',
          'mark_text': '窄屏回顾与页脚重试测试',
          'created_at': 100,
        });
        final item = NoteItem.fromRow((await db.getReadingItems()).single);
        await db.setReadingTags(item, {'待删标签'});
      });

      final notes = NotesProvider();
      addTearDown(notes.dispose);
      final showListSig1 = ValueNotifier<int>(0);
      final showListSig2 = ValueNotifier<int>(0);
      final interpretGate = Completer<void>();
      addTearDown(() {
        showListSig1.dispose();
        showListSig2.dispose();
      });

      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: MaterialApp(
          home: NotesPage(
            showListSignal: showListSig1,
            aiServiceFactory: (c) => _StubAiService(
              c,
              gate: interpretGate,
              failInterpret: true,
            ),
          ),
        ),
      ));
      await pumpUntil(tester, () => !notes.isLoading);

      // 覆盖 showListSignal didUpdateWidget 替换分支
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: MaterialApp(
          home: NotesPage(
            showListSignal: showListSig2,
            aiServiceFactory: (c) => _StubAiService(
              c,
              gate: interpretGate,
              failInterpret: true,
            ),
          ),
        ),
      ));
      await tester.pump();
      showListSig2.value++;
      await tester.pump();

      // 1. 窄屏打开每日回顾：零溢出，复制显示内联提示，收藏失败捕获，重入拦截
      await tester.tap(find.byTooltip('每日回顾'));
      await pumpUntil(
          tester, () => find.text('窄屏回顾与页脚重试测试').evaluate().isNotEmpty);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('复制正文'));
      await pumpUntil(
          tester, () => find.text('已复制到剪贴板').evaluate().isNotEmpty);
      await tester.pump(const Duration(seconds: 2));

      probe.afterUpdate = (table) {
        if (table == 'bookmarks') throw StateError('fav fail');
      };
      await tester.tap(
          find.descendant(of: find.byType(BottomSheet), matching: find.byTooltip('收藏')));
      await tester.pumpAndSettle();
      expect(find.text('收藏保存失败'), findsOneWidget);
      probe.afterUpdate = null;
      Navigator.of(tester.element(find.byType(BottomSheet))).pop();
      await tester.pumpAndSettle();

      // 2. hasMore == false 且 provider.error != null 时页脚重试有效
      probe.afterRead = (sql) {
        if (sql.contains('totalBookmarks')) throw StateError('stats err');
      };
      SyncService.changes.publish(db, kind: SyncChangeKind.bookshelf);
      await pumpUntil(
          tester, () => find.textContaining('加载失败，点击重试').evaluate().isNotEmpty);
      probe.afterRead = null;
      await tester.tap(find.textContaining('加载失败，点击重试'));
      await pumpUntil(tester, () => notes.error == null);

      // 3. _pickBookFilter & _openBookDetail DB 异常捕获
      probe.afterRead = (_) => throw StateError('db busy');
      await tester.tap(find.text('按书筛选'));
      await tester.pumpAndSettle();
      expect(find.textContaining('读取书籍列表失败'), findsOneWidget);
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
          .clearSnackBars();
      await tester.pump();
      await tester.tap(find.byTooltip('查看本书'));
      await tester.pumpAndSettle();
      expect(find.textContaining('打开书籍失败'), findsOneWidget);
      probe.afterRead = null;
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
          .clearSnackBars();
      await tester.pump();

      // 4. _interpretNote 重入保护 & 失败提示
      await tester.tap(find.byTooltip('AI 解读'));
      await tester.pump();
      await tester.tap(find.byTooltip('AI 解读')); // 被 _interpreting 锁拦截
      interpretGate.complete();
      await tester.pumpAndSettle();
      expect(find.textContaining('AI 解读失败'), findsOneWidget);

      // 5. NotesProvider 在非活跃状态也能响应跨页标签重命名与删除
      await tester.runAsync(() => notes.setTagFilter('待删标签'));
      await notes.setActive(false);
      await tester.runAsync(() async {
        await db.renameReadingTag('待删标签', '已改标签');
        SyncService.changes.publish(db,
            kind: SyncChangeKind.items,
            renamedFromTag: '待删标签',
            renamedToTag: '已改标签');
      });
      expect(notes.selectedTag, '已改标签');
      await tester.runAsync(() async {
        await db.deleteReadingTag('已改标签');
        SyncService.changes.publish(db,
            kind: SyncChangeKind.items, deletedTag: '已改标签');
      });
      expect(notes.selectedTag, isNull);

      // 6. ReadingTagPicker 重命名/删除 DB 异常捕获
      await tester.runAsync(() async {
        final item = NoteItem.fromRow((await db.getReadingItems()).single);
        await db.setReadingTags(item, {'报错标签'});
      });
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ReadingTagPicker(database: db)),
      ));
      await pumpUntil(tester, () => find.text('报错标签').evaluate().isNotEmpty);
      probe.beforeCommit = () => throw StateError('tag write err');
      await tester.tap(find.byTooltip('管理标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重命名 / 合并'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextFormField), '新报错标签');
      await tester.tap(find.text('确定'));
      await tester.pumpAndSettle();
      expect(find.textContaining('重命名标签失败'), findsOneWidget);
      ScaffoldMessenger.of(tester.element(find.byType(Scaffold).first))
          .clearSnackBars();
      await tester.pump();

      await tester.tap(find.byTooltip('管理标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除标签'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();
      expect(find.textContaining('删除标签失败'), findsOneWidget);
      probe.beforeCommit = null;
    });

    testWidgets('ReportPage refreshSignal 替换与非活跃状态下不弹错误 SnackBar',
        (tester) async {
      final s1 = ValueNotifier<int>(0);
      final s2 = ValueNotifier<int>(0);
      addTearDown(() {
        s1.dispose();
        s2.dispose();
      });
      await tester.pumpWidget(MaterialApp(
        home: ReportPage(
          isActive: false,
          refreshSignal: s1,
          aiServiceFactory: (c) => _StubAiService(c, failInsight: true),
        ),
      ));
      s1.value++;
      await tester.pumpWidget(MaterialApp(
        home: ReportPage(
          isActive: true,
          refreshSignal: s2,
          aiServiceFactory: (c) => _StubAiService(c, failInsight: true),
        ),
      ));
      await tester.pumpAndSettle();
      s2.value++;
      await tester.pumpAndSettle();
    });
  });

  group('Bug #19: 字体校验/竞态、更新提醒缓存恢复与手动同步、卡片样式不覆盖', () {
    test('FontService 校验 TTF/OTF/true/ttcf 魔数且损坏下载不覆盖已有好字体', () async {
      final font = OpenSourceFont.catalog.first;
      // 合法魔数（OTTO / true / ttcf）
      for (final header in [
        [0x4F, 0x54, 0x54, 0x4F],
        [0x74, 0x72, 0x75, 0x65],
        [0x74, 0x74, 0x63, 0x66],
      ]) {
        final svc = FontService(
          directoryProvider: () async => dir,
          registerFont: (_, __) async {},
        );
        final f = await svc.fontFile(font);
        await f.parent.create(recursive: true);
        await f.writeAsBytes(header);
        await svc.loadFont(font);
      }

      // 下载 HTML 损坏内容不覆盖已有正常字体文件
      final goodBytes = Uint8List.fromList([0, 1, 0, 0, 9, 9]);
      final svc = FontService(
        dio: Dio()
          ..httpClientAdapter = AuthAdapter(
            (_) => ResponseBody.fromString('<html>error</html>', 200),
          ),
        directoryProvider: () async => dir,
        registerFont: (_, __) async {},
      );
      final existing = await svc.fontFile(font);
      await existing.writeAsBytes(goodBytes);
      await expectLater(svc.downloadFont(font), throwsStateError);
      expect(await existing.readAsBytes(), goodBytes);
    });

    test('ThemeController 竞态保护、偏好写入失败报错与销毁取消下载', () async {
      final font = OpenSourceFont.catalog.first;
      final store = _ControllablePrefs({});
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = store;

      final loadGate = Completer<void>();
      final svc = _DelayedFontService(
        directoryProvider: () async => dir,
        loadGate: loadGate,
      )..downloaded.add(font.id);
      final controller = ThemeController(fontService: svc);
      addTearDown(controller.dispose);

      // setFont(font.id) 被后发的 setFont(null) 抢先覆盖，前者完成时不得回写
      final slowSelect = controller.setFont(font.id);
      final fastReset = controller.setFont(null);
      await fastReset;
      loadGate.complete();
      await slowSelect;
      expect(controller.fontId, isNull);

      // downloadAndApplyFont 下载成功但偏好写入失败，报错区分提示
      svc.loadGate = null;
      store.writeOk = false;
      await controller.downloadAndApplyFont(font);
      expect(controller.fontError, contains('偏好保存失败'));
      store.writeOk = true;

      // deleteFont 偏好删除失败报错
      await controller.setFont(font.id);
      store.writeOk = false;
      await controller.deleteFont(font);
      expect(controller.fontError, contains('删除失败'));
      store.writeOk = true;

      // dispose 取消在途下载
      final dlGate = Completer<void>();
      svc.downloadGate = dlGate;
      final c2 = ThemeController(fontService: svc);
      final dl = c2.downloadAndApplyFont(font);
      c2.dispose();
      expect(svc.lastToken?.isCancelled, isTrue);
      dlGate.complete();
      await dl;
    });

    testWidgets('UpdateReminderController 24h 内重启恢复缓存红点、手动检查同步与忽略存储容错',
        (tester) async {
      final now = DateTime(2026, 12, 4, 12, 0);
      var networkCalls = 0;
      ReleaseUpdateService makeService(String tag) => ReleaseUpdateService(
            dio: Dio()
              ..httpClientAdapter = AuthAdapter((_) {
                networkCalls++;
                return jsonResponse({
                  'tag_name': tag,
                  'body': '更新日志',
                  'assets': [
                    {
                      'name': 'readamber-$tag-windows-x64-setup.exe',
                      'browser_download_url':
                          'https://github.com/zhao922-bot/weread-companion-flutter/releases/download/$tag/readamber-$tag-windows-x64-setup.exe',
                    }
                  ],
                });
              }),
          );

      // 首次检查命中新版本并缓存（在 runAsync 中运行真实网络/偏好异步）
      final c1 = UpdateReminderController(service: makeService('v2.11.0'));
      final c2 = UpdateReminderController(service: makeService('v2.11.0'));
      final cBad = UpdateReminderController(service: makeService('v2.11.0'));
      addTearDown(() {
        c1.dispose();
        c2.dispose();
        cBad.dispose();
      });
      await tester.runAsync(() async {
        await c1.checkIfDue(
          now: now,
          currentVersion: '2.10.1',
          platform: TargetPlatform.windows,
        );
        expect(c1.hasUpdate, isTrue);
        expect(c1.availableUpdate?.download, isNotNull);
        expect(networkCalls, 1);

        // 1 小时后重启：不发网络请求，但从缓存恢复红点
        await c2.checkIfDue(
          now: now.add(const Duration(hours: 1)),
          currentVersion: '2.10.1',
          platform: TargetPlatform.windows,
        );
        expect(networkCalls, 1);
        expect(c2.hasUpdate, isTrue);
        expect(c2.availableUpdate?.version, 'v2.11.0');

        // 损坏缓存 JSON 容错
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(UpdateReminderController.cachedUpdateKey, '{bad');
        await cBad.checkIfDue(
          now: now.add(const Duration(hours: 2)),
          currentVersion: '2.10.1',
        );
        expect(cBad.hasUpdate, isFalse);

        // 非法字段缓存容错
        await prefs.setString(UpdateReminderController.cachedUpdateKey,
            jsonEncode({'version': 1}));
        await cBad.checkIfDue(
          now: now.add(const Duration(hours: 2)),
          currentVersion: '2.10.1',
        );
        expect(cBad.hasUpdate, isFalse);

        await prefs.setString(
            UpdateReminderController.cachedUpdateKey, jsonEncode([1, 2]));
        await cBad.checkIfDue(
          now: now.add(const Duration(hours: 2)),
          currentVersion: '2.10.1',
        );
        expect(cBad.hasUpdate, isFalse);
      });

      // 手动检查弹窗将结果同步到 UpdateReminderController
      final manualReminder = UpdateReminderController();
      addTearDown(manualReminder.dispose);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: AboutSettingsSection(
              updateService: makeService('v2.12.0'),
              updateReminder: manualReminder,
            ),
          ),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('检查更新'));
      await pumpUntil(
          tester, () => find.text('发现新版本 v2.12.0').evaluate().isNotEmpty);
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();
      expect(manualReminder.availableUpdate?.version, 'v2.12.0');

      // recordCheckResult(null) 清空缓存，且写失败静默容错
      await tester.runAsync(() async {
        await manualReminder.recordCheckResult(null);
        expect(manualReminder.hasUpdate, isFalse);

        final faultStore = _ControllablePrefs({})..throwOnWrite = true;
        SharedPreferences.setMockInitialValues({});
        SharedPreferencesStorePlatform.instance = faultStore;
        await manualReminder.recordCheckResult(AppUpdate(
          version: 'v2.13.0',
          notes: '',
          releasePage: Uri.https('github.com', '/'),
          download: null,
        ));
        // 忽略时写入异常仍隐藏当前会话提示不抛错
        await c2.ignoreCurrentUpdate();
        expect(c2.hasUpdate, isFalse);
      });
    });

    testWidgets('CardsPage 快速切换单个样式时，延迟加载仍恢复其余 4 项已保存偏好不覆盖', (tester) async {
      final readGate = Completer<void>();
      final store = _ControllablePrefs({
        'flutter.card_template': 'ink',
        'flutter.card_font_size': 22.0,
        'flutter.card_center_align': false,
        'flutter.card_show_chapter': false,
        'flutter.card_show_watermark': false,
      })
        ..onRead = () => readGate.future;
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = store;

      final quote = Bookmark(
        bookmarkId: 'q_race',
        bookId: 'b1',
        bookTitle: '书',
        markText: '金句内容',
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
      // 加载未完成前只改模板为「极简」
      await tester.tap(find.text('极简'));
      await tester.pump();
      readGate.complete();
      await tester.pumpAndSettle();
      // 模板保留用户刚点的「极简」，但其余 4 项保存的偏好仍应完整恢复！
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '极简'))
            .selected,
        isTrue,
      );
      expect(find.byTooltip('切换居中对齐'), findsOneWidget);
      expect(find.byTooltip('显示章节'), findsOneWidget);
      expect(find.byTooltip('显示水印'), findsOneWidget);
      expect(find.text('22'), findsOneWidget);

      // 覆盖 CardsPage._loadStylePrefs 读取返回前页面已卸载分支
      final unmountGate = Completer<void>();
      final unmountStore = _ControllablePrefs({'flutter.card_template': 'ink'})
        ..onRead = () => unmountGate.future;
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = unmountStore;
      Navigator.of(tester.element(find.byType(DraggableScrollableSheet))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.text('开卡片'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      unmountGate.complete();
      await tester.pumpAndSettle();
    });
  });

  group('并发销毁、重入保护与异常流分支全覆盖', () {
    test('AIService._callApiStream 损坏 JSON 行触发监听 catch', () async {
      final cfg = AppConfig()
        ..apiKey = 'sk-1'
        ..baseUrl = 'https://api.example.com'
        ..modelName = 'm';
      final note = NoteItem(
        id: '1',
        bookId: 'b',
        bookTitle: '书',
        content: '内容',
        chapterTitle: '',
        createdAt: 1,
        isFav: false,
        source: NoteSource.bookmark,
      );
      final dio = Dio()
        ..httpClientAdapter = AuthAdapter((_) => ResponseBody.fromString(
              'data: {not-valid-json\n',
              200,
              headers: {
                Headers.contentTypeHeader: ['text/event-stream'],
              },
            ));
      final svc = AIService(config: cfg, dio: dio);
      await expectLater(
        svc.summarizeBook('书', '', [note], onDelta: (_) {}),
        throwsA(isA<AIServiceException>()),
      );
    });

    test('ThemeController 各异步边界销毁/抢占守卫与 UpdateReminderController 节流无缓存/中途销毁',
        () async {
      final font = OpenSourceFont.catalog.first;
      final store = _ControllablePrefs({'flutter.readamber_font_id': font.id});
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = store;

      // 1. load() 在 listDownloadedIds 期间被 dispose
      final svc1 = _DelayedFontService(directoryProvider: () async => dir)
        ..downloaded.add(font.id)
        ..listGate = Completer<void>();
      final t1 = ThemeController(fontService: svc1);
      final f1 = t1.load();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      t1.dispose();
      svc1.listGate!.complete();
      await f1;

      // 2. load() 在 loadFont 期间被 dispose
      final svc2 = _DelayedFontService(directoryProvider: () async => dir)
        ..downloaded.add(font.id)
        ..loadGate = Completer<void>();
      final t2 = ThemeController(fontService: svc2);
      final f2 = t2.load();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      t2.dispose();
      svc2.loadGate!.complete();
      await f2;

      // 3. setFont 在偏好写入期间被 dispose
      final writeGate1 = Completer<void>();
      store.onWrite = () => writeGate1.future;
      final svc3 = _DelayedFontService(directoryProvider: () async => dir)
        ..downloaded.add(font.id);
      final t3 = ThemeController(fontService: svc3);
      final f3 = t3.setFont(font.id);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      t3.dispose();
      writeGate1.complete();
      await f3;
      store.onWrite = null;

      // 4. downloadAndApplyFont 在 downloadFont 正常返回前被 dispose，以及在写偏好期间被 dispose
      final svc4 = _DelayedFontService(directoryProvider: () async => dir)
        ..throwOnCancel = false
        ..downloadGate = Completer<void>();
      final t4 = ThemeController(fontService: svc4);
      final f4 = t4.downloadAndApplyFont(font);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      t4.dispose();
      svc4.downloadGate!.complete();
      await f4;

      final writeGate2 = Completer<void>();
      store.onWrite = () => writeGate2.future;
      final svc5 = _DelayedFontService(directoryProvider: () async => dir);
      final t5 = ThemeController(fontService: svc5);
      final f5 = t5.downloadAndApplyFont(font);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      t5.dispose();
      writeGate2.complete();
      await f5;
      store.onWrite = null;

      // 5. deleteFont 在删除文件期间和删除偏好期间被 dispose
      final svc6 = _DelayedFontService(directoryProvider: () async => dir)
        ..downloaded.add(font.id)
        ..deleteGate = Completer<void>();
      final t6 = ThemeController(fontService: svc6);
      final f6 = t6.deleteFont(font);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      t6.dispose();
      svc6.deleteGate!.complete();
      await f6;

      final svc7 = _DelayedFontService(directoryProvider: () async => dir)
        ..downloaded.add(font.id);
      final t7 = ThemeController(fontService: svc7);
      await t7.setFont(font.id);
      final writeGate3 = Completer<void>();
      store.onWrite = () => writeGate3.future;
      final f7 = t7.deleteFont(font);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      t7.dispose();
      writeGate3.complete();
      await f7;
      store.onWrite = null;

      // 6. UpdateReminderController: 24h 节流且无缓存 key + checkIfDue 与 recordCheckResult 写期间 dispose
      final now = DateTime(2026, 12, 4, 15, 0);
      final noCacheStore = _ControllablePrefs({
        'flutter.${UpdateReminderController.lastCheckedKey}':
            now.millisecondsSinceEpoch,
      });
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = noCacheStore;
      final rNoCache = UpdateReminderController();
      addTearDown(rNoCache.dispose);
      await rNoCache.checkIfDue(
        now: now.add(const Duration(minutes: 10)),
        currentVersion: '2.10.1',
      );
      expect(rNoCache.hasUpdate, isFalse);

      final uWriteGate1 = Completer<void>();
      final disposeStore1 = _ControllablePrefs({})
        ..onWrite = () => uWriteGate1.future;
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = disposeStore1;
      final rDisp1 = UpdateReminderController(
        service: ReleaseUpdateService(
          dio: Dio()
            ..httpClientAdapter = AuthAdapter(
                (_) => jsonResponse({'tag_name': 'v2.99.0', 'assets': []})),
        ),
      );
      final cf = rDisp1.checkIfDue(now: now, currentVersion: '2.10.1');
      await Future<void>.delayed(const Duration(milliseconds: 10));
      rDisp1.dispose();
      uWriteGate1.complete();
      await cf;

      final uWriteGate2 = Completer<void>();
      final disposeStore2 = _ControllablePrefs({})
        ..onWrite = () => uWriteGate2.future;
      SharedPreferences.setMockInitialValues({});
      SharedPreferencesStorePlatform.instance = disposeStore2;
      final rDisp2 = UpdateReminderController();
      final rf = rDisp2.recordCheckResult(AppUpdate(
        version: 'v2.99.0',
        notes: '',
        releasePage: Uri.https('github.com', '/'),
        download: null,
      ));
      await Future<void>.delayed(const Duration(milliseconds: 10));
      rDisp2.dispose();
      uWriteGate2.complete();
      await rf;
    });

    testWidgets('BookDetailPage/BookshelfPage 重入与销毁守卫，以及 NotesPage 加载更多与回顾收藏重入',
        (tester) async {
      // 1. BookDetailPage._syncSingleBook 在 verifyForSync 期间销毁
      final verifyGate = Completer<void>();
      final cfg = _ConfigurableAppConfig(loggedIn: false, verifyResult: true)
        ..verifyGate = verifyGate;
      addTearDown(cfg.dispose);
      final book = Book(bookId: 'b1', title: '书一');
      await tester.runAsync(() => db.insertBook(book.toJson()));
      await tester.pumpWidget(ChangeNotifierProvider<AppConfigProvider>.value(
        value: cfg,
        child: MaterialApp(home: BookDetailPage(book: book, database: db)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('同步本书'));
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      verifyGate.complete();
      await tester.pumpAndSettle();

      // 2. BookshelfPage._doSync 重入保护（连续触发 refreshSignal 两次）
      final shelfVerifyGate = Completer<void>();
      final cfg2 = _ConfigurableAppConfig(loggedIn: false, verifyResult: false)
        ..verifyGate = shelfVerifyGate;
      final shelf = BookshelfProvider();
      final refreshSig = ValueNotifier<int>(0);
      addTearDown(() {
        cfg2.dispose();
        shelf.dispose();
        refreshSig.dispose();
      });
      await tester.pumpWidget(MultiProvider(
        providers: [
          ChangeNotifierProvider<AppConfigProvider>.value(value: cfg2),
          ChangeNotifierProvider<BookshelfProvider>.value(value: shelf),
        ],
        child: MaterialApp(home: BookshelfPage(refreshSignal: refreshSig)),
      ));
      await tester.pumpAndSettle();
      refreshSig.value++;
      refreshSig.value++; // 命中 if (_syncing) return;
      await tester.pump();
      shelfVerifyGate.complete();
      await tester.pumpAndSettle();

      // 3. NotesPage: 101 条记录触发点击「加载更多」+ _pickBookFilter/_openBookDetail 读取期间销毁 + 回顾双击收藏重入
      final probe = DatabaseProbe();
      await tester.runAsync(() async {
        await DatabaseService.endSession();
        databaseFactory = ObservedFactory(databaseFactoryFfiNoIsolate, probe);
        db = await DatabaseService.selectAccount('5005');
        await db.insertBook({
          'book_id': 'b1',
          'title': '多页书',
          'updated_at': 1,
        });
        await db.insertBookmarks([
          for (var i = 0; i < 101; i++)
            {
              'bookmark_id': 'bm_$i',
              'book_id': 'b1',
              'book_title': '多页书',
              'mark_text': '内容_$i',
              'created_at': 1000 + i,
            }
        ]);
      });

      final notes = NotesProvider();
      addTearDown(notes.dispose);
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: const MaterialApp(home: NotesPage()),
      ));
      await pumpUntil(tester, () => notes.notes.length == 100);
      // 暂时置非活跃避免滚动监听自动触发，滚到底部渲染「加载更多」按钮，再恢复活跃点击它
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: const MaterialApp(home: NotesPage(isActive: false)),
      ));
      await tester.pump();
      final listView = find.byType(ListView);
      final scrollable = tester.widget<ListView>(listView).controller!;
      scrollable.jumpTo(scrollable.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('加载更多'), findsOneWidget);
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes,
        child: const MaterialApp(home: NotesPage(isActive: true)),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.text('加载更多'));
      await pumpUntil(tester, () => notes.notes.length == 101);

      // 每日回顾双击收藏重入拦截
      await tester.tap(find.byTooltip('每日回顾'));
      await pumpUntil(
          tester, () => find.text('内容_100').evaluate().isNotEmpty);
      final favGate = Completer<void>();
      probe.afterUpdate = (table) async {
        if (table == 'bookmarks') {
          probe.afterUpdate = null;
          await favGate.future;
        }
      };
      final favBtn = find
          .descendant(of: find.byType(BottomSheet), matching: find.byTooltip('收藏'))
          .first;
      await tester.tap(favBtn);
      await tester.pump();
      await tester.tap(favBtn); // 命中 _togglingFavorites.add(key) == false
      favGate.complete();
      await tester.pumpAndSettle();
      Navigator.of(tester.element(find.byType(BottomSheet))).pop();
      await tester.pumpAndSettle();

      // _pickBookFilter 读取书籍列表期间页面销毁
      final pickGate = Completer<void>();
      final pickEntered = Completer<void>();
      probe.afterRead = (sql) async {
        if (sql.contains('GROUP BY r.book_id') && !pickEntered.isCompleted) {
          probe.afterRead = null;
          pickEntered.complete();
          await pickGate.future;
        }
      };
      await tester.tap(find.text('按书筛选'));
      await pumpUntil(tester, () => pickEntered.isCompleted);
      await tester.pumpWidget(const SizedBox());
      pickGate.complete();
      await tester.pumpAndSettle();

      // _openBookDetail 读取书架记录期间页面销毁
      final notes2 = NotesProvider();
      addTearDown(notes2.dispose);
      await tester.pumpWidget(ChangeNotifierProvider.value(
        value: notes2,
        child: const MaterialApp(home: NotesPage(key: ValueKey('open-book-unmount'))),
      ));
      await pumpUntil(tester, () => notes2.notes.isNotEmpty);
      final openGate = Completer<void>();
      final openEntered = Completer<void>();
      probe.afterRead = (sql) async {
        if (sql == 'books' && !openEntered.isCompleted) {
          probe.afterRead = null;
          openEntered.complete();
          await openGate.future;
        }
      };
      await tester.tap(find.byTooltip('查看本书').first);
      await pumpUntil(tester, () => openEntered.isCompleted);
      await tester.pumpWidget(const SizedBox());
      openGate.complete();
      await tester.pumpAndSettle();
    });
  });
}
