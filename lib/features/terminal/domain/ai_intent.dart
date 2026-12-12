import 'completion_command_metadata.dart';
import 'completion_context.dart';

enum TerminalInputIntent { command, naturalLanguage, uncertain }

// Only a standalone retry shortens the task. Requests with a count or other conditions keep their budget.
final _singleRetry = RegExp(
  r'^(?:(?:请|帮我|请帮我)?(?:重试|再试|再跑|再执行|重新执行|再来)(?:一次|一下|一遍)?|'
  r'(?:please\s+)?(?:retry|try again|run it again|repeat)(?: once)?)[。.!！]?$',
  caseSensitive: false,
);

int terminalAiTaskLimit(String instruction, int configured) =>
    configured > 1 && _singleRetry.hasMatch(instruction.trim()) ? 1 : configured;

TerminalInputIntent terminalInputIntent(String text) {
  final line = text.trim();
  if (line.isEmpty || line.length > 2048) return TerminalInputIntent.uncertain;
  final first = line.split(RegExp(r'\s+')).first;
  if (completionCommandMetadata(first) != null ||
      first.contains('/') ||
      first.contains('\\') ||
      RegExp(r'^(?:\./|\.\./|~|[A-Za-z]:)').hasMatch(first)) {
    return TerminalInputIntent.command;
  }
  if (RegExp(r'^(?:请(?:帮我)?|帮我|如何|怎么|怎样|为什么|查看|显示|查找|列出|检查|生成|删除|创建|统计|找出|解释|帮忙)').hasMatch(line) &&
      RegExp(r'[㐀-鿿]').hasMatch(line) &&
      line.length >= 4) {
    return TerminalInputIntent.naturalLanguage;
  }
  if (RegExp(
    r'^(?:please\s+|how\s+(?:do|can|to)\b|why\s+|show\s+me\s+|find\s+the\s+|help\s+me\s+)',
    caseSensitive: false,
  ).hasMatch(line)) {
    return TerminalInputIntent.naturalLanguage;
  }
  final parsed = CompletionContext.parse(line);
  if (parsed.supported &&
      (parsed.words.any((word) => word.value.startsWith('-')) || line.contains('=') || line.contains('|'))) {
    return TerminalInputIntent.command;
  }
  return TerminalInputIntent.uncertain;
}
