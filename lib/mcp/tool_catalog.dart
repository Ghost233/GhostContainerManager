/// MCP 业务工具声明式注册表（单一事实来源，ADR-0001 / issue #29）。
///
/// 精简注册模式：MCP 只对外注册 `gcm_help`、`gcm_query` 与 `gcm_call` 三个
/// 入口工具，业务工具不再逐个出现在 tools/list，改由本注册表描述、按名分发。
/// 各域条目拆分为 `lib/mcp/catalog/<domain>_catalog.dart`，由本文件统一装配并
/// 重新导出，保持既有导入路径与确定性 `catalogRevision` 不变。
///
/// handler（业务回调）因依赖 Service 层而留在 `lib/mcp/tools/*.dart`，
/// 经 [registerCatalogTool] 与条目元数据绑定注册。
library;

import 'package:mcp_dart/mcp_dart.dart';

import 'catalog/catalog_shared.dart';
import 'catalog/compose_catalog.dart';
import 'catalog/container_catalog.dart';
import 'catalog/image_catalog.dart';
import 'catalog/kubernetes_catalog.dart';
import 'catalog/mount_catalog.dart';
import 'catalog/network_catalog.dart';
import 'catalog/project_catalog.dart';
import 'catalog/registry_catalog.dart';
import 'catalog/system_catalog.dart';
import 'tool_registrar.dart';

export 'catalog/catalog_shared.dart';
export 'catalog/compose_catalog.dart';
export 'catalog/container_catalog.dart';
export 'catalog/image_catalog.dart';
export 'catalog/kubernetes_catalog.dart';
export 'catalog/mount_catalog.dart';
export 'catalog/network_catalog.dart';
export 'catalog/project_catalog.dart';
export 'catalog/registry_catalog.dart';
export 'catalog/system_catalog.dart';

/// 业务工具注册表，域顺序即 gcm_help 目录顺序。
final List<ToolCatalogEntry> kToolCatalog = List<ToolCatalogEntry>.unmodifiable(
  <ToolCatalogEntry>[
    ...systemCatalog,
    ...containerCatalog,
    ...imageCatalog,
    ...mountCatalog,
    ...networkCatalog,
    ...composeCatalog,
    ...projectCatalog,
    ...registryCatalog,
    ...kubernetesCatalog,
  ],
);

final Map<String, ToolCatalogEntry> _catalogByName = <String, ToolCatalogEntry>{
  for (final entry in kToolCatalog) entry.name: entry,
};

/// 把注册表条目的全部声明与 [callback] 绑定注册到 [registrar]。
///
/// 各域 register*Tools 只提供 handler；schema/描述/注解一律取自主注册表。
/// 未知工具名直接抛 [ArgumentError]——注册表与注册代码不允许漂移。
void registerCatalogTool(
  ToolRegistrar registrar,
  String name, {
  required ToolFunction callback,
}) {
  final entry = catalogEntryByName(name);
  if (entry == null) {
    throw ArgumentError.value(name, 'name', '不在工具注册表中的工具名');
  }
  registrar.registerTool(
    entry.name,
    title: entry.title,
    description: entry.description,
    inputSchema: entry.inputSchema,
    outputSchema: entry.outputSchema,
    annotations: entry.annotations,
    meta: entry.meta,
    callback: callback,
  );
}

/// 按域名分组（保持注册表声明顺序）。
Map<String, List<ToolCatalogEntry>> catalogByDomain() {
  final grouped = <String, List<ToolCatalogEntry>>{};
  for (final entry in kToolCatalog) {
    grouped.putIfAbsent(entry.domain, () => <ToolCatalogEntry>[]).add(entry);
  }
  return grouped;
}

/// 按名查找；未知名返回 null。
ToolCatalogEntry? catalogEntryByName(String name) => _catalogByName[name];
