/// MCP `network_*` tool handlers (docs/spec/mcp-tools.md §3.4) — read-only
/// network listing via CLI (`container network ls --format json`) joined
/// with container snapshot attachments.
///
/// Declarative metadata lives in lib/mcp/tool_catalog.dart (ADR-0001);
/// this module only binds handlers to registry entries.
library;

import '../tool_catalog.dart';
import '../tool_registrar.dart';

import '../../services/errors.dart';
import '../../services/network_service.dart';
import '../../services/resource_protection.dart';
import 'pagination.dart';
import 'system_tools.dart';

/// Registers the network domain tools on [service].
void registerNetworkTools(
  ToolRegistrar service,
  NetworkService networkService, {
  ReadResourceProtection? readProtection,
}) {
  registerCatalogTool(
    service,
    'network_list',
    callback: (args, extra) => guardToolCall(() async {
      final networks = await networkService.listNetworks();
      // issue #31：稳定排序（id 升序）后统一分页。
      final sorted = List.of(networks)..sort((a, b) => a.id.compareTo(b.id));
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'networks': slice.map((n) => n.toWire()).toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个网络，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((n) => n.id))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'network_get',
    callback: (args, extra) => guardToolCall(() async {
      final id = args['id'];
      // 防御层（ADR-0002）：分发前 schema 校验已挡掉缺失/错类型；
      // 这里的业务校验保留，不删。
      if (id is! String || id.isEmpty) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'network_get requires a non-empty "id" argument.',
        );
      }
      final detail = await networkService.getNetwork(id);
      return (
        data: detail.toWire(),
        summary: '网络 ${detail.info.id}：${detail.containers.length} 个容器接入。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'network_create',
    callback: (args, extra) => guardToolCall(() async {
      final labels =
          (args['labels'] as Map?)?.map(
            (key, value) => MapEntry(key as String, value as String),
          ) ??
          const <String, String>{};
      final info = await networkService.createNetwork(
        name: args['name'] as String,
        driver: args['driver'] as String?,
        subnet: args['subnet'] as String?,
        gateway: args['gateway'] as String?,
        internal: args['internal'] == true,
        labels: labels,
      );
      return (
        data: <String, Object?>{
          ...info.toWire(),
          'nativeId': ?info.nativeId,
          'labels': info.labels,
        },
        summary: '已创建网络 ${info.id}（driver=${info.plugin}）。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'network_delete',
    callback: (args, extra) => guardToolCall(() async {
      final id = args['id'] as String;
      await networkService.deleteNetwork(
        id,
        expectedNativeId: args['expectedNativeId'] as String?,
        readProtection: readProtection,
      );
      final normalized = id.trim();
      return (
        data: <String, Object?>{'id': normalized, 'deleted': true},
        summary: '已删除网络 $normalized。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'network_connect',
    callback: (args, extra) => guardToolCall(() async {
      final network = args['network'] as String;
      final container = args['container'] as String;
      final aliases =
          (args['aliases'] as List?)?.cast<String>() ?? const <String>[];
      await networkService.connectContainer(
        network,
        container,
        aliases: aliases,
      );
      final normalizedNetwork = network.trim();
      final normalizedContainer = container.trim();
      final normalizedAliases = aliases
          .map((alias) => alias.trim())
          .toList(growable: false);
      return (
        data: <String, Object?>{
          'network': normalizedNetwork,
          'container': normalizedContainer,
          'aliases': normalizedAliases,
          'connected': true,
        },
        summary: '已将容器 $normalizedContainer 接入网络 $normalizedNetwork。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'network_disconnect',
    callback: (args, extra) => guardToolCall(() async {
      final network = args['network'] as String;
      final container = args['container'] as String;
      await networkService.disconnectContainer(
        network,
        container,
        force: args['force'] == true,
      );
      final normalizedNetwork = network.trim();
      final normalizedContainer = container.trim();
      return (
        data: <String, Object?>{
          'network': normalizedNetwork,
          'container': normalizedContainer,
          'disconnected': true,
        },
        summary: '已将容器 $normalizedContainer 从网络 $normalizedNetwork 断开。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'network_prune',
    callback: (args, extra) => guardToolCall(() async {
      final result = await networkService.pruneNetworks(
        filters: (args['filters'] as List?)?.cast<String>() ?? const <String>[],
        readProtection: readProtection,
      );
      return (
        data: result.toJson(),
        summary: '网络清理完成：已删除 ${result.deletedNetworks.length} 个未用网络。',
      );
    }),
  );
}
