import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:weread_companion/theme/readamber_theme.dart';
import 'package:provider/provider.dart';
import '../providers/notes_provider.dart';
import '../services/ai_service.dart';
import '../services/config.dart';
import '../services/export_service.dart';
import '../services/database.dart';
import '../services/sync_service.dart';
import '../models/ai_summary.dart';
import '../models/book.dart';
import '../models/bookmark.dart';
import '../utils/date_format.dart';
import '../widgets/account_session_guard.dart';
import '../widgets/highlighted_text.dart';
import '../widgets/readamber_chip.dart';
import '../widgets/reading_tag_widgets.dart';
import 'ai_summary_page.dart';
import 'book_detail_page.dart';
import 'cards_page.dart';

class NotesPage extends StatefulWidget {
  final SummaryReference? reference;
  final DatabaseService? database;
  final bool isActive;
  final AIService Function(AppConfig)? aiServiceFactory;
  final ValueListenable<int>? focusSearchSignal;
  final ValueListenable<int>? refreshSignal;
  final ValueListenable<int>? showListSignal;
  const NotesPage({
    super.key,
    this.reference,
    this.database,
    this.isActive = true,
    this.aiServiceFactory,
    this.focusSearchSignal,
    this.refreshSignal,
    this.showListSignal,
  });

  @override
  State<NotesPage> createState() => _NotesPageState();
}

class _NotesPageState extends State<NotesPage> {
  String _searchQuery = '';
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();
  final ScrollController _scrollController = ScrollController();

  final _filters = ReadingFilter.values;
  bool _preparingSummary = false;
  bool _exporting = false;
  bool _interpreting = false;
  String? _selectedBookTitle;
  Future<Map<String, dynamic>?>? _target;
  NotesProvider? _provider;
  DatabaseService? _referenceDatabase;
  int _subTab = 0;
  bool _cardsVisited = false;

  void _syncActive() {
    _provider?.setActive(widget.isActive && _subTab == 0);
  }

  void _selectSubTab(int index) {
    if (_subTab == index) return;
    setState(() {
      _subTab = index;
      if (index == 1) _cardsVisited = true;
    });
    _syncActive();
  }

