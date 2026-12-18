/// Real-environment MCP acceptance client (issue #33 / milestone #28 T5).
///
/// Talks to a running Ghost Container Manager app's in-app MCP server over
/// both transports:
///   - Streamable HTTP: direct POST to `http://127.0.0.1:PORT/mcp`
///   - stdio: spawns `DART lib/mcp/stdio_proxy.dart --port PORT` and
///     speaks newline-delimited JSON-RPC over its stdin/stdout.
///
/// Subcommands:
///   smoke        initialize handshake on both channels; asserts
///                serverInfo.version != "0.0.0" and non-empty, protocolVersion
///                present, tools/list == {gcm_help, gcm_query, gcm_call} exactly.
///   chain        gcm_call system_status -> project_list -> image_list on both
///                channels; prints real-data summaries.
///   concurrency  5 concurrent system_status calls per channel; asserts all
///                five results are identical.
///   pagination   walks image_list/container_list with a small limit; asserts
///                the walk is complete, stably ordered, non-overlapping and
///                totals match; cross-checks totals against `docker` CLI.
///   help-modes   exercises gcm_help default / domain / tool modes and prints
///                the outcome of each (evidence for docs).
///
/// Every subcommand prints structured `ACCEPT CHANNEL CHECK PASS|FAIL`
/// detail lines plus a final `RESULT SUBCOMMAND PASS|FAIL` line and
/// exits 0 on success, 1 on failure.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'mcp_client.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln(
      'usage: mcp_acceptance.dart <smoke|chain|concurrency|pagination|'
      'help-modes> [--port N] [--repo PATH] [--dart-exe PATH]',
    );
    exit(2);
  }
  final command = args[0];
  var port = 35731;
  var repo = Directory.current.path;
  var dartExe = Platform.resolvedExecutable;
  for (var i = 1; i < args.length; i++) {
    if (args[i] == '--port') {
      final raw = i + 1 < args.length ? args[++i] : null;
      final parsed = raw == null ? null : int.tryParse(raw);
      if (parsed == null || parsed < 1 || parsed > 65535) {
        stderr.writeln(
          'invalid --port value: ${raw ?? '<missing>'} (expected 1..65535)',
        );
        exit(2);
      }
      port = parsed;
    } else if (args[i] == '--repo' && i + 1 < args.length) {
      repo = args[++i];
    } else if (args[i] == '--dart-exe' && i + 1 < args.length) {
      dartExe = args[++i];
    }
  }

  final http = HttpChannel(port);
  final stdio = StdioChannel(port: port, repo: repo, dartExe: dartExe);
  var failures = 0;
  void check(String channel, String name, bool ok, String detail) {
    if (!ok) failures++;
    stdout.writeln('ACCEPT $channel $name ${ok ? 'PASS' : 'FAIL'} $detail');
  }

  try {
    switch (command) {
      case 'smoke':
        await _smoke(http, 'http', check);
        await _smoke(stdio, 'stdio', check);
      case 'chain':
        await _chain(http, 'http', check);
        await _chain(stdio, 'stdio', check);
      case 'concurrency':
        await _concurrency(http, 'http', check);
        await _concurrency(stdio, 'stdio', check);
      case 'pagination':
        await _pagination(http, 'http', check);
      case 'help-modes':
        await _helpModes(http, 'http', check);
      default:
        stderr.writeln('unknown subcommand: $command');
        exit(2);
    }
  } finally {
    try {
      await stdio.close();
    } on Object catch (error) {
      stderr.writeln('stdio close failed: $error');
    }
    try {
      await http.endSession();
    } on Object catch (error) {
      stderr.writeln('http endSession failed: $error');
    } finally {
      http.close(force: true);
    }
  }
  stdout.writeln(
    'RESULT $command ${failures == 0 ? 'PASS' : 'FAIL'} failures=$failures',
  );
  exit(failures == 0 ? 0 : 1);
}

