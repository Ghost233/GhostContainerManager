library;

import '../tool_catalog.dart';
import '../tool_registrar.dart';

import '../../services/errors.dart';
import '../../services/mount_service.dart';
import '../../services/resource_protection.dart';
import 'pagination.dart';
import 'system_tools.dart';

/// Registers the mount domain tools on [service].
void registerMountTools(
  ToolRegistrar service,
  MountService mountService, {
  ReadResourceProtection? readProtection,
}) {
  registerCatalogTool(
    service,
    'mount_list',
    callback: (args, extra) => guardToolCall(() async {
      final mounts = await mountService.listMounts();
      // issue #31：稳定排序（name 即主机源路径，升序）后统一分页。
      final sorted = List.of(mounts)..sort((a, b) => a.name.compareTo(b.name));
      final used = sorted.fold<int>(0, (sum, m) => sum + m.usedBy.length);
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'mounts': slice.map((m) => m.toWire()).toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个挂载源，被引用 $used 次，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((m) => m.name))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'mount_inspect',
    callback: (args, extra) => guardToolCall(() async {
      final name = args['name'];
      // 防御层（ADR-0002）：分发前 schema 校验已挡掉缺失/错类型；
      // 这里的业务校验保留，不删。
      if (name is! String || name.isEmpty) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'mount_inspect requires a non-empty "name" argument.',
        );
      }
      final mount = await mountService.inspectMount(name);
      return (
        data: mount.toWire(),
        summary:
            '挂载 ${mount.name}（${mount.type}）：'
            '${mount.usedBy.length} 个容器使用。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'mount_volume_list',
    callback: (args, extra) => guardToolCall(() async {
      final mounts = await mountService.listMounts();
      final List<MountInfo> volumes;
      try {
        volumes = await mountService.listVolumes(mounts);
      } on FormatException catch (error) {
        throw GcmException(
          GcmErrorCode.internal,
          '无法解析 Docker 卷详情。',
          cause: error,
        );
      }
      final sorted = List.of(volumes)..sort((a, b) => a.name.compareTo(b.name));
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'volumes': slice
              .map(
                (v) => <String, Object?>{
                  ...v.toWire(),
                  'driver': ?v.driver,
                  'nativeId': ?v.nativeId,
                },
              )
              .toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个命名卷，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((v) => v.name))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'mount_volume_create',
    callback: (args, extra) => guardToolCall(() async {
      final labels =
          (args['labels'] as Map?)?.map(
            (key, value) => MapEntry(key as String, value as String),
          ) ??
          const <String, String>{};
      final opts =
          (args['opts'] as Map?)?.map(
            (key, value) => MapEntry(key as String, value as String),
          ) ??
          const <String, String>{};
      final volume = await mountService.createVolume(
        name: args['name'] as String,
        driver: args['driver'] as String?,
        labels: labels,
        opts: opts,
      );
      return (
        data: volume.toJson(),
        summary: '已创建命名卷 ${volume.name}（driver=${volume.driver}）。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'mount_volume_inspect',
    callback: (args, extra) => guardToolCall(() async {
      final volume = await mountService.inspectVolume(args['name'] as String);
      return (
        data: volume.toJson(),
        summary:
            '命名卷 ${volume.name}（driver=${volume.driver}）：'
            '${volume.usedBy.length} 个容器使用。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'mount_volume_delete',
    callback: (args, extra) => guardToolCall(() async {
      final name = args['name'] as String;
      await mountService.deleteVolume(
        name,
        force: args['force'] == true,
        readProtection: readProtection,
      );
      final normalized = name.trim();
      return (
        data: <String, Object?>{'name': normalized, 'deleted': true},
        summary: '已删除命名卷 $normalized。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'mount_volume_prune',
    callback: (args, extra) => guardToolCall(() async {
      final result = await mountService.pruneVolumes(
        all: args['all'] == true,
        filters: (args['filters'] as List?)?.cast<String>() ?? const <String>[],
        readProtection: readProtection,
      );
      return (
        data: result.toJson(),
        summary:
            '卷清理完成：已删除 ${result.deletedVolumes.length} 个卷'
            '${result.reclaimedBytes != null ? '，回收 ${result.reclaimedBytes} 字节' : ''}。',
      );
    }),
  );
}
