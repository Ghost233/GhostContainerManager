/// Slim MCP surface: `gcm_help` + `gcm_call`（精简注册模式）。
///
/// 2026-10-26 用户拍板：35 个业务工具不再逐个注册到 tools/list（工具
/// 列表太长），改为只暴露两个入口工具——`gcm_help` 返回按域分组的工具
/// 目录（名称/描述/参数要点/风险注解），`gcm_call` 按名分发到业务工具的
/// 原有 callback。业务工具的实现与测试不变，只是注册目标从 McpServer
/// 换成 [ToolCallbackRegistry]。
///
/// issue #29 / ADR-0001：工具目录的单一事实来源是
/// lib/mcp/tool_catalog.dart 的声明式注册表；ADR-0002：`gcm_call` 在调
/// handler 前用 mcp_dart 内建校验器（JsonSchemaValidation）按注册表
/// inputSchema 校验业务参数，失败返回 INVALID_ARGUMENT 且 handler
/// 不执行。
library;

import 'dart:convert';

import 'package:mcp_dart/mcp_dart.dart';

import '../../services/compose_service.dart';
import '../../services/container_service.dart';
import '../../services/errors.dart';
import '../../services/image_service.dart';
import '../../services/kubernetes_service.dart';
import '../../services/mount_service.dart';
import '../../services/network_service.dart';
import '../../services/project_service.dart';
import '../../services/prune_guard.dart';
import '../../services/registry_service.dart';
import '../../services/system_service.dart';
import '../catalog_revision.dart';
import '../tool_catalog.dart';
import '../tool_example.dart';
import '../tool_registrar.dart';
import '../tool_registry.dart';
import 'compose_tools.dart';
import 'container_tools.dart';
import 'image_tools.dart';
import 'kubernetes_tools.dart';
import 'mount_tools.dart';
import 'network_tools.dart';
import 'project_tools.dart';
import 'registry_tools.dart';
import 'system_tools.dart';

/// Builds the name → callback dispatch table for all business tools whose
/// backing service is available. Mirrors the conditional registration in
/// `GcmMcpServer.buildServer` (null service = domain not wired).
ToolCallbackRegistry buildBusinessToolRegistry({
  required SystemService systemService,
  required ContainerService containerService,
  ImageService? imageService,
  MountService? mountService,
  NetworkService? networkService,
  ComposeService? composeService,
  ProjectService? projectService,
  RegistryService? registryService,
  KubernetesService? kubernetesService,
}) {
  final registry = ToolCallbackRegistry();
  final project = projectService;
  final readProtection = project == null
      ? null
      : buildFailClosedProtectionReader(
          containerService: () => containerService,
          projectService: () => project,
          kubernetesService: () => kubernetesService,
        );
  final readProtectedContainerIds = project == null
      ? null
      : buildProtectedContainerIdsReader(() => project);
  final guardPrune = project == null
      ? null
      : buildSystemPruneGuard(
          containerService: () => containerService,
          imageService: () => imageService,
          mountService: () => mountService,
          networkService: () => networkService,
          readProtection: readProtection,
          readProtectedContainerIds: readProtectedContainerIds,
        );
  registerSystemTools(
    registry,
    systemService,
    containerService: containerService,
    composeService: composeService,
    guardPrune: guardPrune,
  );
  registerContainerTools(
    registry,
    containerService,
    readProtectedContainerIds: readProtectedContainerIds,
  );
  final image = imageService;
  if (image != null) {
    registerImageTools(registry, image, readProtection: readProtection);
  }
  final mount = mountService;
  if (mount != null) {
    registerMountTools(registry, mount, readProtection: readProtection);
  }
  final network = networkService;
  if (network != null) {
    registerNetworkTools(registry, network, readProtection: readProtection);
  }
  final compose = composeService;
  if (compose != null) registerComposeTools(registry, compose);
  if (project != null) {
    registerProjectTools(registry, project, kubernetes: kubernetesService);
  }
  final registrySvc = registryService;
  if (registrySvc != null) registerRegistryTools(registry, registrySvc);
  if (kubernetesService != null) {
    registerKubernetesTools(registry, kubernetesService);
  }
  return registry;
}

