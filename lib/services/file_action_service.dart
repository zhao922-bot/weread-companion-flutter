import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

/// 跨平台本地文件选择、另存为与打开目录辅助服务。
abstract final class FileActionService {
  static const _jsonGroup = XTypeGroup(label: 'JSON 备份', extensions: ['json']);
  static const _mdGroup = XTypeGroup(label: 'Markdown 文档', extensions: ['md']);
  static const _pngGroup = XTypeGroup(label: 'PNG 图片', extensions: ['png']);

  @visibleForTesting
  static bool? supportsSaveDialogOverride;

  /// Android/iOS 的 file_selector 未实现系统另存对话框；仅桌面端可直接选路径写入。
  static bool get supportsSaveDialog =>
      supportsSaveDialogOverride ??
      (!kIsWeb && (Platform.isWindows || Platform.isMacOS || Platform.isLinux));

  /// 选择本地 JSON 备份文件并读取其 UTF-8 文本；取消时返回 null。
  static Future<String?> pickJsonFileText() async {
    final file = await openFile(acceptedTypeGroups: const [_jsonGroup]);
    if (file == null) return null;
    return file.readAsString();
  }

  /// 选择本地文件夹（用于 Obsidian 按书批量导出）；取消时返回 null。
  static Future<String?> pickDirectory() =>
      getDirectoryPath(confirmButtonText: '选择此文件夹');

  static String _ensureExtension(String name, String extension) =>
      name.toLowerCase().endsWith(extension) ? name : '$name$extension';

  static Future<String?> _saveTextFile(
    String suggestedName,
    String content,
    XTypeGroup group,
    String extension,
  ) async {
    if (!supportsSaveDialog) {
      final tempDir = await getTemporaryDirectory();
      final safeName = _ensureExtension(
        suggestedName.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]+'), '_'),
        extension,
      );
      final file = File(p.join(tempDir.path, 'readamber_share_$safeName'));
      await file.writeAsString(content);
      await Share.shareXFiles([XFile(file.path)]);
      return null;
    }
    final location = await getSaveLocation(
      suggestedName: suggestedName,
      acceptedTypeGroups: [group],
    );
    if (location == null) return null;
    final targetPath = _ensureExtension(location.path, extension);
    await File(targetPath).writeAsString(content);
    return targetPath;
  }

  /// 将 JSON 文本另存为用户指定的文件；取消或走系统分享时返回 null。
  static Future<String?> saveJsonFile(String suggestedName, String content) =>
      _saveTextFile(suggestedName, content, _jsonGroup, '.json');

  /// 将 Markdown 文本另存为用户指定的文件；取消或走系统分享时返回 null。
  static Future<String?> saveMarkdownFile(
          String suggestedName, String content) =>
      _saveTextFile(suggestedName, content, _mdGroup, '.md');

  /// 将一张或多张卡片 PNG 字节另存到用户指定路径；取消或走系统分享时返回 null。
  /// 多张长图自动按 `_1.png`、`_2.png` 命名保存到同目录。
  static Future<List<String>?> savePngFiles(
    String suggestedName,
    List<List<int>> pages,
  ) async {
    if (!supportsSaveDialog) {
      final tempDir = await getTemporaryDirectory();
      final base = p.withoutExtension(
        suggestedName.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]+'), '_'),
      );
      final files = <XFile>[];
      for (var i = 0; i < pages.length; i++) {
        final suffix = pages.length == 1 ? '' : '_${i + 1}';
        final file =
            File(p.join(tempDir.path, 'readamber_share_$base$suffix.png'));
        await file.writeAsBytes(pages[i]);
        files.add(XFile(file.path));
      }
      await Share.shareXFiles(files);
      return null;
    }
    final location = await getSaveLocation(
      suggestedName: suggestedName,
      acceptedTypeGroups: const [_pngGroup],
    );
    if (location == null) return null;
    final targetPath = _ensureExtension(location.path, '.png');
    if (pages.length == 1) {
      await File(targetPath).writeAsBytes(pages.single);
      return [targetPath];
    }
    final stem = p.withoutExtension(targetPath);
    final saved = <String>[];
    for (var i = 0; i < pages.length; i++) {
      final path = '${stem}_${i + 1}.png';
      await File(path).writeAsBytes(pages[i]);
      saved.add(path);
    }
    return saved;
  }

  /// 打开本地目录（桌面端呼起资源管理器/访达）。
  static Future<bool> openDirectory(String directoryPath) => launchUrl(
        Uri.directory(directoryPath),
        mode: LaunchMode.externalApplication,
      );

  /// 打开指定文件所在的父目录。
  static Future<bool> openContainingDirectory(String filePath) =>
      openDirectory(p.dirname(filePath));
}