// ---------------------------------------------------------------------------
// Subcommands
// ---------------------------------------------------------------------------

typedef Check = void Function(String channel, String name, bool ok, String d);

Future<void> _smoke(Channel channel, String label, Check check) async {
  final init = await channel.initialize();
  final serverInfo = (init['serverInfo'] as Map).cast<String, dynamic>();
  final version = serverInfo['version'] as String? ?? '';
  check(
    label,
    'serverInfo.version',
    version.isNotEmpty && version != '0.0.0',
    'version=$version name=${serverInfo['name']}',
  );
  final protocol = init['protocolVersion'] as String?;
  check(
    label,
    'protocolVersion',
    protocol != null && protocol.isNotEmpty,
    'protocolVersion=$protocol',
  );
  final instructions = init['instructions'] as String?;
  check(
    label,
    'instructions',
    instructions != null && instructions.isNotEmpty,
    'instructions=${instructions?.length ?? 0} chars',
  );
  final list = await channel.request('tools/list');
  final tools = (list['tools'] as List)
      .map((t) => (t as Map)['name'] as String)
      .toSet();
  final sorted = tools.toList()..sort();
  check(
    label,
    'tools/list',
    tools.length == 3 &&
        tools.containsAll(<String>{'gcm_help', 'gcm_query', 'gcm_call'}),
    'tools=$sorted',
  );
}

Future<void> _chain(Channel channel, String label, Check check) async {
  await channel.initialize();

  final status = await channel.callStructured('system_status', const {});
  check(
    label,
    'system_status',
    status['status'] == 'running',
    'status=${status['status']} apiServerVersion='
        '${status['apiServerVersion']} cliVersion=${status['cliVersion']} '
        'versionSupported=${status['versionSupported']}',
  );

  final projects = await channel.callStructured('project_list', const {});
  final projectList = (projects['projects'] as List?) ?? const [];
  check(
    label,
    'project_list',
    projects.containsKey('projects'),
    'projects=${projectList.length}',
  );

  // Full image list via pagination (default limit is 50; walk all pages).
  var offset = 0;
  var total = -1;
  var collected = 0;
  var pages = 0;
  while (true) {
    final page = await channel.callStructured('image_list', <String, dynamic>{
      'limit': 50,
      'offset': offset,
    });
    final images = (page['images'] as List?) ?? const [];
    total = page['total'] as int? ?? -1;
    collected += images.length;
    pages++;
    if (page['hasMore'] != true) break;
    offset = page['nextOffset'] as int? ?? (offset + images.length);
  }
  check(
    label,
    'image_list',
    total >= 0 && collected == total,
    'total=$total collected=$collected pages=$pages',
  );
}

Future<void> _concurrency(Channel channel, String label, Check check) async {
  await channel.initialize();
  final results = await Future.wait(
    List.generate(5, (_) => channel.callStructured('system_status', const {})),
  );
  final canonical = results.map(jsonEncode).toSet();
  check(
    label,
    'concurrent-system_status-x5',
    results.length == 5 && canonical.length == 1,
    'distinct=${canonical.length} of 5; sample=${canonical.first}',
  );
}