/// gcm_help tool 模式的定义查找面（kToolCatalog 的按名索引视图）。
final GcmToolRegistry _helpToolRegistry = GcmToolRegistry();

/// Registers the slim entry tools (`gcm_help`, `gcm_query`, `gcm_call`) on [server].
void registerCatalogTools(
  McpServer server,
  ToolCallbackRegistry businessTools,
) {
  server.registerTool(
    'gcm_help',
    title: 'List GCM Tools',
    description:
        '列出本应用提供的全部容器管理工具（按域分组，含必填参数与风险注解）。'
        '先用本工具找到目标工具名与参数，再通过 gcm_query（只读工具）或 gcm_call 调用。'
        '支持模式：不带参数返回总目录；domain 过滤单个域；query 按关键字搜索工具；'
        'tool 返回单个工具完整定义；tools 批量返回最多 10 个工具完整定义。'
        '响应带 catalogRevision（注册表内容哈希，目录不变则不变）。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'domain': const JsonString(
          description:
              '只返回该域的工具（与 tool/tools 互斥）；合法域：system/container/'
              'image/mount/network/compose/project/registry/kubernetes。',
        ),
        'tool': const JsonString(
          description:
              '只返回该工具的完整定义（inputSchema/outputSchema/注解/meta/example）；'
              '与 domain/tools/query 互斥',
        ),
        'tools': const JsonArray(
          description: '批量返回最多 10 个工具的完整定义；与 domain/tool/query 互斥',
          items: JsonString(minLength: 1),
          minItems: 1,
          maxItems: 10,
        ),
        'query': const JsonString(
          description:
              '按子串过滤工具（匹配 name/title/domain/description，不区分大小写）；'
              '可与 domain 组合，与 tool/tools 互斥',
        ),
      },
      additionalProperties: false,
    ),
    annotations: const ToolAnnotations(
      title: 'List GCM Tools',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: false,
    ),
    callback: (args, extra) async {
      final domain = args['domain'] as String?;
      final tool = args['tool'] as String?;
      final rawTools = args['tools'] as List?;
      final toolsList = rawTools?.cast<String>();
      final query = args['query'] as String?;
      final revision = catalogRevision();

      if (tool != null &&
          (domain != null || toolsList != null || query != null)) {
        return _catalogError(
          GcmErrorCode.invalidArgument,
          'gcm_help 的 tool 参数与 domain/tools/query 互斥，不能同时传入。',
          hint: '查看单个工具请只传 tool；按域或关键字过滤请传 domain/query；批量查看请只传 tools。',
        );
      }
      if (toolsList != null && (domain != null || query != null)) {
        return _catalogError(
          GcmErrorCode.invalidArgument,
          'gcm_help 的 tools 参数与 domain/tool/query 互斥，不能同时传入。',
          hint: '批量查看最多 10 个工具请只传 tools 数组。',
        );
      }
      if (toolsList != null && (toolsList.isEmpty || toolsList.length > 10)) {
        return _catalogError(
          GcmErrorCode.invalidArgument,
          'gcm_help 的 tools 参数必须包含 1 到 10 个工具名。',
          hint: '请传入 1 至 10 个工具名，或使用 domain/query 过滤目录。',
        );
      }

      final knownDomains = kToolCatalog
          .map((e) => e.domain)
          .toSet()
          .toList(growable: false);
      if (domain != null && !knownDomains.contains(domain)) {
        return _catalogError(
          GcmErrorCode.invalidArgument,
          '未知域：$domain',
          hint: '合法域：${knownDomains.join(', ')}。也可调用 gcm_help（不带参数）查看总目录。',
        );
      }

      if (tool != null) {
        final definition =
            tool.isEmpty || !businessTools.tools.containsKey(tool)
            ? null
            : _helpToolRegistry.lookup(tool);
        if (definition == null) {
          return _catalogError(
            GcmErrorCode.notFound,
            '未知工具：$tool',
            hint: _unknownToolHint(
              tool,
              businessTools.tools.keys,
              includeAll: true,
            ),
          );
        }
        final detail = <String, Object?>{
          'mode': 'tool',
          'catalogRevision': revision,
          'tool': definition.toJson(),
        };
        final entryPoint = definition.annotations.readOnlyHint
            ? 'gcm_query'
            : 'gcm_call';
        final summary =
            '${definition.name}（${definition.domain} 域）：${definition.title}。'
            '调用方式：$entryPoint({tool: "${definition.name}", arguments: {...}})。';
        return CallToolResult(
          content: [TextContent(text: '$summary\n${jsonEncode(detail)}')],
          structuredContent: detail,
        );
      }

      if (toolsList != null) {
        final definitions = <Map<String, Object?>>[];
        for (final name in toolsList) {
          final definition =
              name.isEmpty || !businessTools.tools.containsKey(name)
              ? null
              : _helpToolRegistry.lookup(name);
          if (definition == null) {
            return _catalogError(
              GcmErrorCode.notFound,
              '未知工具：$name',
              hint: _unknownToolHint(
                name,
                businessTools.tools.keys,
                includeAll: true,
              ),
            );
          }
          definitions.add(definition.toJson());
        }
        final detail = <String, Object?>{
          'mode': 'tools',
          'catalogRevision': revision,
          'tools': definitions,
        };
        final summary =
            '已返回 ${definitions.length} 个工具的完整定义：${toolsList.join(', ')}。';
        return CallToolResult(
          content: [TextContent(text: '$summary\n${jsonEncode(detail)}')],
          structuredContent: detail,
        );
      }

      final normalizedQuery = query?.trim().toLowerCase();
      final hasQuery = normalizedQuery != null && normalizedQuery.isNotEmpty;
      final grouped = <String, List<ToolCatalogEntry>>{};
      for (final name in businessTools.tools.keys) {
        final entry = catalogEntryByName(name);
        if (entry == null) continue;
        if (domain != null && entry.domain != domain) continue;
        if (hasQuery && !_matchesQuery(entry, normalizedQuery)) continue;
        grouped
            .putIfAbsent(entry.domain, () => <ToolCatalogEntry>[])
            .add(entry);
      }
      final domains = <String, Object?>{};
      var total = 0;
      for (final entry in grouped.entries) {
        domains[entry.key] = entry.value
            .map((t) => t.toJson())
            .toList(growable: false);
        total += entry.value.length;
      }
      final result = <String, Object?>{
        'catalogRevision': revision,
        'query': ?query,
        'usage':
            '只读工具可用 gcm_query({tool: "<工具名>", arguments: {...}}) 调用；'
            '写/变更工具请用 gcm_call({tool: "<工具名>", arguments: {...}})。'
            'destructiveHint=true 的工具请先与用户确认。',
        'totalTools': total,
        'domains': domains,
      };
      final domainCounts = domains.entries
          .map((e) => '${e.key}(${(e.value as List).length})')
          .join('、');
      final summary = domains.isEmpty
          ? '共 0 个工具'
          : '共 $total 个工具（${domains.length} 个域）：$domainCounts';
      final text =
          'GCM 工具目录：$summary。调用方式：gcm_query / gcm_call({tool, arguments})。';
      return CallToolResult(
        content: [TextContent(text: '$text\n${jsonEncode(result)}')],
        structuredContent: result,
      );
    },
  );

  server.registerTool(
    'gcm_query',
    title: 'Query GCM Read-Only Tool',
    description:
        '按名调用一个只读业务工具（readOnlyHint=true；工具名与参数见 gcm_help 输出）。'
        '若目标工具非只读，服务端将拒绝并提示改用 gcm_call。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'tool': const JsonString(description: '只读业务工具名，见 gcm_help'),
        'arguments': const JsonObject(description: '该工具的参数对象'),
      },
      required: ['tool'],
      additionalProperties: false,
    ),
    annotations: const ToolAnnotations(
      title: 'Query GCM Read-Only Tool',
      readOnlyHint: true,
      destructiveHint: false,
      idempotentHint: true,
      openWorldHint: true,
    ),
    callback: (args, extra) =>
        _dispatchToolCall(businessTools, args, extra, readOnlyOnly: true),
  );

  server.registerTool(
    'gcm_call',
    title: 'Call GCM Tool',
    description:
        '按名调用一个业务工具（工具名与参数见 gcm_help 输出）。'
        '参数 tool 为工具名（如 container_list），arguments 为该工具的参数对象。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'tool': const JsonString(description: '业务工具名，见 gcm_help'),
        'arguments': const JsonObject(description: '该工具的参数对象'),
      },
      required: ['tool'],
      additionalProperties: false,
    ),
    annotations: const ToolAnnotations(
      title: 'Call GCM Tool',
      readOnlyHint: false,
      // issue #35（总审查 P0 修复）：gcm_call 可分发到删除类工具，外层
      // 注解必须保守为 destructive，由测试钉住防再次回退。
      destructiveHint: true,
      idempotentHint: false,
      openWorldHint: true,
    ),
    callback: (args, extra) =>
        _dispatchToolCall(businessTools, args, extra, readOnlyOnly: false),
  );
}

