/// Shared catalog types, annotation builders, and pagination schemas for all
/// per-domain MCP tool catalogs (ADR-0001 / issue #29 / issue #31).
library;

import 'package:mcp_dart/mcp_dart.dart';

/// Default `tail` line count for container and compose log reads.
const int containerLogsDefaultTail = 100;

/// 单个业务工具的注册表条目（gcm_help 输出、gcm_call 分发与校验、
/// register*Tools 注册的共同来源）。
class ToolCatalogEntry {
  const ToolCatalogEntry({
    required this.name,
    required this.domain,
    required this.title,
    required this.description,
    required this.inputSchema,
    required this.outputSchema,
    required this.annotations,
    this.meta,
  });

  final String name;
  final String domain;
  final String title;
  final String description;

  /// 业务参数 schema；gcm_call 在调 handler 前用它做分发前校验
  /// （mcp_dart 内建 JsonSchemaValidation，draft 2020-12）。
  final JsonObject inputSchema;

  /// 结构化结果 schema（structuredContent 的对外契约）。
  final JsonObject outputSchema;

  /// 五字段注解（title + readOnly/destructive/idempotent/openWorld
  /// 四个 hint）；规格 §3 约定所有工具 openWorldHint=true。
  final ToolAnnotations annotations;

  /// 透传到 Tool.meta 的扩展元数据；当前所有工具均为 null。
  final Map<String, Object?>? meta;

  /// gcm_help 目录输出形状（精简模式下 schema 不进 tools/list，
  /// 目录条目承载名称/描述/必填参数/注解）。
  Map<String, Object?> toJson() => <String, Object?>{
    'name': name,
    'domain': domain,
    'title': title,
    'description': description,
    'required': inputSchema.required ?? const <String>[],
    'annotations': <String, Object?>{
      'readOnlyHint': annotations.readOnlyHint,
      'destructiveHint': annotations.destructiveHint,
      'idempotentHint': annotations.idempotentHint,
      'openWorldHint': annotations.openWorldHint,
    },
  };

  /// issue #30：gcm_help tool 模式的完整定义形状（完整 inputSchema /
  /// outputSchema / 五字段注解 / meta 全部序列化为 JSON），同时也是
  /// catalogRevision 哈希的输入形状——两处共用同一序列化，不会漂移。
  Map<String, Object?> toDetailJson() => <String, Object?>{
    'name': name,
    'domain': domain,
    'title': title,
    'description': description,
    'inputSchema': inputSchema.toJson(),
    'outputSchema': outputSchema.toJson(),
    'annotations': <String, Object?>{
      'title': annotations.title,
      'readOnlyHint': annotations.readOnlyHint,
      'destructiveHint': annotations.destructiveHint,
      'idempotentHint': annotations.idempotentHint,
      'openWorldHint': annotations.openWorldHint,
    },
    'meta': meta,
  };
}

/// Builds standard five-field MCP tool annotations (`openWorldHint: true`).
ToolAnnotations catalogAnnotations(
  String title, {
  bool readOnly = false,
  bool destructive = false,
  bool idempotent = false,
}) => ToolAnnotations(
  title: title,
  readOnlyHint: readOnly,
  destructiveHint: destructive,
  idempotentHint: idempotent,
  openWorldHint: true,
);

/// Builds read-only, idempotent MCP tool annotations.
ToolAnnotations readOnlyAnnotations(String title) =>
    catalogAnnotations(title, readOnly: true, idempotent: true);

/// issue #31：全部列表工具统一的分页入参。limit 默认 50、上限 500；
/// 超出 [1, 500] 由 gcm_call 分发前的 schema 校验拒绝（INVALID_ARGUMENT），
/// 不做静默 clamp。offset 默认 0。
const Map<String, JsonSchema> listPageInputProperties = <String, JsonSchema>{
  'limit': JsonInteger(
    description: '每页条数：默认 50，上限 500；超出 [1, 500] 报错（INVALID_ARGUMENT）',
    defaultValue: 50,
    minimum: 1,
    maximum: 500,
  ),
  'offset': JsonInteger(
    description: '跳过的条数（从 0 起）；翻页时传上一页响应的 nextOffset',
    defaultValue: 0,
    minimum: 0,
  ),
};

/// issue #31：全部列表工具统一的分页输出信封（列表键之外）。
const Map<String, JsonSchema> listPageOutputProperties = <String, JsonSchema>{
  'total': JsonInteger(description: '过滤后的总条数'),
  'returned': JsonInteger(description: '本页实际返回的条数'),
  'hasMore': JsonBoolean(description: '是否还有下一页'),
  'nextOffset': JsonUnion([
    JsonInteger(),
    JsonNull(),
  ], description: '下一页的 offset；没有下一页时为 null'),
};

const List<String> listPageRequired = <String>[
  'total',
  'returned',
  'hasMore',
  'nextOffset',
];
