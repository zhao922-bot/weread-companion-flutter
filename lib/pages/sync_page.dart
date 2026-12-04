import 'package:flutter/material.dart';
import 'package:weread_companion/theme/readamber_theme.dart';
import 'package:provider/provider.dart';
import '../providers/app_config_provider.dart';
import '../services/config.dart';
import '../services/sync_service.dart';

/// 同步进度页
class SyncPage extends StatefulWidget {
  final SyncResult? initialResult;
  final Future<SyncService> Function({AppConfig? config,
      bool Function()? isCancelled}) serviceConnector;
  const SyncPage({super.key, this.initialResult,
      this.serviceConnector = SyncService.connect});

  @override
  State<SyncPage> createState() => _SyncPageState();
}

class _SyncPageState extends State<SyncPage> {
  bool _syncing = false;
  bool _cancelled = false;
  bool _incremental = false;
  final List<String> _logs = [];
  int _totalBooks = 0;
  int _syncedBooks = 0;
  int _totalBookmarks = 0;
  int _totalNotes = 0;
  String? _error;
  SyncService? _service;
  SyncResult? _result;
  final Map<int, BookSyncResult> _retryLogs = {};
  int _operation = 0;
  int? _sessionRevision;
  late AppConfigProvider _config;
  bool _scrollScheduled = false;

  final ScrollController _logScrollController = ScrollController();

