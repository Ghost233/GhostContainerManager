/// Shell-free quoted argv tokenizer shared by container and Compose UIs.
library;

const String _unclosedQuoteOrEscapeMessage = '命令包含未闭合的引号或转义符';

/// Splits [input] into an unmodifiable list of argv tokens without invoking a
/// shell.
///
/// - Splits on whitespace outside quotes.
/// - Supports single (`'...'`) and double (`"..."`) quotes; adjacent quoted and
///   unquoted segments merge into a single token, and empty quotes (`""` /
///   `''`) produce an empty-string token.
/// - Backslash (`\`) escapes the next Unicode scalar value outside quotes and
///   inside double quotes, while inside single quotes it is treated literally.
/// - Returns `null` when a quote is left unclosed or [input] ends with a
///   trailing backslash escape.
List<String>? tryParseCommandArgv(String input) {
  final arguments = <String>[];
  final current = StringBuffer();
  String? quote;
  var escaped = false;
  var started = false;

  for (final rune in input.runes) {
    final value = String.fromCharCode(rune);
    if (escaped) {
      current.write(value);
      escaped = false;
      started = true;
    } else if (value == r'\' && quote != "'") {
      escaped = true;
      started = true;
    } else if (quote != null) {
      if (value == quote) {
        quote = null;
      } else {
        current.write(value);
      }
      started = true;
    } else if (value == "'" || value == '"') {
      quote = value;
      started = true;
    } else if (value.trim().isEmpty) {
      if (started) {
        arguments.add(current.toString());
        current.clear();
        started = false;
      }
    } else {
      current.write(value);
      started = true;
    }
  }

  if (escaped || quote != null) return null;
  if (started) arguments.add(current.toString());
  return List<String>.unmodifiable(arguments);
}

/// Splits [input] into an unmodifiable list of argv tokens without invoking a
/// shell.
///
/// Throws a [FormatException] with a Chinese message when a quote is left
/// unclosed or [input] ends with a trailing backslash escape. Empty or
/// whitespace-only input yields an empty list; callers requiring a non-empty
/// command should check the returned list themselves.
List<String> parseCommandArgv(String input) {
  final arguments = tryParseCommandArgv(input);
  if (arguments == null) {
    throw const FormatException(_unclosedQuoteOrEscapeMessage);
  }
  return arguments;
}
