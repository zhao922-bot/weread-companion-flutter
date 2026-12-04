import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:weread_companion/theme/readamber_theme.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../providers/bookshelf_provider.dart';
import '../providers/app_config_provider.dart';
import '../models/book.dart';
import '../models/bookshelf_filter.dart';
import '../models/reading_constants.dart';
import '../services/database.dart';
import '../widgets/book_cover.dart';
import '../widgets/readamber_chip.dart';
import 'book_detail_page.dart';
import 'sync_page.dart';

class BookshelfPage extends StatefulWidget {
  final bool isActive;
  final ValueListenable<int>? focusSearchSignal;
  final ValueListenable<int>? refreshSignal;
  const BookshelfPage({
    super.key,
    this.isActive = true,
    this.focusSearchSignal,
    this.refreshSignal,
  });

  @override
  State<BookshelfPage> createState() => _BookshelfPageState();
}

class _BookshelfPageState extends State<BookshelfPage> {
  static const _densityKey = 'bookshelf_columns';
  static const _sortKey = 'bookshelf_sort';
  static const _densityOptions = [0, 2, 3, 4, 5, 6, 8];
  int _crossAxisCount = 0;
  bool _densityLoaded = false;
  bool _savingDensity = false;
  bool _syncing = false;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  BookshelfProvider? _provider;

  static String _densityLabel(int columns) => switch (columns) {
        0 => '自适应 · 随屏宽',
        2 => '2 列 · 大图',
        3 => '3 列 · 宽松',
        4 => '4 列 · 适中',
        5 => '5 列 · 紧凑',
        6 => '6 列 · 更紧凑',
        _ => '8 列 · 极密',
      };

