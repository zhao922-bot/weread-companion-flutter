import 'package:flutter/material.dart';
import '../services/database.dart';
import '../services/sync_service.dart';
import 'account_session_guard.dart';

class ReadingTagPicker extends StatefulWidget {
  const ReadingTagPicker({
    super.key,
    required this.database,
    this.selectedTag,
    this.bookId,
  });

  final DatabaseService database;
  final String? selectedTag;
  final String? bookId;

  @override
  State<ReadingTagPicker> createState() => _ReadingTagPickerState();
}

class _ReadingTagPickerState extends State<ReadingTagPicker> {
  late Future<List<String>> _tags =
      widget.database.getReadingTags(bookId: widget.bookId);
  bool _busy = false;

  void _reload() {
    setState(() {
      _tags = widget.database.getReadingTags(bookId: widget.bookId);
    });
  }

  Future<void> _renameTag(String oldTag) async {
    var input = oldTag;
    final renamed = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('重命名标签'),
        content: TextFormField(
          initialValue: oldTag,
          autofocus: true,
          onChanged: (v) => input = v,
          decoration: const InputDecoration(
            labelText: '新标签名',
            helperText: '若目标标签已存在，将自动合并',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, input.trim()),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (renamed == null ||
        renamed.isEmpty ||
        renamed == oldTag ||
        !mounted ||
        !widget.database.isActive) {
      return;
    }
    setState(() => _busy = true);
    try {
      await widget.database.renameReadingTag(oldTag, renamed);
      if (!mounted || !widget.database.isActive) return;
      SyncService.changes.publish(
        widget.database,
        kind: SyncChangeKind.items,
        renamedFromTag: oldTag,
        renamedToTag: renamed,
      );
      if (widget.selectedTag == oldTag) {
        Navigator.pop(context, (tag: renamed as String?));
        return;
      }
      _reload();
    } catch (e) {
      if (mounted && widget.database.isActive) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('重命名标签失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteTag(String tag) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('删除标签'),
        content: Text('确定从所有划线和笔记中移除标签「#$tag」吗？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || !widget.database.isActive) return;
    setState(() => _busy = true);
    try {
      await widget.database.deleteReadingTag(tag);
      if (!mounted || !widget.database.isActive) return;
      SyncService.changes.publish(
        widget.database,
        kind: SyncChangeKind.items,
        deletedTag: tag,
      );
      if (widget.selectedTag == tag) {
        Navigator.pop(context, (tag: null as String?));
        return;
      }
      _reload();
    } catch (e) {
      if (mounted && widget.database.isActive) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('删除标签失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AccountSessionGuard(
        database: widget.database,
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text('按标签筛选',
                    style: Theme.of(context).textTheme.titleMedium),
              ),
              ListTile(
                leading: const Icon(Icons.all_inbox_outlined),
                title: const Text('全部标签'),
                selected: widget.selectedTag == null,
                onTap: () => Navigator.pop(context, (tag: null as String?)),
              ),
              Flexible(
                child: FutureBuilder<List<String>>(
                  future: _tags,
                  builder: (context, snapshot) {
                    if (snapshot.connectionState != ConnectionState.done) {
                      return const Padding(
                        padding: EdgeInsets.all(16),
                        child: CircularProgressIndicator(),
                      );
                    }
                    if (snapshot.hasError) {
                      return TextButton(
                        onPressed: _reload,
                        child: const Text('标签加载失败，点击重试'),
                      );
                    }
                    final tags = snapshot.data!;
                    if (tags.isEmpty) {
                      return const Padding(
                        padding: EdgeInsets.all(16),
                        child: Text('暂无标签'),
                      );
                    }
                    return ListView.builder(
                      shrinkWrap: true,
                      itemCount: tags.length,
                      itemBuilder: (context, index) {
                        final tag = tags[index];
                        return ListTile(
                          leading: const Icon(Icons.label_outline),
                          title: Text(tag),
                          selected: widget.selectedTag == tag,
                          trailing: PopupMenuButton<String>(
                            tooltip: '管理标签',
                            enabled: !_busy,
                            onSelected: (action) {
                              if (action == 'rename') {
                                _renameTag(tag);
                              } else {
                                _deleteTag(tag);
                              }
                            },
                            itemBuilder: (_) => const [
                              PopupMenuItem(
                                value: 'rename',
                                child: Text('重命名 / 合并'),
                              ),
                              PopupMenuItem(
                                value: 'delete',
                                child: Text('删除标签'),
                              ),
                            ],
                          ),
                          onTap: () => Navigator.pop(context, (tag: tag)),
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      );
}

class ReadingTagsEditor extends StatefulWidget {
  const ReadingTagsEditor({
    super.key,
    required this.database,
    required this.tags,
    required this.onSave,
  });

  final DatabaseService database;
  final List<String> tags;
  final Future<void> Function(Set<String>) onSave;

  @override
  State<ReadingTagsEditor> createState() => _ReadingTagsEditorState();
}

class _ReadingTagsEditorState extends State<ReadingTagsEditor> {
  late final Set<String> _tags = widget.tags.toSet();
  late final Future<List<String>> _suggestions = widget.database.getReadingTags();
  final TextEditingController _input = TextEditingController();
  bool _saving = false;
  Object? _error;

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  void _addTag() {
    final tag = _input.text.trim();
    if (tag.isEmpty) return;
    setState(() => _tags.add(tag));
    _input.clear();
  }

  Future<void> _save() async {
    if (_saving) return;
    _addTag();
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSave(_tags);
      if (mounted && widget.database.isActive) Navigator.pop(context);
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = error;
          _saving = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => AccountSessionGuard(
        database: widget.database,
        child: AlertDialog(
          title: const Text('编辑标签'),
          scrollable: true,
          content: SizedBox(
            width: 360,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: [
                    for (final tag in _tags)
                      InputChip(
                        label: Text(tag,
                            maxLines: 1, overflow: TextOverflow.ellipsis),
                        deleteButtonTooltipMessage: '移除 $tag',
                        onDeleted: _saving
                            ? null
                            : () => setState(() => _tags.remove(tag)),
                      ),
                  ],
                ),
                TextField(
                  controller: _input,
                  enabled: !_saving,
                  onSubmitted: (_) => _addTag(),
                  decoration: InputDecoration(
                    labelText: '新标签',
                    suffixIcon: IconButton(
                      tooltip: '添加标签',
                      onPressed: _saving ? null : _addTag,
                      icon: const Icon(Icons.add),
                    ),
                    errorText: _error == null ? null : '保存标签失败：$_error',
                  ),
                ),
                FutureBuilder<List<String>>(
                  future: _suggestions,
                  builder: (context, snapshot) {
                    final available = (snapshot.data ?? const <String>[])
                        .where((tag) => !_tags.contains(tag))
                        .toList();
                    if (available.isEmpty) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '已有标签（点击快速添加）',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                          const SizedBox(height: 6),
                          Wrap(
                            spacing: 6,
                            runSpacing: 4,
                            children: [
                              for (final tag in available)
                                ActionChip(
                                  label: Text(tag,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis),
                                  onPressed: _saving
                                      ? null
                                      : () => setState(() => _tags.add(tag)),
                                ),
                            ],
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: _saving ? null : () => Navigator.pop(context),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: _saving ? null : _save,
              child: const Text('保存'),
            ),
          ],
        ),
      );
}