bool _matchesQuery(ToolCatalogEntry entry, String lowerQuery) {
  return entry.name.toLowerCase().contains(lowerQuery) ||
      entry.title.toLowerCase().contains(lowerQuery) ||
      entry.domain.toLowerCase().contains(lowerQuery) ||
      entry.description.toLowerCase().contains(lowerQuery);
}

Future<CallToolResult> _dispatchToolCall(
  ToolCallbackRegistry businessTools,
  Map<String, dynamic> args,
  RequestHandlerExtra extra, {
  required bool readOnlyOnly,
}) async {
  final entryName = readOnlyOnly ? 'gcm_query' : 'gcm_call';
  final tool = args['tool'] as String?;
  if (tool == null || tool.isEmpty) {
    return _catalogError(
      GcmErrorCode.invalidArgument,
      '$entryName requires a non-empty "tool" argument.',
      hint: '先调用 gcm_help 查看可用工具名。',
    );
  }
  final definition = businessTools.tools[tool];
  if (definition == null) {
    return _catalogError(
      GcmErrorCode.notFound,
      '未知工具：$tool',
      hint: _unknownToolHint(tool, businessTools.tools.keys),
    );
  }
  if (readOnlyOnly && definition.annotations?.readOnlyHint != true) {
    return _catalogError(
      GcmErrorCode.invalidArgument,
      '工具 $tool 不是只读工具（readOnlyHint != true），不能通过 gcm_query 调用。',
      hint: '请改用 gcm_call({tool: "$tool", arguments: ...}) 调用非只读工具。',
    );
  }
  final rawArgs = args['arguments'];
  final toolArgs = switch (rawArgs) {
    null => <String, dynamic>{},
    Map() => Map<String, dynamic>.from(rawArgs),
    _ => null,
  };
  if (toolArgs == null) {
    return _catalogError(
      GcmErrorCode.invalidArgument,
      '$entryName 的 arguments 必须是对象。',
    );
  }
  if (readOnlyOnly &&
      tool == 'kubernetes_resource_get' &&
      toolArgs['includeSecretData'] == true) {
    return _catalogError(
      GcmErrorCode.invalidArgument,
      '不能通过 gcm_query 读取 Secret 明文数据（includeSecretData=true）。',
      hint:
          '请改用 gcm_call({tool: "kubernetes_resource_get", arguments: ...})；'
          '若仅需查看脱敏后的 Secret 元数据，请省略 includeSecretData 或设为 false。',
    );
  }
  final inputSchema = definition.inputSchema;
  if (inputSchema != null) {
    try {
      inputSchema.validate(toolArgs);
    } on JsonSchemaValidationException catch (error) {
      final where = error.path.isEmpty ? '' : '（字段 ${error.path.join('/')}）';
      final reason =
          error.message == 'Boolean schema is false' && error.path.isNotEmpty
          ? '未知字段 ${error.path.join('/')}'
          : error.message;
      return _catalogError(
        GcmErrorCode.invalidArgument,
        '工具 $tool 的参数未通过 schema 校验$where：$reason',
        hint: _validationHint(tool, inputSchema),
      );
    }
  }
  final Map<String, dynamic> normalizedArgs;
  try {
    normalizedArgs = _normalizeWholeNumberDoublesMap(toolArgs);
  } on _IntegerRangeException catch (error) {
    return _catalogError(
      GcmErrorCode.invalidArgument,
      '工具 $tool 的整数参数超出 64 位有符号整数范围：${error.value}',
    );
  }
  return definition.callback(normalizedArgs, extra);
}