  @override
  void initState() {
    super.initState();
    widget.focusSearchSignal?.addListener(_onFocusSearchShortcut);
    widget.refreshSignal?.addListener(_onRefreshShortcut);
    _loadDensity();
    // 首次加载数据
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _provider = context.read<BookshelfProvider>();
      _provider!.setActive(widget.isActive);
    });
  }

  void _onFocusSearchShortcut() {
    if (!mounted || !widget.isActive) return;
    _searchFocusNode.requestFocus();
  }

  void _onRefreshShortcut() {
    if (!mounted || !widget.isActive) return;
    final provider = _provider;
    if (provider != null) unawaited(_doSync(provider));
  }

  @override
  void didUpdateWidget(covariant BookshelfPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusSearchSignal != widget.focusSearchSignal) {
      oldWidget.focusSearchSignal?.removeListener(_onFocusSearchShortcut);
      widget.focusSearchSignal?.addListener(_onFocusSearchShortcut);
    }
    if (oldWidget.refreshSignal != widget.refreshSignal) {
      oldWidget.refreshSignal?.removeListener(_onRefreshShortcut);
      widget.refreshSignal?.addListener(_onRefreshShortcut);
    }
    if (oldWidget.isActive == widget.isActive) return;
    if (!widget.isActive) {
      _provider?.setActive(false);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _provider?.setActive(widget.isActive);
      });
    }
  }

  Future<void> _loadDensity() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      // Failed writes can leave the shared cache ahead of persisted values.
      await prefs.reload();
      if (!mounted) return;
      final stored = prefs.get(_densityKey);
      _crossAxisCount =
          stored is int && _densityOptions.contains(stored) ? stored : 0;
      final storedSort = prefs.getString(_sortKey);
      if (storedSort != null) {
        final match =
            BookshelfSort.values.where((s) => s.name == storedSort).firstOrNull;
        if (match != null) context.read<BookshelfProvider>().setSort(match);
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('显示密度读取失败，已使用默认布局，可重新选择'),
        ));
      }
    } finally {
      if (mounted) setState(() => _densityLoaded = true);
    }
  }

  Future<void> _setDensity(int columns) async {
    if (!mounted || _savingDensity || !_densityLoaded) return;
    setState(() => _savingDensity = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      if (!mounted) return;
      if (!await prefs.setInt(_densityKey, columns)) {
        throw StateError('Density preference write failed');
      }
      if (mounted) setState(() => _crossAxisCount = columns);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('显示密度保存失败，请重试'),
        ));
      }
    } finally {
      if (mounted) setState(() => _savingDensity = false);
    }
  }

  Future<void> _setSort(BookshelfProvider provider, BookshelfSort sort) async {
    provider.setSort(sort);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_sortKey, sort.name);
    } catch (_) {
      // 排序已在内存中生效，持久化失败不影响当前浏览。
    }
  }

  @override
  void dispose() {
    widget.focusSearchSignal?.removeListener(_onFocusSearchShortcut);
    widget.refreshSignal?.removeListener(_onRefreshShortcut);
    _provider?.setActive(false);
    _searchFocusNode.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Color _getProgressColor(int progress) {
    if (progress >= finishedProgress) return ReadAmberPalette.of(context).success;
    if (progress >= nearlyFinishedProgress) return ReadAmberPalette.of(context).amberText;
    if (progress >= readingStartedProgress) return ReadAmberPalette.of(context).inkSoft;
    return ReadAmberPalette.of(context).muted;
  }

  String _getStatusText(Book book) {
    return book.readingStatus;
  }

  /// 同步书架，带错误处理和反馈
  Future<void> _doSync(BookshelfProvider provider) async {
    if (_syncing) return;
    _syncing = true;
    final appConfig = context.read<AppConfigProvider>();
    final revision = appConfig.sessionRevision;
    bool isCurrent() => revision == appConfig.sessionRevision;
    try {
      if (!appConfig.isLoggedIn && !await appConfig.verifyForSync()) {
        if (!mounted || !isCurrent()) return;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(appConfig.loginError ?? '本地数据可浏览；同步需要联网验证'),
        ));
        return;
      }
      if (!mounted || !isCurrent()) return;
      final msg = await provider.syncFromServer(config: appConfig.config);
      if (mounted && isCurrent()) {
        final result = provider.lastSyncResult;
        final bookshelf = result?.bookshelf;
        final succeeded = result?.failureCount == 0;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(bookshelf == null ? msg : '$msg\n${bookshelf.summary}'),
            backgroundColor: succeeded ? null : ReadAmberColors.amberText,
            duration: const Duration(seconds: 3),
            action: bookshelf == null && succeeded ? null : SnackBarAction(
              label: bookshelf == null ? '失败清单' : '同步详情',
              onPressed: () {
                if (!mounted || !isCurrent()) return;
                Navigator.push(context, MaterialPageRoute(
                  builder: (_) => SyncPage(initialResult: result),
                ));
              },
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted && isCurrent()) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('同步失败: $e'), backgroundColor: ReadAmberColors.error, duration: const Duration(seconds: 3)),
        );
      }
    } finally {
      _syncing = false;
    }
  }

  /// 将技术错误转为用户友好的提示
  String _friendlyError(String error) {
    if (error.contains('404')) return '接口地址有误，请检查网络后重试';
    if (error.contains('401') || error.contains('302')) return 'Cookie 已过期，请重新导入';
    if (error.contains('超时') || error.contains('timeout')) return '网络连接超时，请检查网络';
    if (error.contains('SocketException') || error.contains('Connection')) return '无法连接服务器，请检查网络';
    if (error.contains('Cookie') && error.contains('导入')) return '请先在设置中导入 Cookie';
    if (error.contains('errcode')) return 'Cookie 已失效，请重新导入';
    return '加载失败，请下拉刷新或检查网络';
  }

  @override
  Widget build(BuildContext context) {
    final appConfig = context.watch<AppConfigProvider>();
    final palette = ReadAmberPalette.of(context);

    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        title: const Text('书架'),
        centerTitle: true,
        elevation: 0,
        backgroundColor: palette.canvas,
        foregroundColor: palette.ink,
        actions: [
          Consumer<BookshelfProvider>(
            builder: (context, provider, _) => PopupMenuButton<BookshelfSort>(
              icon: const Icon(Icons.sort_rounded),
              tooltip: '排序方式：${provider.sort.label}',
              initialValue: provider.sort,
              onSelected: (sort) => _setSort(provider, sort),
              itemBuilder: (context) => [
                for (final sort in BookshelfSort.values)
                  CheckedPopupMenuItem(
                    value: sort,
                    checked: provider.sort == sort,
                    child: Text(sort.label),
                  ),
              ],
            ),
          ),
          PopupMenuButton<int>(
            icon: const Icon(Icons.grid_view_rounded),
            tooltip: _crossAxisCount == 0
                ? '排列方式：自适应'
                : '排列方式：当前 $_crossAxisCount 列',
            enabled: _densityLoaded && !_savingDensity,
            initialValue: _crossAxisCount,
            onSelected: _setDensity,
            itemBuilder: (context) => [
              for (final columns in _densityOptions)
                CheckedPopupMenuItem(
                  value: columns,
                  checked: _crossAxisCount == columns,
                  child: Text(_densityLabel(columns)),
                ),
            ],
          ),
          IconButton(
            icon: Icon(appConfig.needsOnlineSync
                ? Icons.cloud_off_rounded : Icons.cloud_sync_rounded),
            tooltip: appConfig.needsOnlineSync ? '离线：同步需要联网验证' : '同步数据',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute(builder: (context) => const SyncPage()),
            ),
          ),
        ],
      ),
      body: Consumer<BookshelfProvider>(
        builder: (context, provider, _) {
          final filteredBooks = provider.books;
          final searchField = TextField(
            controller: _searchController,
            focusNode: _searchFocusNode,
            decoration: InputDecoration(
              hintText: '搜索书名或作者...',
              hintStyle: TextStyle(color: palette.muted, fontSize: 14),
              prefixIcon: Icon(Icons.search, color: palette.muted, size: 20),
              suffixIcon: provider.searchQuery.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear, size: 18),
                      onPressed: () {
                        _searchController.clear();
                        provider.setSearch('');
                      },
                    )
                  : null,
              filled: true,
              fillColor: palette.surfaceMuted,
              contentPadding: const EdgeInsets.symmetric(vertical: 0),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              isDense: true,
            ),
            style: const TextStyle(fontSize: 14),
            onChanged: provider.setSearch,
          );
          final filterChips = BookshelfFilter.values.map((filter) {
            return ReadAmberChip(
              label: filter.label,
              selected: provider.filter == filter,
              onTap: () => provider.setFilter(filter),
            );
          }).toList();

          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // 顶部搜索栏 + 筛选栏（通栏背景，宽屏单行排布）
              Container(
                decoration: BoxDecoration(
                  color: palette.surface,
                  border: Border(
                    bottom: BorderSide(color: palette.outline, width: 0.6),
                  ),
                ),
                child: ReadAmberContent(
                  maxWidth: 1600,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      if (constraints.maxWidth >= 840) {
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(20, 10, 20, 10),
                          child: Row(
                            children: [
                              ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 320),
                                child: searchField,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Wrap(
                                  spacing: 8,
                                  runSpacing: 8,
                                  children: filterChips,
                                ),
                              ),
                              const SizedBox(width: 12),
                              Text(
                                '共 ${filteredBooks.length} 本',
                                style: TextStyle(
                                    fontSize: 12, color: palette.muted),
                              ),
                            ],
                          ),
                        );
                      }
                      return Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                            child: searchField,
                          ),
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (final chip in filterChips)
                                    Padding(
                                      padding: const EdgeInsets.only(right: 8),
                                      child: chip,
                                    ),
                                ],
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              // 书架网格
              Expanded(
                child: ReadAmberContent(
                  maxWidth: 1600,
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final crossAxisCount = _crossAxisCount > 0
                          ? _crossAxisCount
                          : (constraints.maxWidth / 180).floor().clamp(3, 8);
                      final childAspectRatio =
                          constraints.maxWidth >= 600 ? 0.56 : 0.50;
                      return _buildBody(
                        context,
                        provider,
                        filteredBooks,
                        crossAxisCount,
                        childAspectRatio,
                      );
                    },
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    BookshelfProvider provider,
    List<Book> filteredBooks,
    int crossAxisCount,
    double childAspectRatio,
  ) {
    // 加载中（首次）
    if (provider.isLoading && provider.books.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text('正在加载书架...', style: TextStyle(color: ReadAmberPalette.of(context).muted)),
          ],
        ),
      );
    }

    // 错误状态 — 友好提示，不显示技术细节
    if (provider.error != null && provider.books.isEmpty) {
      final errorMsg = _friendlyError(provider.error!);
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off_rounded, size: 72, color: ReadAmberPalette.of(context).outline),
              const SizedBox(height: 20),
              Text(
                '加载失败',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: ReadAmberPalette.of(context).inkSoft),
              ),
              const SizedBox(height: 8),
              Text(
                errorMsg,
                style: TextStyle(fontSize: 14, color: ReadAmberPalette.of(context).muted, height: 1.5),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: () => _doSync(provider),
                icon: const Icon(Icons.sync_rounded, size: 20),
                label: const Text('同步书架', style: TextStyle(fontSize: 15)),
                style: FilledButton.styleFrom(
                  backgroundColor: ReadAmberPalette.of(context).action,
                  foregroundColor: ReadAmberPalette.of(context).onAction,
                  padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 14),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ],
          ),
        ),
      );
    }

    // 空状态
    if (filteredBooks.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _doSync(provider),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            SizedBox(
              height: MediaQuery.of(context).size.height * 0.4,
              child: Center(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.menu_book, size: 64, color: ReadAmberPalette.of(context).outline),
                    const SizedBox(height: 16),
                    Text(
                      provider.totalCount == 0 ? '暂无书籍，请先登录同步' : '没有匹配的书籍',
                      style: TextStyle(fontSize: 16, color: ReadAmberPalette.of(context).muted),
                    ),
                    if (provider.totalCount == 0) ...[
                      const SizedBox(height: 12),
                      TextButton.icon(
                        onPressed: () => _doSync(provider),
                        icon: const Icon(Icons.sync),
                        label: const Text('同步书架'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    }

    // 正常列表
    return RefreshIndicator(
      onRefresh: () => _doSync(provider),
      child: GridView.builder(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.all(16),
        gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
          crossAxisCount: crossAxisCount,
          childAspectRatio: childAspectRatio,
          crossAxisSpacing: 12,
          mainAxisSpacing: 16,
        ),
        itemCount: filteredBooks.length,
        itemBuilder: (context, index) {
          final book = filteredBooks[index];
          return _BookCard(
            book: book,
            progressColor: _getProgressColor(book.progress),
            statusText: _getStatusText(book),
            onTap: () {
              final db = DatabaseService.instance;
              Navigator.push(
                context,
                MaterialPageRoute(
                  builder: (context) => BookDetailPage(book: book, database: db),
                ),
              );
            },
          );
        },
      ),
    );
  }
}

class _BookCard extends StatelessWidget {
  final Book book;
  final Color progressColor;
  final String statusText;
  final VoidCallback onTap;

  const _BookCard({
    required this.book,
    required this.progressColor,
    required this.statusText,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = ReadAmberPalette.of(context);
    return Material(
      color: palette.surface,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: palette.outline, width: 0.6),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 封面
              Expanded(
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    BookCover(
                      bookId: book.bookId,
                      title: book.title,
                      coverUrl: book.cover,
                      borderRadius: const BorderRadius.vertical(
                        top: Radius.circular(12),
                      ),
                    ),
                    // 已读完标记
                    if (book.isFinished)
                      Positioned(
                        top: 6,
                        right: 6,
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: palette.success.withValues(alpha: 0.9),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            '✓',
                            style: TextStyle(
                              color: palette.surface,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
              // 信息
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 8, 2),
                child: Text(
                  book.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: palette.ink,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  book.author,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: palette.muted),
                ),
              ),
              // 进度条
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: (book.progress / finishedProgress).clamp(0.0, 1.0),
                    backgroundColor: palette.surfaceMuted,
                    valueColor: AlwaysStoppedAnimation<Color>(progressColor),
                    minHeight: 4,
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
                child: Text(
                  '${book.progress}% · $statusText',
                  style: TextStyle(fontSize: 10, color: palette.muted),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
