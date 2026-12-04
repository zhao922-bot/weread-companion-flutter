import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;
import 'package:url_launcher/url_launcher.dart';

/// 跨平台本地文件选择、另存为与打开目录辅助服务。
abstract final class FileActionService {
  static const _jsonGroup = XTypeGroup(label: 'JSON 备份', extensions: ['json']);
  static const _pngGroup = XTypeGroup(label: 'PNG 图片', extensions: ['png']);

  /// 选择本地 JSON 备份文件并读取其 UTF-8 文本；取消时返回 null。
  static Future<String?> pickJsonFileText() async {
    final file = await openFile(acceptedTypeGroups: const [_jsonGroup]);
    if (file == null) return null;
    return file.readAsString();
  }

  /// 选择本地文件夹（用于 Obsidian 按书批量导出）；取消时返回 null。
  static Future<String?> pickDirectory() =>
      getDirectoryPath(confirmButtonText: '选择此文件夹');

  /// 将 JSON 文本另存为用户指定的文件；取消时返回 null。
  static Future<String?> saveJsonFile(
      String suggestedName, String content) async {
    final location = await getSaveLocation(
      suggestedName: suggestedName,
      acceptedTypeGroups: const [_jsonGroup],
    );
    if (location == null) return null;
    final targetPath = location.path.toLowerCase().endsWith('.json')
        ? location.path
        : '${location.path}.json';
    await File(targetPath).writeAsString(content);
    return targetPath;
  }

  /// 将一张或多张卡片 PNG 字节另存到用户指定路径；取消时返回 null。
  /// 多张长图自动按 `_1.png`、`_2.png` 命名保存到同目录。
  static Future<List<String>?> savePngFiles(
    String suggestedName,
    List<List<int>> pages,
  ) async {
    final location = await getSaveLocation(
      suggestedName: suggestedName,
      acceptedTypeGroups: const [_pngGroup],
    );
    if (location == null) return null;
    final targetPath = location.path.toLowerCase().endsWith('.png')
        ? location.path
        : '${location.path}.png';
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