const double _minInt64AsDouble = -9223372036854775808.0;
const double _maxInt64ExclusiveAsDouble = 9223372036854775808.0;

class _IntegerRangeException implements Exception {
  const _IntegerRangeException(this.value);
  final double value;
}

Map<String, dynamic> _normalizeWholeNumberDoublesMap(
  Map<String, dynamic> map,
) => <String, dynamic>{
  for (final entry in map.entries)
    entry.key: _normalizeWholeNumberDoubles(entry.value),
};

Object? _normalizeWholeNumberDoubles(Object? value) {
  if (value is double) {
    if (value.isFinite && value == value.truncateToDouble()) {
      if (value >= _minInt64AsDouble && value < _maxInt64ExclusiveAsDouble) {
        return value.toInt();
      }
      throw _IntegerRangeException(value);
    }
    return value;
  }
  if (value is Map) {
    return <String, dynamic>{
      for (final entry in value.entries)
        '${entry.key}': _normalizeWholeNumberDoubles(entry.value),
    };
  }
  if (value is List) {
    return value.map(_normalizeWholeNumberDoubles).toList();
  }
  return value;
}

String _validationHint(String tool, JsonObject inputSchema) {
  final required = inputSchema.required ?? const <String>[];
  final allowed =
      inputSchema.properties?.keys.toList(growable: false) ?? const <String>[];
  final example = exampleForSchema(inputSchema);
  return 'required: ${jsonEncode(required)}; '
      'allowed: ${jsonEncode(allowed)}; '
      'example: ${jsonEncode(example)}。'
      '也可调用 gcm_help({tool: "$tool"}) 查看完整 schema。';
}

