import 'package:flutter/material.dart';
import '../theme/readamber_theme.dart';

/// 支持搜索关键词高亮的文本组件；无查询词时退化为普通 Text。
class HighlightedText extends StatelessWidget {
  final String text;
  final String query;
  final TextStyle? style;
  final int? maxLines;
  final TextOverflow? overflow;

  const HighlightedText(
    this.text, {
    super.key,
    this.query = '',
    this.style,
    this.maxLines,
    this.overflow,
  });

  @override
  Widget build(BuildContext context) {
    final needle = query.trim();
    if (needle.isEmpty) {
      return Text(text, style: style, maxLines: maxLines, overflow: overflow);
    }
    final lowerText = text.toLowerCase();
    final lowerNeedle = needle.toLowerCase();
    final spans = <TextSpan>[];
    final palette = ReadAmberPalette.of(context);
    final highlightStyle = TextStyle(
      backgroundColor: palette.amber.withValues(alpha: 0.35),
      color: palette.ink,
      fontWeight: FontWeight.w600,
    );
    var start = 0;
    while (start < text.length) {
      final index = lowerText.indexOf(lowerNeedle, start);
      if (index == -1) {
        spans.add(TextSpan(text: text.substring(start)));
        break;
      }
      if (index > start) {
        spans.add(TextSpan(text: text.substring(start, index)));
      }
      final end = index + needle.length;
      spans.add(
          TextSpan(text: text.substring(index, end), style: highlightStyle));
      start = end;
    }
    return Text.rich(
      TextSpan(style: style, children: spans),
      maxLines: maxLines,
      overflow: overflow ?? TextOverflow.clip,
    );
  }
}
