import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/mcp/tool_catalog.dart';

const Set<String> _entryTools = <String>{'gcm_help', 'gcm_query', 'gcm_call'};

const List<int> _staleToolTotals = <int>[35, 38, 52, 64, 71, 91];

File _readRepoFile(String relativePath) {
  final file = File(relativePath);
  expect(
    file.existsSync(),
    isTrue,
    reason: '缺少文档文件：$relativePath（当前工作目录：${Directory.current.path}）',
  );
  return file;
}

void main() {
  late final String specDoc;
  late final String agentDoc;
  final byDomain = catalogByDomain();
  final total = kToolCatalog.length;

  setUpAll(() {
    specDoc = _readRepoFile('docs/spec/mcp-tools.md').readAsStringSync();
    agentDoc = _readRepoFile('docs/agents/mcp.md').readAsStringSync();
  });

  group('MCP docs consistency', () {
    test(
      'total business tool count matches catalog and has no stale totals',
      () {
        expect(
          specDoc,
          contains('$total 个'),
          reason: 'docs/spec/mcp-tools.md 应记录当前业务工具总数 $total 个',
        );
        expect(
          agentDoc,
          contains('$total 个'),
          reason: 'docs/agents/mcp.md 应记录当前业务工具总数 $total 个',
        );

        for (final stale in _staleToolTotals) {
          if (stale == total) continue;
          final countPattern = RegExp('(?<!\\d)$stale\\s*个(?:(?:业务|容器管理)?工具|)');
          final jsonTotalPattern = RegExp('"totalTools"\\s*:\\s*$stale(?!\\d)');
          expect(
            countPattern.hasMatch(specDoc),
            isFalse,
            reason: 'docs/spec/mcp-tools.md 残留过时总数：$stale 个',
          );
          expect(
            countPattern.hasMatch(agentDoc),
            isFalse,
            reason: 'docs/agents/mcp.md 残留过时总数：$stale 个',
          );
          expect(
            jsonTotalPattern.hasMatch(specDoc),
            isFalse,
            reason: 'docs/spec/mcp-tools.md 残留过时 totalTools: $stale',
          );
          expect(
            jsonTotalPattern.hasMatch(agentDoc),
            isFalse,
            reason: 'docs/agents/mcp.md 残留过时 totalTools: $stale',
          );
        }
      },
    );

    test('per-domain counts match catalog in spec and agent guide', () {
      for (final entry in byDomain.entries) {
        final domain = entry.key;
        final count = entry.value.length;

        final summaryRow = RegExp(
          '^\\|\\s*$domain\\s*\\|\\s*$count\\s*\\|',
          multiLine: true,
        );
        expect(
          summaryRow.hasMatch(specDoc),
          isTrue,
          reason: 'docs/spec/mcp-tools.md 汇总表缺少 $domain | $count',
        );

        final heading = RegExp(
          '^###\\s+$domain[（(]$count[）)]\\s*\$',
          multiLine: true,
        );
        expect(
          heading.hasMatch(specDoc),
          isTrue,
          reason: 'docs/spec/mcp-tools.md 缺少分域标题 ### $domain（$count）',
        );

        expect(
          agentDoc,
          contains('$domain($count)'),
          reason: 'docs/agents/mcp.md 缺少分域计数 $domain($count)',
        );
      }
    });

    test(
      'spec tool tables match registered business tools without phantoms',
      () {
        final firstColPattern = RegExp(
          '^\\|\\s*`([a-z][a-z0-9_]+)`\\s*\\|\\s*`(true|false)`\\s*\\|\\s*`(true|false)`\\s*\\|',
          multiLine: true,
        );
        final anyFirstColIdPattern = RegExp(
          '^\\|\\s*`([a-z][a-z0-9_]+)`\\s*\\|',
          multiLine: true,
        );

        final seenBusiness = <String>{};
        final duplicates = <String>[];
        final annotatedRows = <String, ({bool readOnly, bool destructive})>{};

        for (final match in anyFirstColIdPattern.allMatches(specDoc)) {
          final name = match.group(1)!;
          if (_entryTools.contains(name)) continue;
          if (!seenBusiness.add(name)) {
            duplicates.add(name);
          }
        }

        for (final match in firstColPattern.allMatches(specDoc)) {
          final name = match.group(1)!;
          if (_entryTools.contains(name)) continue;
          annotatedRows[name] = (
            readOnly: match.group(2) == 'true',
            destructive: match.group(3) == 'true',
          );
        }

        final registeredNames = <String>{
          for (final entry in kToolCatalog) entry.name,
        };

        expect(duplicates, isEmpty, reason: 'docs/spec/mcp-tools.md 存在重复工具行');

        final missing = registeredNames.difference(seenBusiness).toList()
          ..sort();
        expect(
          missing,
          isEmpty,
          reason: 'docs/spec/mcp-tools.md 缺少已注册业务工具：$missing',
        );

        final phantom = seenBusiness.difference(registeredNames).toList()
          ..sort();
        expect(
          phantom,
          isEmpty,
          reason: 'docs/spec/mcp-tools.md 包含未注册的幽灵工具：$phantom',
        );

        for (final entry in kToolCatalog) {
          final row = annotatedRows[entry.name];
          expect(
            row,
            isNotNull,
            reason: '${entry.name} 缺少标准 readOnly/destructive 表格列',
          );
          expect(
            row!.readOnly,
            entry.annotations.readOnlyHint,
            reason: '${entry.name} 的 readOnlyHint 与文档不一致',
          );
          expect(
            row.destructive,
            entry.annotations.destructiveHint,
            reason: '${entry.name} 的 destructiveHint 与文档不一致',
          );
        }
      },
    );

    test(
      'spec documents required entry, discovery, security, and cleanup tokens',
      () {
        for (final token in const <String>[
          'gcm_query',
          'Origin',
          '403',
          'mcp-endpoint.json',
          'prepareApproval',
          'mode=deep',
        ]) {
          expect(
            specDoc,
            contains(token),
            reason: 'docs/spec/mcp-tools.md 缺少关键契约说明：$token',
          );
        }
      },
    );

    test('agent guide does not advise running raw docker compose config', () {
      final rawComposeConfig = RegExp(
        r'docker\s+compose\s+config',
        caseSensitive: false,
      );
      expect(
        rawComposeConfig.hasMatch(agentDoc),
        isFalse,
        reason: 'docs/agents/mcp.md 不应建议直接运行裸 docker compose config，应引导使用 compose_config',
      );
    });
  });
}