  @override
  void initState() {
    super.initState();
    if (widget.initialResult != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _result = widget.initialResult;
        _totalBooks = _result!.totalBooks;
        _syncedBooks = _result!.books.length;
        _showResult();
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _config = context.watch<AppConfigProvider>();
    final revision = _config.sessionRevision;
    if (_sessionRevision != null && _sessionRevision != revision) {
      _service?.cancel();
      _service = null;
      _operation++;
      _cancelled = true;
      _syncing = false;
      _result = null;
      _logs.clear();
      _retryLogs.clear();
      _totalBooks = _syncedBooks = _totalBookmarks = _totalNotes = 0;
      _error = '账号已切换，请重新同步';
    }
    _sessionRevision = revision;
  }

  bool _isCurrent(int operation, int revision) => mounted &&
      operation == _operation && revision == _config.sessionRevision;

  Future<SyncService?> _connect(int operation, int revision) async {
    if (!_config.isLoggedIn && !await _config.verifyForSync()) {
      if (_isCurrent(operation, revision) && !_cancelled) {
        _error = _config.loginError ?? '同步需要联网并验证登录';
      }
      return null;
    }
    if (!_isCurrent(operation, revision) || _cancelled) return null;
    final service = await widget.serviceConnector(config: _config.config,
        isCancelled: () => _cancelled || !_isCurrent(operation, revision));
    if (!_isCurrent(operation, revision) || _cancelled) {
      service.cancel();
      return null;
    }
    return service;
  }

  @override
  void dispose() {
    _cancelled = true;
    _service?.cancel();
    _logScrollController.dispose();
    super.dispose();
  }

  void _runMounted(VoidCallback action) {
    if (!mounted) return;
    action();
  }

  void _addLog(String msg) => _runMounted(() {
    setState(() {
      _logs.add(msg);
    });
    // Multiple progress messages in one frame need only one scroll animation.
    if (_scrollScheduled) return;
    _scrollScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollScheduled = false;
      if (mounted && _logScrollController.hasClients) {
        _logScrollController.animateTo(
          _logScrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  });

  Future<void> _startSync() async {
    if (!mounted || _syncing || !_config.canVerifyForSync) return;
    final operation = ++_operation;
    final revision = _config.sessionRevision;
    _service = null;
    setState(() {
      _syncing = true;
      _cancelled = false;
      _logs.clear();
      _retryLogs.clear();
      _result = null;
      _error = null;
      _totalBooks = 0;
      _syncedBooks = 0;
      _totalBookmarks = 0;
      _totalNotes = 0;
    });

    try {
      final service = await _connect(operation, revision);
      if (service == null) return;
      _service = service;
      _addLog(_incremental ? '🚀 开始快速同步（跳过进度未变书籍）...' : '🚀 开始全量同步...');
      _addLog('📚 正在同步书架...');
      final result = await service.syncAll(
        incremental: _incremental,
        onBooks: (total) {
          if (!_isCurrent(operation, revision)) return;
          _totalBooks = total;
          _addLog('✅ 书架同步完成，待同步 $total 本书');
        },
        onProgress: (book, processed) {
          if (!_isCurrent(operation, revision)) return;
          _syncedBooks = processed;
          _addLog('📖 [$processed/$_totalBooks] ${book.book.title}');
          _addLog('   ✏️ ${book.bookmarks} 条划线 / 📝 ${book.notes} 条笔记');
        },
      );
      if (!_isCurrent(operation, revision)) return;
      _result = result;
      _showResult();
    } catch (e) {
      if (!_isCurrent(operation, revision)) return;
      _error = e.toString();
      _addLog('❌ 同步失败: $e');
    } finally {
      if (_isCurrent(operation, revision)) setState(() => _syncing = false);
    }
  }

  void _showResult() {
    final result = _result!;
    _totalBookmarks = result.bookmarks;
    _totalNotes = result.notes;
    _retryLogs.clear();
    _addLog('${result.cancelled || result.failureCount > 0 ? '⚠️' : '✅'} ${result.summary}');
    for (final failure in result.failures) {
      _retryLogs[_logs.length] = failure;
      _addLog('❌ ${failure.book.title}：${failure.reason}（点击重试此书）');
    }
  }

  Future<void> _retryBook(BookSyncResult failure) async {
    if (!mounted || _syncing || !_config.canVerifyForSync ||
        _result?.failures.contains(failure) != true) {
      return;
    }
    final operation = ++_operation;
    final revision = _config.sessionRevision;
    _service = null;
    setState(() {
      _syncing = true;
      _cancelled = false;
      _error = null;
    });
    try {
      final service = await _connect(operation, revision);
      if (service == null) {
        if (_isCurrent(operation, revision) && _error != null) _addLog('❌ 重试失败：$_error');
        return;
      }
      _service = service;
      final retried = await service.retryBook(failure.book, previous: failure);
      if (!_isCurrent(operation, revision)) return;
      _result = _result!.replace(retried);
      _showResult();
    } catch (e) {
      if (!_isCurrent(operation, revision)) return;
      _addLog('❌ 重试失败：$e');
    } finally {
      if (_isCurrent(operation, revision)) setState(() => _syncing = false);
    }
  }

  void _cancelSync() => _runMounted(() {
    setState(() => _cancelled = true);
    _service?.cancel();
    if (_service == null) {
      // Verification may still be pending; invalidate its UI continuation now.
      _operation++;
      _syncing = false;
      _error = '同步已取消';
      _addLog('⚠️ 同步已取消');
    }
  });

  @override
  Widget build(BuildContext context) {
    final progress = _totalBooks > 0 ? _syncedBooks / _totalBooks : 0.0;
    final appConfig = context.watch<AppConfigProvider>();

    return PopScope(
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _operation++;
          _cancelled = true;
          _service?.cancel();
        }
      },
      child: _buildContent(progress, appConfig),
    );
  }

  Widget _buildContent(double progress, AppConfigProvider appConfig) {
    final bookshelf = _result?.bookshelf;
    return Scaffold(
      backgroundColor: ReadAmberPalette.of(context).canvas,
      appBar: AppBar(
        title: const Text('数据同步'),
        centerTitle: true,
        elevation: 0,
        backgroundColor: ReadAmberPalette.of(context).canvas,
        foregroundColor: ReadAmberPalette.of(context).ink,
      ),
      body: Column(
        children: [
          // 进度区域
          Container(
            color: ReadAmberPalette.of(context).surface,
            padding: const EdgeInsets.all(20),
            child: Column(
              children: [
                // 进度条
                if (_syncing) ...[
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: LinearProgressIndicator(
                      value: progress,
                      backgroundColor: ReadAmberPalette.of(context).surfaceMuted,
                      valueColor: AlwaysStoppedAnimation<Color>(ReadAmberPalette.of(context).ink),
                      minHeight: 8,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '$_syncedBooks / $_totalBooks 本书',
                    style: TextStyle(fontSize: 13, color: ReadAmberPalette.of(context).muted),
                  ),
                  const SizedBox(height: 16),
                ],
                // 统计
                if (!_syncing && _syncedBooks > 0) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _statItem('📚', '$_totalBooks', '本书'),
                      _statItem('✏️', '$_totalBookmarks', '划线'),
                      _statItem('📝', '$_totalNotes', '笔记'),
                    ],
                  ),
                  const SizedBox(height: 16),
                ],
                // 同步模式选择
                if (!_syncing) ...[
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    alignment: WrapAlignment.center,
                    children: [
                      ChoiceChip(
                        label: const Text('全量同步（推荐）'),
                        selected: !_incremental,
                        onSelected: (_) => setState(() => _incremental = false),
                      ),
                      ChoiceChip(
                        label: const Text('快速同步（仅变动书）'),
                        selected: _incremental,
                        onSelected: (_) => setState(() => _incremental = true),
                      ),
                    ],
                  ),
                  if (_incremental) ...[
                    const SizedBox(height: 6),
                    Text(
                      '跳过书架进度未变化的已同步书籍；若仅新增划线未改进度，请使用全量同步',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: ReadAmberPalette.of(context).muted,
                      ),
                    ),
                  ],
                  const SizedBox(height: 12),
                ],
                // 按钮
                SizedBox(
                  width: double.infinity,
                  child: _syncing
                      ? OutlinedButton.icon(
                          onPressed: _cancelSync,
                          icon: const Icon(Icons.stop_rounded),
                          label: const Text('取消同步'),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: ReadAmberPalette.of(context).error,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                        )
                      : FilledButton.icon(
                           onPressed: appConfig.canVerifyForSync ? _startSync : null,
                          icon: const Icon(Icons.sync_rounded),
                           label: Text(appConfig.needsOnlineSync
                               ? '需要联网 · 验证并同步'
                               : _error != null ? '重新同步' : '开始同步'),
                          style: FilledButton.styleFrom(
                            backgroundColor: ReadAmberPalette.of(context).action,
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                          ),
                        ),
                ),
              ],
            ),
          ),
          // 日志区域
          Expanded(
            child: Container(
              margin: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: ReadAmberColors.ink,
                borderRadius: BorderRadius.circular(12),
              ),
              child: _logs.isEmpty
                  ? Center(
                      child: Text(
                         _error ?? (appConfig.needsOnlineSync
                             ? '本地数据可浏览；请联网后验证并同步'
                             : '点击「开始同步」同步微信读书数据'),
                        style: const TextStyle(color: ReadAmberColors.paper, fontSize: 14),
                      ),
                    )
                  : ListView.builder(
                      controller: _logScrollController,
                      padding: const EdgeInsets.all(16),
                      itemCount: _logs.length + (bookshelf == null ? 0 : 1),
                      itemBuilder: (context, index) {
                        if (index == _logs.length) {
                          return _buildBookshelfDetails(bookshelf!);
                        }
                        final log = _logs[index];
                        final failure = _retryLogs[index];
                        Color color = ReadAmberColors.paper;
                        if (log.startsWith('✅') || log.startsWith('🎉')) color = ReadAmberColors.logSuccess;
                        if (log.startsWith('❌')) color = ReadAmberColors.logError;
                        if (log.startsWith('⚠️')) color = ReadAmberColors.amber;
                        if (log.startsWith('🚀')) color = ReadAmberColors.paper;

                        return Padding(
                          padding: const EdgeInsets.only(bottom: 4),
                          child: GestureDetector(
                            onTap: !_syncing && appConfig.canVerifyForSync && failure != null
                                ? () => _retryBook(failure) : null,
                            child: Text(
                              log,
                              style: TextStyle(
                                color: color,
                                fontSize: 13,
                                height: 1.5,
                              ),
                            ),
                          ),
                        );
                      },
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBookshelfDetails(BookshelfSyncResult result) {
    final changes = result.changes;
    final entries = [
      for (final group in {
        '新增': changes.added,
        '更新': changes.updated,
        '移除': changes.removed,
      }.entries)
        for (final book in group.value)
          '${group.key} · ${book.title.trim().isEmpty ? book.bookId : book.title}',
    ];
    const foreground = ReadAmberColors.paper;
    return Material(
      type: MaterialType.transparency,
      child: ExpansionTile(
        key: PageStorageKey('bookshelf-sync-details-$_operation'),
        tilePadding: EdgeInsets.zero,
        childrenPadding: const EdgeInsets.only(bottom: 8),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        textColor: foreground,
        collapsedTextColor: foreground,
        iconColor: foreground,
        collapsedIconColor: foreground,
        title: Text('书架变更 · ${result.summary}'),
        subtitle: result.complete ? null : const Text(
          '书架响应有缺失或无效条目，已保留未返回的本地书籍。',
          style: TextStyle(color: ReadAmberColors.amber),
        ),
        children: [
          for (final text in entries.isEmpty ? ['本次没有书架变更'] : entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Text(text, style: const TextStyle(color: foreground)),
            ),
        ],
      ),
    );
  }

  Widget _statItem(String emoji, String value, String label) {
    return Column(
      children: [
        Text(emoji, style: const TextStyle(fontSize: 24)),
        const SizedBox(height: 4),
        Text(value, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold)),
        Text(label, style: TextStyle(fontSize: 12, color: ReadAmberPalette.of(context).muted)),
      ],
    );
  }
}