Future<void> _pagination(Channel channel, String label, Check check) async {
  await channel.initialize();

  Future<Set<String>> walk(String tool, String listKey, String idKey) async {
    const limit = 7; // deliberately small to force many pages
    var offset = 0;
    var total = -1;
    final seen = <String>{};
    var pages = 0;
    var overlap = 0;
    var orderViolations = 0;
    String? previous;
    while (true) {
      final page = await channel.callStructured(tool, <String, dynamic>{
        'limit': limit,
        'offset': offset,
      });
      final items = (page[listKey] as List).cast<Map<String, dynamic>>();
      total = page['total'] as int;
      final returned = page['returned'] as int? ?? items.length;
      if (returned != items.length) {
        check(
          label,
          '$tool.returned-field',
          false,
          'page $pages: returned=$returned items=${items.length}',
        );
      }
      for (final item in items) {
        final id = item[idKey] as String;
        if (!seen.add(id)) overlap++;
        if (previous != null && id.compareTo(previous) < 0) {
          orderViolations++;
        }
        previous = id;
      }
      pages++;
      final hasMore = page['hasMore'] as bool;
      final nextOffset = page['nextOffset'];
      if (!hasMore) {
        check(
          label,
          '$tool.last-page',
          nextOffset == null,
          'last page hasMore=false nextOffset=$nextOffset',
        );
        break;
      }
      if (nextOffset is! int || nextOffset <= offset) {
        check(
          label,
          '$tool.nextOffset-progress',
          false,
          'page $pages offset=$offset nextOffset=$nextOffset',
        );
        break;
      }
      offset = nextOffset;
      if (pages > 100) {
        check(label, '$tool.walk-bounded', false, 'exceeded 100 pages');
        break;
      }
    }
    check(
      label,
      '$tool.walk',
      overlap == 0 && orderViolations == 0 && seen.length == total,
      'total=$total walked=${seen.length} pages=$pages '
          'overlap=$overlap orderViolations=$orderViolations (limit=$limit)',
    );
    return seen;
  }

  final mcpImages = await walk('image_list', 'images', 'reference');
  final mcpContainers = await walk('container_list', 'containers', 'name');

  // Cross-check the same Docker endpoint without brand-specific exclusions.
  final cliImages = await Process.run('docker', [
    'image',
    'ls',
    '--all',
    '--no-trunc',
    '--format',
    '{{json .}}',
  ]);
  final cliContainers = await Process.run('docker', [
    'container',
    'ls',
    '--all',
    '--format',
    '{{.Names}}',
  ]);
  if (cliImages.exitCode == 0 && cliContainers.exitCode == 0) {
    final rows = (cliImages.stdout as String)
        .trim()
        .split('\n')
        .where((s) => s.isNotEmpty)
        .map((s) => jsonDecode(s) as Map);
    final cliImageSet = <String>{
      for (final row in rows)
        if (row['Repository'] == '<none>' || row['Tag'] == '<none>')
          row['ID'] as String
        else
          '${row['Repository']}:${row['Tag']}',
    };
    final cliContainerSet = (cliContainers.stdout as String)
        .trim()
        .split('\n')
        .where((s) => s.isNotEmpty)
        .toSet();
    final missingImages = cliImageSet.difference(mcpImages);
    final extraImages = mcpImages.difference(cliImageSet);
    check(
      label,
      'cli-cross-check.images',
      missingImages.isEmpty && extraImages.isEmpty,
      'mcp=${mcpImages.length} cli=${cliImageSet.length} '
          'missingInMcp=${missingImages.length} '
          'extraInMcp=${extraImages.length}'
          '${extraImages.isEmpty ? '' : ' ${extraImages.toList()..sort()}'}',
    );
    final missingContainers = cliContainerSet.difference(mcpContainers);
    final extraContainers = mcpContainers.difference(cliContainerSet);
    check(
      label,
      'cli-cross-check.containers',
      missingContainers.isEmpty && extraContainers.isEmpty,
      'mcp=${mcpContainers.length} cli=${cliContainerSet.length} '
          'missingInMcp=$missingContainers extraInMcp=$extraContainers',
    );
  } else {
    check(
      label,
      'cli-cross-check',
      false,
      'docker CLI failed: ${cliImages.stderr} ${cliContainers.stderr}',
    );
  }
}