  @override
  void initState() {
    super.initState();
    final ref = widget.reference;
    if (ref != null) {
      final db =
          _referenceDatabase = widget.database ?? DatabaseService.instance;
      if (db.isActive) {
        _target = db.getReadingItem(ref.noteId, ref.source.name, ref.bookId);
      }
      SyncService.changes.addListener(_reloadReference);
      return;
    }
    widget.focusSearchSignal?.addListener(_onFocusSearchShortcut);
    widget.refreshSignal?.addListener(_onRefreshShortcut);
    widget.showListSignal?.addListener(_onShowListSignal);
    _scrollController.addListener(() {
      if (widget.isActive &&
          _subTab == 0 &&
          _scrollController.position.extentAfter < 600) {
        final provider = context.read<NotesProvider>();
        if (provider.error == null) provider.loadMore();
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _provider = context.read<NotesProvider>();
      _syncActive();
    });
  }

  void _onFocusSearchShortcut() {
    if (!mounted || !widget.isActive) return;
    _selectSubTab(0);
    _searchFocusNode.requestFocus();
  }

  void _onRefreshShortcut() {
    if (!mounted || !widget.isActive || _subTab != 0) return;
    _provider?.loadNotes();
  }

  void _onShowListSignal() {
    _selectSubTab(0);
  }

  @override
  void didUpdateWidget(covariant NotesPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusSearchSignal != widget.focusSearchSignal) {
      oldWidget.focusSearchSignal?.removeListener(_onFocusSearchShortcut);
      widget.focusSearchSignal?.addListener(_onFocusSearchShortcut);
    }
    if (oldWidget.refreshSignal != widget.refreshSignal) {
      oldWidget.refreshSignal?.removeListener(_onRefreshShortcut);
      widget.refreshSignal?.addListener(_onRefreshShortcut);
    }
    if (oldWidget.showListSignal != widget.showListSignal) {
      oldWidget.showListSignal?.removeListener(_onShowListSignal);
      widget.showListSignal?.addListener(_onShowListSignal);
    }
    if (widget.reference != null || oldWidget.isActive == widget.isActive) {
      return;
    }
    if (!widget.isActive) {
      _provider?.setActive(false);
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncActive();
      });
    }
  }

  @override
  void dispose() {
    widget.focusSearchSignal?.removeListener(_onFocusSearchShortcut);
    widget.refreshSignal?.removeListener(_onRefreshShortcut);
    widget.showListSignal?.removeListener(_onShowListSignal);
    _provider?.setActive(false);
    SyncService.changes.removeListener(_reloadReference);
    _searchFocusNode.dispose();
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _reloadReference() {
    final ref = widget.reference;
    final event = SyncService.changes;
    final db = event.value;
    if (!mounted ||
        ref == null ||
        db?.isActive != true ||
        !identical(db, _referenceDatabase)) {
      return;
    }
    if (event.kind == SyncChangeKind.bookshelf ||
        (event.bookIds.isNotEmpty && !event.bookIds.contains(ref.bookId)) ||
        (event.sources.isNotEmpty &&
            !event.sources.contains(ref.source.name)) ||
        (event.itemIds.isNotEmpty &&
            !event.itemIds.contains('${ref.source.name}:${ref.noteId}'))) {
      return;
    }
    _loadReference();
  }

  void _loadReference() {
    final ref = widget.reference!;
    final db = _referenceDatabase!;
    if (!mounted || !db.isActive) return;
    final target = db.getReadingItem(ref.noteId, ref.source.name, ref.bookId);
    setState(() {
      _target = target;
    });
  }

  /// AI 摘要
  Future<void> _aiSummarize() async {
    if (!mounted || _preparingSummary) return;
    setState(() => _preparingSummary = true);
    DatabaseService? owner;
    try {
      final db = owner = DatabaseService.instance;
      final provider = context.read<NotesProvider>();
      final notes = await provider.getSummaryNotes();
      if (!mounted || !db.isActive) return;
      final bookTitles = notes
          .map((n) => n.bookTitle)
          .where((t) => t.isNotEmpty)
          .toSet()
          .toList();
      final title = bookTitles.length == 1 ? bookTitles.first : '多本书籍合集';
      await generateSummary(
        context,
        title,
        '',
        notes,
        database: db,
        serviceFactory: widget.aiServiceFactory,
        pickStyle: true,
        stream: true,
      );
    } catch (e) {
      if (mounted && owner?.isActive == true) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('摘要准备失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _preparingSummary = false);
    }
  }

  /// 每日回顾优先呈现收藏和长期未回顾的条目。
  Future<void> _openDailyReview() async {
    final db = DatabaseService.instance;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => AccountSessionGuard(
        database: db,
        child: _DailyReviewSheet(
          database: db,
          onOpenBook: _openBookDetail,
        ),
      ),
    );
  }

  /// 按书籍筛选
  Future<void> _pickBookFilter(NotesProvider provider) async {
    final db = DatabaseService.instance;
    try {
      final books = await db.getBooksWithItems();
      if (!mounted || !db.isActive) return;
      final picked =
          await showModalBottomSheet<({String? bookId, String? title})>(
        context: context,
        builder: (sheetContext) => AccountSessionGuard(
          database: db,
          child: SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Padding(
                  padding: EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: Text('按书籍筛选',
                      style:
                          TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
                ),
                ListTile(
                  leading: const Icon(Icons.all_inbox_outlined),
                  title: const Text('全部书籍'),
                  selected: provider.selectedBookId == null,
                  onTap: () =>
                      Navigator.pop(sheetContext, (bookId: null, title: null)),
                ),
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: books.length,
                    itemBuilder: (_, i) {
                      final item = books[i];
                      return ListTile(
                        leading: const Icon(Icons.menu_book_outlined),
                        title: Text(item.title,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        selected: provider.selectedBookId == item.bookId,
                        onTap: () => Navigator.pop(sheetContext,
                            (bookId: item.bookId, title: item.title)),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      if (picked != null && mounted && db.isActive) {
        setState(() => _selectedBookTitle = picked.title);
        provider.setBookFilter(picked.bookId);
      }
    } catch (e) {
      if (mounted && db.isActive) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('读取书籍列表失败: $e')));
      }
    }
  }

  Future<void> _pickTagFilter(NotesProvider provider) async {
    final db = DatabaseService.instance;
    final picked = await showModalBottomSheet<({String? tag})>(
      context: context,
      builder: (_) => ReadingTagPicker(
        database: db,
        selectedTag: provider.selectedTag,
      ),
    );
    if (picked != null && mounted && db.isActive) {
      await provider.setTagFilter(picked.tag);
    }
  }

  Future<void> _editTags(NotesProvider provider, NoteItem note) async {
    final db = DatabaseService.instance;
    await showDialog<void>(
      context: context,
      builder: (_) => ReadingTagsEditor(
        database: db,
        tags: note.tags,
        onSave: (tags) => provider.setTags(db, note, tags),
      ),
    );
  }

  Future<void> _copyNote(NoteItem note) async {
    await Clipboard.setData(ClipboardData(text: note.content));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已复制到剪贴板'), duration: Duration(seconds: 1)),
      );
    }
  }

  Future<void> _interpretNote(NoteItem note) async {
    if (_interpreting) return;
    final db = DatabaseService.instance;
    _interpreting = true;
    try {
      final config = AppConfig();
      await config.load();
      final service =
          widget.aiServiceFactory?.call(config) ?? AIService(config: config);
      if (!service.isConfigured) {
        if (mounted && widget.isActive && db.isActive) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('请先在设置中配置 AI API')));
        }
        return;
      }
      final result = await service.interpretQuote(note.content, note.bookTitle);
      if (mounted && widget.isActive && db.isActive) {
        await showDialog<void>(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: const Text('AI 金句解读'),
            content: SingleChildScrollView(child: Text(result)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialogContext),
                child: const Text('关闭'),
              ),
            ],
          ),
        );
      }
    } catch (e) {
      if (mounted && widget.isActive && db.isActive) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('AI 解读失败: $e')));
      }
    } finally {
      _interpreting = false;
    }
  }

  Future<void> _openBookDetail(NoteItem note) async {
    final db = DatabaseService.instance;
    try {
      final row = await db.getBook(note.bookId);
      if (!mounted || !db.isActive) return;
      final book = row != null
          ? Book.fromJson(row)
          : Book(bookId: note.bookId, title: note.bookTitle);
      await Navigator.of(context).push(
        MaterialPageRoute(
          builder: (_) => BookDetailPage(book: book, database: db),
        ),
      );
    } catch (e) {
      if (mounted && db.isActive) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('打开书籍失败: $e')));
      }
    }
  }

  /// 导出笔记（遵循当前搜索、书籍、类型与标签筛选条件）
  Future<void> _exportNotes(BuildContext context) async {
    if (!mounted || _exporting) return;
    final provider = context.read<NotesProvider>();
    setState(() => _exporting = true);
    DatabaseService? owner;
    try {
      owner = DatabaseService.instance;
      await ExportService.exportAndShare(
        bookId: provider.selectedBookId,
        query: _searchQuery,
        filter: provider.filter,
        tag: provider.selectedTag,
      );
      if (context.mounted && owner.isActive) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('笔记已导出并分享')),
        );
      }
    } catch (e) {
      if (context.mounted && owner?.isActive == true) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导出失败: $e'), backgroundColor: ReadAmberColors.error),
        );
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.reference != null) {
      return AccountSessionGuard(
          database: _referenceDatabase!, child: _buildReferencePage());
    }
    return Scaffold(
      backgroundColor: ReadAmberPalette.of(context).canvas,
      appBar: AppBar(
        title: const Text('笔记'),
        centerTitle: true,
        elevation: 0,
        backgroundColor: ReadAmberPalette.of(context).canvas,
        foregroundColor: ReadAmberPalette.of(context).ink,
        actions: _subTab == 0
            ? [
                IconButton(
                  icon: const Icon(Icons.auto_stories_outlined),
                  tooltip: '每日回顾',
                  onPressed: _openDailyReview,
                ),
                // AI 摘要
                IconButton(
                  icon: const Icon(Icons.auto_awesome_rounded),
                  tooltip: 'AI 摘要',
                  onPressed: _preparingSummary ? null : _aiSummarize,
                ),
                IconButton(
                    icon: const Icon(Icons.history),
                    tooltip: '历史摘要',
                    onPressed: () {
                      final db = DatabaseService.instance;
                      Navigator.of(context).push(MaterialPageRoute(
                          builder: (_) => AISummaryHistoryPage(database: db)));
                    }),
                // 导出
                IconButton(
                  icon: const Icon(Icons.ios_share_rounded),
                  tooltip: '导出笔记',
                  onPressed: _exporting ? null : () => _exportNotes(context),
                ),
              ]
            : null,
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            color: ReadAmberPalette.of(context).surface,
            child: ReadAmberContent(
              maxWidth: _subTab == 1 ? 1400 : 1080,
              child: _buildModeSwitcher(context),
            ),
          ),
          Expanded(
            child: IndexedStack(
              index: _subTab,
              children: [
                _buildNotesView(context),
                if (_cardsVisited)
                  CardsPage(
                    isActive: widget.isActive && _subTab == 1,
                    embedded: true,
                    aiServiceFactory: widget.aiServiceFactory,
                  )
                else
                  const SizedBox.shrink(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildModeSwitcher(BuildContext context) {
    final palette = ReadAmberPalette.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      child: Container(
        padding: const EdgeInsets.all(4),
        decoration: BoxDecoration(
          color: palette.surfaceMuted,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            Expanded(
              child: _SubTabButton(
                icon: Icons.notes_rounded,
                label: '笔记列表',
                selected: _subTab == 0,
                onTap: () => _selectSubTab(0),
              ),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: _SubTabButton(
                icon: Icons.style_outlined,
                label: '金句卡片',
                selected: _subTab == 1,
                onTap: () => _selectSubTab(1),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildNotesView(BuildContext context) {
    return Consumer<NotesProvider>(
      builder: (context, provider, _) {
        // 搜索和筛选由数据库执行，列表只展示 provider 已加载的页。
        final filteredNotes = provider.notes;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 搜索栏 + 筛选按钮 + 计数（通栏白色头栏）
            Container(
              decoration: BoxDecoration(
                color: ReadAmberPalette.of(context).surface,
                border: Border(
                  bottom: BorderSide(
                    color: ReadAmberPalette.of(context).outline,
                    width: 0.6,
                  ),
                ),
              ),
              child: ReadAmberContent(
                maxWidth: 1080,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                  // 搜索栏
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                    child: TextField(
                      controller: _searchController,
                      focusNode: _searchFocusNode,
                      decoration: InputDecoration(
                        hintText: '搜索笔记内容或书名...',
                        hintStyle: TextStyle(color: ReadAmberPalette.of(context).muted),
                        prefixIcon:
                            Icon(Icons.search, color: ReadAmberPalette.of(context).muted),
                        suffixIcon: _searchQuery.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear, size: 20),
                                onPressed: () {
                                  setState(() {
                                    _searchController.clear();
                                    _searchQuery = '';
                                  });
                                  provider.setSearch('');
                                },
                              )
                            : null,
                        filled: true,
                        fillColor: ReadAmberPalette.of(context).surfaceMuted,
                        contentPadding:
                            const EdgeInsets.symmetric(vertical: 0),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(12),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onChanged: (value) {
                        setState(() {
                          _searchQuery = value;
                        });
                        provider.setSearch(value);
                      },
                    ),
                  ),
                  // 过滤按钮
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        ..._filters.map((filter) {
                          final isSelected = provider.filter == filter;
                          final color = filter == ReadingFilter.favorites
                              ? ReadAmberPalette.of(context).amberText
                              : ReadAmberPalette.of(context).inkSoft;
                          return ReadAmberChip(
                            label: filter.label,
                            selected: isSelected,
                            selectedColor: color,
                            selectedTextColor:
                                ReadAmberPalette.of(context).surface,
                            onTap: () => provider.setFilter(filter),
                          );
                        }),
                        ReadAmberChip(
                          label: provider.selectedBookId == null
                              ? '按书筛选'
                              : (_selectedBookTitle ?? '已选书籍'),
                          icon: Icons.menu_book_outlined,
                          selected: provider.selectedBookId != null,
                          onTap: () => _pickBookFilter(provider),
                        ),
                        ReadAmberChip(
                          label: '按标签筛选',
                          icon: Icons.label_outline,
                          selected: provider.selectedTag != null,
                          onTap: () => _pickTagFilter(provider),
                        ),
                      ],
                    ),
                  ),
                  // 计数
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Row(
                      children: [
                        Text(
                          '共 ${provider.matchedCount} 条',
                          style: TextStyle(
                              fontSize: 12, color: ReadAmberPalette.of(context).muted),
                        ),
                        if (provider.selectedTag case final tag?)
                          Flexible(
                            child: Padding(
                              padding: const EdgeInsets.only(left: 8),
                              child: Text('标签：$tag', maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ),
                        if (provider.isLoading) ...[
                          const SizedBox(width: 8),
                          const SizedBox(
                            width: 12,
                            height: 12,
                            child:
                                CircularProgressIndicator(strokeWidth: 1.5),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
              ),
            ),
            // 列表
            Expanded(
              child: ReadAmberContent(
                maxWidth: 1080,
                child: _buildBody(context, provider, filteredNotes),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildReferencePage() => Scaffold(
        appBar: AppBar(title: const Text('原笔记')),
        body: FutureBuilder<Map<String, dynamic>?>(
            future: _target,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Center(
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Text('原笔记加载失败'),
                  TextButton(
                      onPressed: _loadReference, child: const Text('重试')),
                ]));
              }
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: CircularProgressIndicator());
              }
              final row = snapshot.data;
              if (row == null) {
                return const Center(child: Text('原笔记已不存在；可在摘要历史中核对引用 ID'));
              }
              final note = NoteItem.fromRow(row);
              return ListView(padding: const EdgeInsets.all(16), children: [
                Text('笔记 ID：${note.id}'),
                _NoteCard(
                    key: ValueKey('${note.source.name}:${note.id}'),
                    note: note,
                    initiallyExpanded: true,
                    onFavoriteToggle: () async {
                      final db = _referenceDatabase!;
                      if (!mounted || !db.isActive) return;
                      if (note.source == NoteSource.bookmark) {
                        await db.toggleBookmarkFavorite(note.id, !note.isFav);
                      } else {
                        await db.toggleFavorite(note.id, !note.isFav);
                      }
                      if (!mounted || !db.isActive) return;
                      SyncService.changes.publish(db,
                          favoritesOnly: true,
                          bookIds: {note.bookId},
                          itemIds: {'${note.source.name}:${note.id}'},
                          sources: {note.source.name});
                    }),
              ]);
            }),
      );

  Widget _buildScrollableState(NotesProvider provider, List<Widget> children) =>
      LayoutBuilder(
          builder: (context, constraints) => RefreshIndicator(
                onRefresh: provider.loadNotes,
                child: ListView(
                  physics: const AlwaysScrollableScrollPhysics(),
                  children: [
                    ConstrainedBox(
                      constraints:
                          BoxConstraints(minHeight: constraints.maxHeight),
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: children,
                        ),
                      ),
                    )
                  ],
                ),
              ));

  Widget _buildBody(BuildContext context, NotesProvider provider,
      List<NoteItem> filteredNotes) {
    // 加载中（首次）
    if (provider.isLoading && provider.notes.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text('正在加载笔记...', style: TextStyle(color: ReadAmberPalette.of(context).muted)),
          ],
        ),
      );
    }

    // 错误状态
    if (provider.error != null && provider.notes.isEmpty) {
      return _buildScrollableState(provider, [
        Icon(Icons.error_outline, size: 64, color: ReadAmberPalette.of(context).error),
        const SizedBox(height: 16),
        Text('加载失败', style: TextStyle(fontSize: 16, color: ReadAmberPalette.of(context).muted)),
        const SizedBox(height: 8),
        Text(provider.error!,
            style: TextStyle(fontSize: 12, color: ReadAmberPalette.of(context).muted)),
        const SizedBox(height: 16),
        ElevatedButton.icon(
          onPressed: () => provider.loadNotes(),
          icon: const Icon(Icons.refresh),
          label: const Text('重试'),
        ),
      ]);
    }

    // 空状态
    if (filteredNotes.isEmpty) {
      return _buildScrollableState(provider, [
        Icon(Icons.note_alt_outlined, size: 64, color: ReadAmberPalette.of(context).outline),
        const SizedBox(height: 16),
        Text(
          provider.totalCount == 0 ? '暂无笔记，请先同步书架' : '没有匹配的笔记',
          style: TextStyle(fontSize: 16, color: ReadAmberPalette.of(context).muted),
        ),
        if (provider.notes.isEmpty) ...[
          const SizedBox(height: 8),
          Text(
            '下拉刷新重新加载',
            style: TextStyle(fontSize: 12, color: ReadAmberPalette.of(context).muted),
          ),
        ],
      ]);
    }

    // 正常列表
    final childIndices = <Key, int>{
      for (var i = 0; i < filteredNotes.length; i++)
        ValueKey('${filteredNotes[i].source.name}:${filteredNotes[i].id}'): i,
    };
    return RefreshIndicator(
      onRefresh: () => provider.loadNotes(),
      child: ListView.builder(
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        itemCount: filteredNotes.length +
            (provider.hasMore || provider.error != null ? 1 : 0),
        findChildIndexCallback: (key) => childIndices[key],
        itemBuilder: (context, index) {
          if (index == filteredNotes.length) {
            if (provider.isLoading) {
              return const Center(child: CircularProgressIndicator());
            }
            return TextButton(
                onPressed: provider.error != null
                    ? provider.loadNotes
                    : provider.loadMore,
                child: Text(provider.error == null
                    ? '加载更多'
                    : '加载失败，点击重试: ${provider.error}'));
          }
          final note = filteredNotes[index];
          return _NoteCard(
            key: ValueKey('${note.source.name}:${note.id}'),
            note: note,
            highlightQuery: _searchQuery,
            onFavoriteToggle: () => provider.toggleFavorite(note),
            onCopy: () => _copyNote(note),
            onInterpret: () => _interpretNote(note),
            onMakeCard: () => showQuoteCardSheet(
              context,
              Bookmark(
                bookmarkId: note.id,
                bookId: note.bookId,
                bookTitle: note.bookTitle,
                markText: note.content,
                chapterTitle: note.chapterTitle,
                createdAt: note.createdAt,
                isFav: note.isFav,
              ),
              aiServiceFactory: widget.aiServiceFactory,
            ),
            onOpenBook: () => _openBookDetail(note),
            onEditTags: () => _editTags(provider, note),
          );
        },
      ),
    );
  }
}

class _NoteCard extends StatefulWidget {
  final bool initiallyExpanded;
  final NoteItem note;
  final String highlightQuery;
  final Future<void> Function() onFavoriteToggle;
  final VoidCallback? onCopy;
  final VoidCallback? onInterpret;
  final VoidCallback? onMakeCard;
  final VoidCallback? onOpenBook;
  final VoidCallback? onEditTags;

  const _NoteCard({
    super.key,
    this.initiallyExpanded = false,
    required this.note,
    this.highlightQuery = '',
    required this.onFavoriteToggle,
    this.onCopy,
    this.onInterpret,
    this.onMakeCard,
    this.onOpenBook,
    this.onEditTags,
  });

  @override
  State<_NoteCard> createState() => _NoteCardState();
}

class _NoteCardState extends State<_NoteCard> {
  late bool _isExpanded = widget.initiallyExpanded;
  bool _saving = false;

  Future<void> _toggleFavorite() async {
    if (!mounted || _saving) return;
    setState(() => _saving = true);
    try {
      await widget.onFavoriteToggle();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('收藏保存失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final note = widget.note;
    // 使用数据来源区分划线和笔记，与文本长度无关。
    final isHighlight = note.source == NoteSource.bookmark;
    final accentColor =
        isHighlight ? ReadAmberPalette.of(context).amberText : ReadAmberPalette.of(context).inkSoft;
    // Inspect only the preview boundary, preserving emoji/combining sequences
    // without scanning the rest of a potentially very long note.
    final preview = note.content.characters.take(81).toList(growable: false);
    final hasMore = preview.length > 80;
    final displayContent = _isExpanded || !hasMore
        ? note.content
        : '${preview.take(80).join()}...';

    return GestureDetector(
      onTap: () {
        setState(() {
          _isExpanded = !_isExpanded;
        });
      },
      child: Container(
        margin: const EdgeInsets.only(bottom: 12),
        decoration: BoxDecoration(
          color: ReadAmberPalette.of(context).surface,
          borderRadius: BorderRadius.circular(12),
          boxShadow: [
            BoxShadow(
              color: ReadAmberColors.ink.withValues(alpha: 0.05),
              blurRadius: 8,
              offset: const Offset(0, 2),
            ),
          ],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 类型指示条
            Container(
              height: 3,
              decoration: BoxDecoration(
                color: accentColor,
                borderRadius:
                    const BorderRadius.vertical(top: Radius.circular(12)),
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 头部
                  Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 8, vertical: 2),
                        decoration: BoxDecoration(
                          color: accentColor.withValues(alpha: 0.1),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          isHighlight ? '划线' : '笔记',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w600,
                            color: accentColor,
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          note.bookTitle,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: ReadAmberPalette.of(context).ink,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      GestureDetector(
                        onTap: _saving ? null : _toggleFavorite,
                        child: Icon(
                          note.isFav
                              ? Icons.star_rounded
                              : Icons.star_border_rounded,
                          size: 22,
                          color: note.isFav
                              ? ReadAmberPalette.of(context).amberText
                              : ReadAmberPalette.of(context).outline,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  // 章节
                  if (note.chapterTitle.isNotEmpty)
                    Text(
                      note.chapterTitle,
                      style: TextStyle(fontSize: 12, color: ReadAmberPalette.of(context).muted),
                    ),
                  const SizedBox(height: 10),
                  // 内容
                  if (isHighlight)
                    Container(
                      padding: const EdgeInsets.only(left: 12),
                      decoration: BoxDecoration(
                        border: Border(
                          left: BorderSide(
                            color: accentColor.withValues(alpha: 0.6),
                            width: 3,
                          ),
                        ),
                      ),
                      child: HighlightedText(
                        displayContent,
                        query: widget.highlightQuery,
                        style: TextStyle(
                            fontSize: 14, height: 1.6, color: ReadAmberPalette.of(context).inkSoft),
                      ),
                    )
                  else
                    HighlightedText(
                      displayContent,
                      query: widget.highlightQuery,
                      style: TextStyle(
                          fontSize: 14, height: 1.6, color: ReadAmberPalette.of(context).inkSoft),
                    ),
                  // 展开/收起
                  if (hasMore) ...[
                    const SizedBox(height: 8),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Icon(
                          _isExpanded
                              ? Icons.keyboard_arrow_up_rounded
                              : Icons.keyboard_arrow_down_rounded,
                          size: 20,
                          color: ReadAmberPalette.of(context).muted,
                        ),
                        Text(
                          _isExpanded ? '收起' : '展开全部',
                          style:
                              TextStyle(fontSize: 12, color: ReadAmberPalette.of(context).muted),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 8),
                  if (note.tags.isNotEmpty)
                    Wrap(
                      spacing: 6,
                      children: [
                        for (final tag in note.tags)
                          Chip(
                            label: Text(tag, maxLines: 1, overflow: TextOverflow.ellipsis),
                            visualDensity: VisualDensity.compact,
                          ),
                      ],
                    ),
                  // 时间与快捷操作
                  Row(
                    children: [
                      Icon(Icons.access_time_rounded,
                          size: 14, color: ReadAmberPalette.of(context).muted),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          ReadAmberDateFormat.formatTimestamp(note.createdAt),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 11,
                              color: ReadAmberPalette.of(context).muted),
                        ),
                      ),
                      if (widget.onEditTags != null)
                        IconButton(
                          tooltip: '编辑标签',
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(32, 32),
                            padding: EdgeInsets.zero,
                          ),
                          icon: Icon(Icons.label_outline,
                              size: 16, color: ReadAmberPalette.of(context).inkSoft),
                          onPressed: widget.onEditTags,
                        ),
                      if (widget.onCopy != null)
                        IconButton(
                          tooltip: '复制原文',
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(32, 32),
                            padding: EdgeInsets.zero,
                          ),
                          icon: Icon(Icons.copy_rounded,
                              size: 16,
                              color: ReadAmberPalette.of(context).muted),
                          onPressed: widget.onCopy,
                        ),
                      if (widget.onInterpret != null)
                        IconButton(
                          tooltip: 'AI 解读',
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(32, 32),
                            padding: EdgeInsets.zero,
                          ),
                          icon: Icon(Icons.auto_awesome_outlined,
                              size: 16,
                              color: ReadAmberPalette.of(context).amberText),
                          onPressed: widget.onInterpret,
                        ),
                      if (widget.onMakeCard != null)
                        IconButton(
                          tooltip: '做成金句卡片',
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(32, 32),
                            padding: EdgeInsets.zero,
                          ),
                          icon: Icon(Icons.style_outlined,
                              size: 16,
                              color: ReadAmberPalette.of(context).amberText),
                          onPressed: widget.onMakeCard,
                        ),
                      if (widget.onOpenBook != null)
                        IconButton(
                          tooltip: '查看本书',
                          style: IconButton.styleFrom(
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            minimumSize: const Size(32, 32),
                            padding: EdgeInsets.zero,
                          ),
                          icon: Icon(Icons.menu_book_outlined,
                              size: 16,
                              color: ReadAmberPalette.of(context).inkSoft),
                          onPressed: widget.onOpenBook,
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _DailyReviewSheet extends StatefulWidget {
  final DatabaseService database;
  final Future<void> Function(NoteItem note) onOpenBook;
  const _DailyReviewSheet({
    required this.database,
    required this.onOpenBook,
  });

  @override
  State<_DailyReviewSheet> createState() => _DailyReviewSheetState();
}

class _DailyReviewSheetState extends State<_DailyReviewSheet> {
  static const _batchSize = 5;
  List<NoteItem> _items = [];
  int _offset = 0;
  int _todayCount = 0;
  bool _loading = false;
  VoidCallback? _retry;
  final Set<String> _togglingFavorites = {};
  String? _inlineNotice;
  Timer? _noticeTimer;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _noticeTimer?.cancel();
    super.dispose();
  }

  void _showNotice(String message) {
    _noticeTimer?.cancel();
    setState(() => _inlineNotice = message);
    _noticeTimer = Timer(const Duration(seconds: 2), () {
      if (mounted) setState(() => _inlineNotice = null);
    });
  }

  Future<void> _load({int offset = 0, NoteItem? reviewed}) async {
    if (_loading) return;
    setState(() => _loading = true);
    final db = widget.database;
    final now = DateTime.now();
    final dayStart = DateTime(now.year, now.month, now.day).millisecondsSinceEpoch;
    try {
      if (reviewed != null) {
        await db.markReadingItemReviewed(reviewed, now.millisecondsSinceEpoch);
        reviewed = null;
      }
      var rows = await db.getDailyReviewItems(
        dayStart: dayStart,
        limit: _batchSize,
        offset: offset,
      );
      if (rows.isEmpty && offset > 0) {
        offset = 0;
        rows = await db.getDailyReviewItems(dayStart: dayStart, limit: _batchSize);
      }
      final todayCount = await db.countDailyReviewedItems(dayStart);
      _items = rows.map(NoteItem.fromRow).toList();
      _offset = offset;
      _todayCount = todayCount;
      _retry = null;
    } catch (_) {
      _retry = () => _load(offset: offset, reviewed: reviewed);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _toggleFavorite(NoteItem item) async {
    final key = '${item.source.name}:${item.id}';
    if (!_togglingFavorites.add(key)) return;
    final db = widget.database;
    final next = !item.isFav;
    try {
      if (item.source == NoteSource.bookmark) {
        await db.toggleBookmarkFavorite(item.id, next);
      } else {
        await db.toggleFavorite(item.id, next);
      }
      if (!mounted || !db.isActive) return;
      setState(() => item.isFav = next);
      SyncService.changes.publish(
        db,
        favoritesOnly: true,
        bookIds: {item.bookId},
        itemIds: {key},
        sources: {item.source.name},
      );
    } catch (_) {
      if (mounted && db.isActive) _showNotice('收藏保存失败');
    } finally {
      _togglingFavorites.remove(key);
    }
  }

  Future<void> _editTags(NoteItem item) async {
    final db = widget.database;
    await showDialog<void>(
      context: context,
      builder: (_) => ReadingTagsEditor(
        database: db,
        tags: item.tags,
        onSave: (tags) async {
          await db.setReadingTags(item, tags);
          if (!db.isActive) return;
          final sorted = tags.toList()..sort();
          if (mounted) {
            setState(() {
              final idx = _items.indexOf(item);
              if (idx >= 0) {
                _items[idx] = NoteItem(
                  id: item.id,
                  bookId: item.bookId,
                  bookTitle: item.bookTitle,
                  content: item.content,
                  chapterTitle: item.chapterTitle,
                  createdAt: item.createdAt,
                  isFav: item.isFav,
                  source: item.source,
                  tags: sorted,
                );
              }
            });
          }
          SyncService.changes.publish(
            db,
            kind: SyncChangeKind.items,
            bookIds: {item.bookId},
          );
        },
      ),
    );
  }

  Future<void> _openQuoteCard(NoteItem item) => showQuoteCardSheet(
        context,
        Bookmark(
          bookmarkId: item.id,
          bookId: item.bookId,
          bookTitle: item.bookTitle,
          markText: item.content,
          chapterTitle: item.chapterTitle,
          createdAt: item.createdAt,
          isFav: item.isFav,
        ),
        database: widget.database,
      );

  Future<void> _copy(NoteItem item) async {
    await Clipboard.setData(ClipboardData(text: item.content));
    if (mounted) _showNotice('已复制到剪贴板');
  }

  @override
  Widget build(BuildContext context) {
    final palette = ReadAmberPalette.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.auto_stories_outlined, color: palette.amberText),
                const SizedBox(width: 8),
                const Text('每日回顾',
                    style:
                        TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _inlineNotice ?? '今日已回顾 $_todayCount 条',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: _inlineNotice != null
                          ? palette.amberText
                          : palette.muted,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed:
                      _loading ? null : () => _load(offset: _offset + _batchSize),
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: const Text('换一批'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            if (_loading)
              const Padding(
                padding: EdgeInsets.all(24),
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_retry != null)
              Center(
                child: TextButton(
                  onPressed: _retry,
                  child: const Text('每日回顾更新失败，点击重试'),
                ),
              )
            else if (_items.isEmpty)
              Padding(
                padding: const EdgeInsets.all(24),
                child: Center(
                  child: Text('暂无可回顾的划线与笔记',
                      style: TextStyle(color: palette.muted)),
                ),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: _items.length,
                  separatorBuilder: (_, __) => const SizedBox(height: 8),
                  itemBuilder: (_, index) {
                    final item = _items[index];
                    return Container(
                      padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
                      decoration: BoxDecoration(
                        color: palette.canvas,
                        borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: palette.outline, width: 0.7),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            item.content,
                            style: TextStyle(
                                fontSize: 14,
                                height: 1.5,
                                color: palette.ink),
                          ),
                          if (item.tags.isNotEmpty) ...[
                            const SizedBox(height: 6),
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              children: [
                                for (final tag in item.tags)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 8, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: palette.surfaceMuted,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Text(
                                      '#$tag',
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: palette.muted,
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                          const SizedBox(height: 4),
                          Row(
                            children: [
                              Expanded(
                                child: Text(
                                  '—— 《${item.bookTitle}》',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                      fontSize: 12, color: palette.muted),
                                ),
                              ),
                              IconButton(
                                tooltip: item.isFav ? '取消收藏' : '收藏',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(30, 30),
                                  padding: EdgeInsets.zero,
                                ),
                                icon: Icon(
                                  item.isFav
                                      ? Icons.star_rounded
                                      : Icons.star_border_rounded,
                                  size: 17,
                                  color: item.isFav
                                      ? palette.amberText
                                      : palette.muted,
                                ),
                                onPressed: () => _toggleFavorite(item),
                              ),
                              IconButton(
                                tooltip: '编辑标签',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(30, 30),
                                  padding: EdgeInsets.zero,
                                ),
                                icon: const Icon(Icons.label_outline, size: 17),
                                onPressed: () => _editTags(item),
                              ),
                              IconButton(
                                tooltip: '做成金句卡片',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(30, 30),
                                  padding: EdgeInsets.zero,
                                ),
                                icon: Icon(Icons.style_outlined,
                                    size: 17, color: palette.amberText),
                                onPressed: () => _openQuoteCard(item),
                              ),
                              IconButton(
                                tooltip: '查看本书',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(30, 30),
                                  padding: EdgeInsets.zero,
                                ),
                                icon: const Icon(Icons.menu_book_outlined,
                                    size: 17),
                                onPressed: () {
                                  Navigator.pop(context);
                                  widget.onOpenBook(item);
                                },
                              ),
                              IconButton(
                                tooltip: '复制正文',
                                style: IconButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  minimumSize: const Size(30, 30),
                                  padding: EdgeInsets.zero,
                                ),
                                icon: const Icon(Icons.copy, size: 16),
                                onPressed: () => _copy(item),
                              ),
                              TextButton(
                                style: TextButton.styleFrom(
                                  tapTargetSize:
                                      MaterialTapTargetSize.shrinkWrap,
                                  visualDensity: VisualDensity.compact,
                                  minimumSize: const Size(0, 30),
                                  padding: const EdgeInsets.symmetric(
                                      horizontal: 6),
                                ),
                                onPressed: () =>
                                    _load(offset: _offset, reviewed: item),
                                child: const Text('已回顾'),
                              ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _SubTabButton extends StatelessWidget {
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _SubTabButton({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = ReadAmberPalette.of(context);
    return Material(
      color: selected ? palette.surface : Colors.transparent,
      borderRadius: BorderRadius.circular(9),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(9),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 10),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 16,
                color: selected ? palette.ink : palette.muted,
              ),
              const SizedBox(width: 6),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? palette.ink : palette.muted,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