String _unknownToolHint(
  String query,
  Iterable<String> availableTools, {
  bool includeAll = false,
}) {
  final suggestions = _suggestToolNames(query, availableTools);
  final parts = <String>[];
  if (suggestions.isNotEmpty) {
    parts.add('相近工具：${suggestions.join(', ')}。');
  }
  if (includeAll) {
    final all = availableTools.toList(growable: false);
    parts.add('已登记工具（共 ${all.length} 个）：${all.join(', ')}。');
  }
  parts.add('也可调用 gcm_help（不带参数或传 query）查看可用工具。');
  return parts.join('');
}

List<String> _suggestToolNames(String query, Iterable<String> candidates) {
  final trimmed = query.trim().toLowerCase();
  if (trimmed.isEmpty) return const <String>[];
  final scored = <({String name, int score})>[];
  for (final name in candidates) {
    final lower = name.toLowerCase();
    final distance = _levenshtein(trimmed, lower);
    final containsBonus = lower.contains(trimmed) || trimmed.contains(lower)
        ? -4
        : 0;
    scored.add((name: name, score: distance + containsBonus));
  }
  scored.sort((a, b) {
    final cmp = a.score.compareTo(b.score);
    return cmp != 0 ? cmp : a.name.compareTo(b.name);
  });
  return scored.take(3).map((e) => e.name).toList(growable: false);
}

int _levenshtein(String a, String b) {
  if (a == b) return 0;
  if (a.isEmpty) return b.length;
  if (b.isEmpty) return a.length;
  var prev = List<int>.generate(b.length + 1, (i) => i);
  var curr = List<int>.filled(b.length + 1, 0);
  for (var i = 0; i < a.length; i++) {
    curr[0] = i + 1;
    for (var j = 0; j < b.length; j++) {
      final cost = a.codeUnitAt(i) == b.codeUnitAt(j) ? 0 : 1;
      final del = prev[j + 1] + 1;
      final ins = curr[j] + 1;
      final sub = prev[j] + cost;
      curr[j + 1] = del < ins
          ? (del < sub ? del : sub)
          : (ins < sub ? ins : sub);
    }
    final tmp = prev;
    prev = curr;
    curr = tmp;
  }
  return prev[b.length];
}

CallToolResult _catalogError(
  GcmErrorCode code,
  String message, {
  String? hint,
}) {
  final wire = GcmException(code, message, hint: hint).toWire();
  return CallToolResult(
    content: [TextContent(text: jsonEncode(wire))],
    isError: true,
    structuredContent: wire,
  );
}
