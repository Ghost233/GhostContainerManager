import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/ui/command_argv.dart';

void main() {
  group('tryParseCommandArgv', () {
    test('returns empty list for empty and whitespace-only input', () {
      expect(tryParseCommandArgv(''), isEmpty);
      expect(tryParseCommandArgv('   \t\n\r  '), isEmpty);
    });

    test('splits plain tokens on arbitrary whitespace', () {
      expect(tryParseCommandArgv('echo hello world'), [
        'echo',
        'hello',
        'world',
      ]);
      expect(tryParseCommandArgv('  ls\t-la \n /var/log  '), [
        'ls',
        '-la',
        '/var/log',
      ]);
    });

    test('handles double and single quotes and adjacent segments', () {
      expect(tryParseCommandArgv('sh -c "echo hello world"'), [
        'sh',
        '-c',
        'echo hello world',
      ]);
      expect(tryParseCommandArgv("python -c 'print(\"hi\")'"), [
        'python',
        '-c',
        'print("hi")',
      ]);
      expect(tryParseCommandArgv('"/bin/sh" -c "it\'s fine" \'tail -f\''), [
        '/bin/sh',
        '-c',
        "it's fine",
        'tail -f',
      ]);
      expect(tryParseCommandArgv('foo"bar"\'baz\''), ['foobarbaz']);
      expect(tryParseCommandArgv('--msg="hello world"'), ['--msg=hello world']);
    });

    test('preserves empty quoted tokens', () {
      expect(tryParseCommandArgv('""'), ['']);
      expect(tryParseCommandArgv("''"), ['']);
      expect(tryParseCommandArgv('echo "" \'\' end'), ['echo', '', '', 'end']);
      expect(tryParseCommandArgv('"" ""'), ['', '']);
    });

    test(
      'handles backslash escaping outside quotes and inside double quotes',
      () {
        expect(tryParseCommandArgv(r'echo hello\ world'), [
          'echo',
          'hello world',
        ]);
        expect(tryParseCommandArgv(r'echo \"quoted\"'), ['echo', '"quoted"']);
        expect(tryParseCommandArgv(r"echo \'single\'"), ['echo', "'single'"]);
        expect(tryParseCommandArgv(r'echo a\\b'), ['echo', r'a\b']);
        expect(tryParseCommandArgv(r'echo "a\"b\\c"'), ['echo', r'a"b\c']);
        expect(tryParseCommandArgv(r'echo \\'), ['echo', r'\']);
        expect(tryParseCommandArgv(r'echo "end\\"'), ['echo', r'end\']);
      },
    );

    test('treats backslash literally inside single quotes', () {
      expect(tryParseCommandArgv(r"echo 'a\b'"), ['echo', r'a\b']);
      expect(tryParseCommandArgv(r"echo 'a\'"), ['echo', r'a\']);
      expect(tryParseCommandArgv(r"echo 'a\\b'"), ['echo', r'a\\b']);
    });

    test('preserves Unicode and surrogate-pair runes', () {
      expect(tryParseCommandArgv('echo "你好 世界" \'🚀\''), [
        'echo',
        '你好 世界',
        '🚀',
      ]);
      expect(tryParseCommandArgv(r'echo \🚀'), ['echo', '🚀']);
    });

    test('returns null on unclosed quotes or trailing backslash', () {
      expect(tryParseCommandArgv('"'), isNull);
      expect(tryParseCommandArgv("'"), isNull);
      expect(tryParseCommandArgv('echo "unterminated'), isNull);
      expect(tryParseCommandArgv("echo 'unterminated"), isNull);
      expect(tryParseCommandArgv(r'echo "escaped quote\"'), isNull);
      expect(tryParseCommandArgv(r'\'), isNull);
      expect(tryParseCommandArgv(r'echo \'), isNull);
      expect(tryParseCommandArgv(r'echo trailing\'), isNull);
      expect(tryParseCommandArgv(r'"trailing\'), isNull);
    });

    test('returns an unmodifiable list', () {
      final parsed = tryParseCommandArgv('echo hi')!;
      expect(() => parsed.add('nope'), throwsUnsupportedError);
    });
  });

  group('parseCommandArgv', () {
    test('returns parsed tokens and allows empty input', () {
      expect(parseCommandArgv(''), isEmpty);
      expect(parseCommandArgv('   '), isEmpty);
      expect(parseCommandArgv('printf "%s" "a b"'), ['printf', '%s', 'a b']);
      expect(parseCommandArgv('""'), ['']);
    });

    test('throws FormatException with Chinese message on malformed input', () {
      for (final malformed in [
        'echo "unclosed',
        "echo 'unclosed",
        r'echo trailing\',
        r'\',
        r'"open\',
      ]) {
        expect(
          () => parseCommandArgv(malformed),
          throwsA(
            isA<FormatException>().having(
              (error) => error.message,
              'message',
              '命令包含未闭合的引号或转义符',
            ),
          ),
          reason: 'Expected FormatException for $malformed',
        );
      }
    });
  });
}
