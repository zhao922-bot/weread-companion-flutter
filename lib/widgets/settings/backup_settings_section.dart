import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:provider/provider.dart';
import '../../providers/app_config_provider.dart';
import '../../services/backup_service.dart';
import '../../services/export_service.dart';
import '../../services/file_action_service.dart';
import 'settings_section.dart';

enum _RestoreMode { paste, file }

/// 数据导出与本地 JSON 完整备份/恢复分区。
class BackupSettingsSection extends StatefulWidget {
  const BackupSettingsSection({super.key});

  @override
  State<BackupSettingsSection> createState() => _BackupSettingsSectionState();
}

class _BackupSettingsSectionState extends State<BackupSettingsSection> {
  bool _working = false;

  void _feedback(String message, {String? openDirectoryPath}) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        action: openDirectoryPath == null
            ? null
            : SnackBarAction(
                label: '打开文件夹',
                onPressed: () =>
                    FileActionService.openDirectory(openDirectoryPath),
              ),
      ),
    );
  }

  Future<void> _run(Future<void> Function() task,
      [String? successMessage]) async {
    setState(() => _working = true);
    try {
      await task();
      if (mounted && successMessage != null) _feedback(successMessage);
    } catch (e) {
      if (mounted) _feedback('操作失败: $e');
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _exportObsidianVault() async {
    await _run(() async {
      final dir = await FileActionService.pickDirectory();
      if (dir == null || !mounted) return;
      final result = await ExportService.exportBooksToDirectory(dir);
      if (mounted) {
        _feedback(result.summary, openDirectoryPath: result.directoryPath);
      }
    });
  }

  Future<void> _saveBackupToFile() async {
    await _run(() async {
      final path = await BackupService.saveBackupToFile();
      if (path != null && mounted) {
        _feedback('已保存完整 JSON 备份', openDirectoryPath: p.dirname(path));
      }
    });
  }

  Future<void> _showRestoreDialog() async {
    var input = '';
    final mode = await showDialog<_RestoreMode>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('恢复 JSON 备份'),
        content: TextFormField(
          minLines: 4,
          maxLines: 8,
          onChanged: (v) => input = v,
          decoration: const InputDecoration(
            hintText: '粘贴备份 JSON 内容…',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, _RestoreMode.file),
            child: const Text('选择文件'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, _RestoreMode.paste),
            child: const Text('开始恢复'),
          ),
        ],
      ),
    );
    if (mode == null || !mounted) return;
    await _run(() async {
      final raw = mode == _RestoreMode.file
          ? await FileActionService.pickJsonFileText()
          : input;
      if (raw == null || raw.trim().isEmpty || !mounted) return;
      final result = await BackupService.restoreFromJson(raw.trim());
      if (mounted) _feedback(result.summary);
    });
  }

  @override
  Widget build(BuildContext context) {
    final canBrowse = context.watch<AppConfigProvider>().canBrowseLocal;
    final enabled = canBrowse && !_working;
    final desktopSave = FileActionService.supportsSaveDialog;
    return SettingsSection(
      title: '数据与备份',
      children: [
        ListTile(
          leading: const Icon(Icons.description_outlined),
          title: const Text('导出 Obsidian Markdown'),
          subtitle: const Text('包含 YAML Frontmatter 属性头与标签'),
          enabled: enabled,
          onTap: enabled
              ? () => _run(
                    () => ExportService.exportAndShare(
                      obsidianFrontmatter: true,
                    ),
                    '已导出 Obsidian Markdown',
                  )
              : null,
        ),
        if (desktopSave) ...[
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.folder_copy_outlined),
            title: const Text('按书批量导出到 Obsidian 目录'),
            subtitle: const Text('每本书生成独立 .md 文件，适合直接写入 Obsidian 仓库'),
            enabled: enabled,
            onTap: enabled ? _exportObsidianVault : null,
          ),
        ],
        const Divider(height: 1),
        ListTile(
          leading: const Icon(Icons.backup_outlined),
          title: const Text('导出完整备份（JSON）'),
          subtitle: const Text('保留书架、划线、笔记、收藏状态与 AI 摘要历史'),
          enabled: enabled,
          onTap: enabled
              ? () => _run(BackupService.exportAndShare, '已导出完整 JSON 备份')
              : null,
        ),
        if (desktopSave) ...[
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.save_alt_rounded),
            title: const Text('另存完整备份到本地文件'),
            subtitle: const Text('直接选择本地路径保存 .json 备份文件'),
            enabled: enabled,
            onTap: enabled ? _saveBackupToFile : null,
          ),
        ],
        const Divider(height: 1),
        ListTile(
          leading: const Icon(Icons.restore_outlined),
          title: const Text('从 JSON 恢复备份'),
          subtitle: const Text('支持选择本地 .json 文件或粘贴内容恢复'),
          enabled: enabled,
          onTap: enabled ? _showRestoreDialog : null,
        ),
      ],
    );
  }
}