Future<void> _helpModes(Channel channel, String label, Check check) async {
  await channel.initialize();

  Future<Map<String, dynamic>> raw(Map<String, dynamic> arguments) async {
    try {
      return await channel.callHelp(arguments);
    } on StateError catch (error) {
      // 协议层错误（如 -32602 参数校验失败）也作为证据记录，不中断探测。
      return <String, dynamic>{'protocolError': error.message};
    }
  }

  // Mode 1: default (no args).
  final defaultResult = await raw(const {});
  final defaultRawStructured = defaultResult['protocolError'] == null
      ? defaultResult['structuredContent']
      : null;
  final defaultStructured = defaultRawStructured is Map
      ? defaultRawStructured.cast<String, dynamic>()
      : null;
  final defaultDomainsRaw = defaultStructured?['domains'];
  final domains = defaultDomainsRaw is Map
      ? defaultDomainsRaw.cast<String, dynamic>()
      : null;
  final defaultOk =
      defaultResult['protocolError'] == null &&
      defaultResult['isError'] != true &&
      domains != null &&
      domains.isNotEmpty;
  final domainKeys = domains == null
      ? const <String>[]
      : (domains.keys.toList()..sort());
  check(
    label,
    'help.default',
    defaultOk,
    defaultOk
        ? 'totalTools=${defaultStructured!['totalTools']} domains=$domainKeys'
        : 'isError=${defaultResult['isError']} '
              'protocolError=${defaultResult['protocolError']} body='
              '${jsonEncode(defaultResult['structuredContent'] ?? defaultResult['content'])}',
  );

  // Mode 2: domain filter.
  final domainResult = await raw(const <String, dynamic>{
    'domain': 'container',
  });
  final domainRawStructured = domainResult['protocolError'] == null
      ? domainResult['structuredContent']
      : null;
  final domainStructured = domainRawStructured is Map
      ? domainRawStructured.cast<String, dynamic>()
      : null;
  final containerDomainsRaw = domainStructured?['domains'];
  final containerDomains = containerDomainsRaw is Map
      ? containerDomainsRaw.cast<String, dynamic>()
      : null;
  final containerTools = containerDomains?['container'];
  final domainOk =
      domainResult['protocolError'] == null &&
      domainResult['isError'] != true &&
      containerDomains != null &&
      containerDomains.keys.toSet().length == 1 &&
      containerTools is List;
  check(
    label,
    'help.domain',
    domainOk,
    domainOk
        ? 'domains=${containerDomains.keys.toList()} '
              'tools=${containerTools.length}'
        : 'isError=${domainResult['isError']} '
              'protocolError=${domainResult['protocolError']} body='
              '${jsonEncode(domainResult['structuredContent'] ?? domainResult['content'])}',
  );

  // Mode 3: single-tool detail (issue #30 acceptance).
  final toolResult = await raw(const <String, dynamic>{
    'tool': 'container_create',
  });
  final toolStructured = toolResult['protocolError'] == null
      ? toolResult['structuredContent']
      : null;
  final toolDetail = toolStructured is Map ? toolStructured['tool'] : null;
  final toolOk =
      toolResult['protocolError'] == null &&
      toolResult['isError'] != true &&
      toolDetail is Map &&
      toolDetail['name'] == 'container_create';
  check(
    label,
    'help.tool-mode',
    toolOk,
    toolOk
        ? 'tool mode OK'
        : 'isError=${toolResult['isError']} '
              'protocolError=${toolResult['protocolError']} body='
              '${jsonEncode(toolStructured ?? toolResult['content'])}',
  );

  // catalogRevision presence (issue #30 acceptance).
  check(
    label,
    'help.catalogRevision',
    defaultStructured != null &&
        defaultStructured.containsKey('catalogRevision'),
    'catalogRevision=${defaultStructured?['catalogRevision']}',
  );

  // domain+tool 同传应拒绝（issue #30）。
  final bothResult = await raw(const <String, dynamic>{
    'domain': 'container',
    'tool': 'container_create',
  });
  check(
    label,
    'help.domain+tool-rejected',
    bothResult['isError'] == true || bothResult['protocolError'] != null,
    'isError=${bothResult['isError']} '
        'protocolError=${bothResult['protocolError']} '
        'error=${bothResult['error']}',
  );
}
