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
import '../../services/registry_service.dart';
import '../../services/system_service.dart';
import '../catalog_revision.dart';
import '../tool_catalog.dart';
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
  registerSystemTools(registry, systemService);
  registerContainerTools(registry, containerService);
  final image = imageService;
  if (image != null) registerImageTools(registry, image);
  final mount = mountService;
  if (mount != null) registerMountTools(registry, mount);
  final network = networkService;
  if (network != null) registerNetworkTools(registry, network);
  final compose = composeService;
  if (compose != null) registerComposeTools(registry, compose);
  final project = projectService;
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

const _readOnly = ToolAnnotations(
  readOnlyHint: true,
  destructiveHint: false,
  idempotentHint: true,
  openWorldHint: false,
);

/// gcm_help tool 模式的定义查找面（kToolCatalog 的按名索引视图）。
final GcmToolRegistry _helpToolRegistry = GcmToolRegistry();

/// Registers the two slim entry tools on [server].
void registerCatalogTools(
  McpServer server,
  ToolCallbackRegistry businessTools,
) {
  server.registerTool(
    'gcm_help',
    title: 'List GCM Tools',
    description:
        '列出本应用提供的全部容器管理工具（按域分组，含参数要点与风险注解）。'
        '先用本工具找到目标工具名与参数，再通过 gcm_call 调用。'
        '三种模式：不带参数返回总目录；domain 过滤单个域'
        '（system/container/image/mount/network/compose/project/registry/kubernetes）；'
        'tool 返回单个工具的完整定义（inputSchema/outputSchema/注解/meta）。'
        'domain 与 tool 互斥，不能同时传入。'
        '响应带 catalogRevision（注册表内容哈希，目录不变则不变）。',
    inputSchema: JsonObject(
      properties: <String, JsonSchema>{
        'domain': const JsonString(
          description:
              '只返回该域的工具（与 tool 互斥）；合法域：system/container/'
              'image/mount/network/compose/project/registry/kubernetes。'
              '不带 enum 约束——未知域由 handler 返回中文结构化错误'
              '（issue #35），不走协议层英文 -32602。',
        ),
        'tool': const JsonString(
          description:
              '只返回该工具的完整定义（inputSchema/outputSchema/注解/meta）；'
              '与 domain 互斥',
        ),
      },
      additionalProperties: false,
    ),
    annotations: _readOnly,
    callback: (args, extra) async {
      final domain = args['domain'] as String?;
      final tool = args['tool'] as String?;
      // issue #30：三种模式的响应都带 catalogRevision（注册表内容规范化
      // 哈希），客户端可据此判断已发现的目录是否过期。
      final revision = catalogRevision();
      // domain 与 tool 互斥：同传是调用方歧义，明确拒绝而非默默选一个。
      if (domain != null && tool != null) {
        return _catalogError(
          GcmErrorCode.invalidArgument,
          'gcm_help 的 domain 与 tool 参数互斥，不能同时传入。',
          hint:
              '二选一：domain 过滤单个域、tool 查看单个工具完整定义；'
              '都不传则返回总目录。',
        );
      }
      // issue #35（总审查 P2 修复）：未知 domain 不能再靠 schema enum 走
      // SDK 英文 -32602——handler 级给出中文结构化错误与合法域清单。
      const knownDomains = [
        'system',
        'container',
        'image',
        'mount',
        'network',
        'compose',
        'project',
        'registry',
        'kubernetes',
      ];
      if (domain != null && !knownDomains.contains(domain)) {
        return _catalogError(
          GcmErrorCode.invalidArgument,
          '未知域：$domain',
          hint: '合法域：${knownDomains.join(', ')}。也可调用 gcm_help（不带参数）查看总目录。',
        );
      }
      // tool 模式：返回单个工具的完整定义。定义取自主注册表的按名索引
      // 视图（GcmToolRegistry → kToolCatalog，元数据单一事实来源）——
      // 帮助是定义性文档，与当前进程是否接线该域无关；default/domain
      // 目录仍只列已接线工具。
      if (tool != null) {
        final definition = tool.isEmpty ? null : _helpToolRegistry.lookup(tool);
        if (definition == null) {
          return _catalogError(
            GcmErrorCode.notFound,
            '未知工具：$tool',
            hint:
                '已登记工具（共 ${kToolCatalog.length} 个）：'
                '${kToolCatalog.map((e) => e.name).join(', ')}。'
                '也可调用 gcm_help（不带参数）查看按域分组的总目录。',
          );
        }
        final detail = <String, Object?>{
          'mode': 'tool',
          'catalogRevision': revision,
          'tool': definition.toJson(),
        };
        return CallToolResult(
          content: [
            TextContent(
              text:
                  '${definition.name}（${definition.domain} 域）：${definition.title}。'
                  '完整 inputSchema/outputSchema/注解见 structuredContent。'
                  '调用方式：gcm_call({tool: "${definition.name}", arguments: {...}})。',
            ),
          ],
          structuredContent: detail,
        );
      }
      // 目录成员来自 ToolCallbackRegistry 的注册快照（只含实际接线的
      // 工具）；渲染数据仍取自主注册表条目，元数据单一事实来源不变。
      final grouped = <String, List<ToolCatalogEntry>>{};
      for (final name in businessTools.tools.keys) {
        final entry = catalogEntryByName(name);
        // registerCatalogTool 对未知名直接抛错，这里不可能为空。
        if (entry == null) continue;
        grouped
            .putIfAbsent(entry.domain, () => <ToolCatalogEntry>[])
            .add(entry);
      }
      final domains = <String, Object?>{};
      var total = 0;
      for (final entry in grouped.entries) {
        if (domain != null && entry.key != domain) continue;
        domains[entry.key] = entry.value
            .map((t) => t.toJson())
            .toList(growable: false);
        total += entry.value.length;
      }
      final result = <String, Object?>{
        'catalogRevision': revision,
        'usage':
            '调用方式：gcm_call({tool: "<工具名>", arguments: {...}})。'
            'destructiveHint=true 的工具请先与用户确认。',
        'totalTools': total,
        'domains': domains,
      };
      // issue #31：structuredContent 保留完整目录，文本通道降级为一行摘要，
      // 不再内嵌整份 JSON。
      final domainCounts = domains.entries
          .map((e) => '${e.key}(${(e.value as List).length})')
          .join('、');
      final summary = domains.isEmpty
          ? '共 0 个工具'
          : '共 $total 个工具（${domains.length} 个域）：$domainCounts';
      return CallToolResult(
        content: [
          TextContent(
            text: 'GCM 工具目录：$summary。调用方式：gcm_call({tool, arguments})。',
          ),
        ],
        structuredContent: result,
      );
    },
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
    callback: (args, extra) async {
      final tool = args['tool'] as String?;
      if (tool == null || tool.isEmpty) {
        return _catalogError(
          GcmErrorCode.invalidArgument,
          'gcm_call requires a non-empty "tool" argument.',
          hint: '先调用 gcm_help 查看可用工具名。',
        );
      }
      final definition = businessTools.tools[tool];
      if (definition == null) {
        return _catalogError(
          GcmErrorCode.notFound,
          '未知工具：$tool',
          hint: '先调用 gcm_help 查看可用工具名。',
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
          'gcm_call 的 arguments 必须是对象。',
        );
      }
      // ADR-0002 分发前校验：用注册快照里的 inputSchema（即注册表条目
      // 声明的 schema）+ mcp_dart 内建校验器（JsonSchemaValidation，
      // draft 2020-12）校验业务参数；失败时 handler 不得执行。业务特有
      // 限制（非空命令、绝对路径、project/path 选择规则）仍由 handler
      // 内紧邻的业务校验负责。
      final inputSchema = definition.inputSchema;
      if (inputSchema != null) {
        try {
          inputSchema.validate(toolArgs);
        } on JsonSchemaValidationException catch (error) {
          final where = error.path.isEmpty
              ? ''
              : '（字段 ${error.path.join('/')}）';
          return _catalogError(
            GcmErrorCode.invalidArgument,
            '工具 $tool 的参数未通过 schema 校验$where：${error.message}',
            hint: '先调用 gcm_help 查看 $tool 的参数定义后修正调用。',
          );
        }
      }
      // extra 原样透传（issue #32 长任务核对）：长任务工具会消费
      // RequestHandlerExtra——image_pull / project_build / project_test /
      // project_publish / project_restore / registry_start 读
      // extra.signal（取消）与 extra.sendProgress（依赖
      // extra.meta['progressToken']）。原样透传保证 gcm_call 请求上的
      // cancelled 通知与 _meta.progressToken 直接作用于业务工具。核对
      // 结论与已知限制见 test/mcp/long_task_semantics_test.dart 的文件
      // 头注释。
      return definition.callback(toolArgs, extra);
    },
  );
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
