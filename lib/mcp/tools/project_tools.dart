/// MCP `project_*` tool handlers (docs/spec/mcp-tools.md §3.6).
///
/// Curated project workflows. Runtime mutations stay in ProjectService; this
/// module only translates MCP arguments, progress, cancellation and
/// summaries. Declarative metadata (selector/input/output schemas,
/// annotations) lives in lib/mcp/tool_catalog.dart (ADR-0001).
library;

import 'dart:async';

import 'package:mcp_dart/mcp_dart.dart';

import '../tool_catalog.dart';
import '../tool_registrar.dart';

import '../../services/directory_registry.dart';
import '../../services/errors.dart';
import '../../services/kubernetes_service.dart';
import '../../services/project_cleanup.dart';
import '../../services/project_service.dart';
import 'pagination.dart';
import 'system_tools.dart';

/// Curated project workflows. Runtime mutations stay in ProjectService; this
/// module only translates MCP schemas, progress, cancellation and summaries.
void registerProjectTools(
  ToolRegistrar service,
  ProjectService projectService, {
  KubernetesService? kubernetes,
}) {
  registerCatalogTool(
    service,
    'project_list',
    callback: (args, extra) => guardToolCall(() async {
      final projects = await projectService.listProjects();
      // issue #31：稳定排序（project 名升序）后统一分页。
      final sorted = List.of(projects)
        ..sort((a, b) => a.project.compareTo(b.project));
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'projects': slice
              .map((project) => project.toJson())
              .toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个项目，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((p) => p.project))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_get',
    callback: (args, extra) => guardToolCall(() async {
      final result = await projectService.getProject(
        project: args['project'] as String?,
        path: args['path'] as String?,
      );
      return (
        data: result.toJson(),
        summary:
            '项目 ${result.project}：${result.images.length} 个镜像，${result.containers.length} 个容器',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_init',
    callback: (args, extra) => guardToolCall(() async {
      final result = await projectService.initProject(
        path: args['path'] as String,
        prefix: args['prefix'] as String?,
      );
      return (
        data: result.toJson(),
        summary: '已在 ${result.path} 初始化项目 ${result.prefix}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_build',
    callback: (args, extra) => guardToolCall(() async {
      final buildArgs =
          (args['buildArgs'] as Map?)?.map(
            (key, value) => MapEntry(key as String, value as String),
          ) ??
          const <String, String>{};
      final throttler = _ProgressThrottler(extra);
      final result = await _withCancellation(extra, (cancellation) async {
        var lines = 0;
        try {
          return await projectService.buildProject(
            project: args['project'] as String?,
            path: args['path'] as String?,
            name: args['name'] as String,
            dockerfile: args['dockerfile'] as String?,
            context: args['context'] as String?,
            buildArgs: buildArgs,
            skipTests: args['skipTests'] as bool? ?? true,
            noCache: args['noCache'] as bool? ?? false,
            cancellation: cancellation,
            onProgress: (line) {
              lines += 1;
              throttler.emit(lines.toDouble(), message: line);
            },
          );
        } finally {
          throttler.flush();
        }
      });
      final data = result.toJson();
      if (result.failureLogPath != null) {
        data['failureLogPath'] = result.failureLogPath;
      }
      return (
        data: data,
        summary: result.exitCode == 0
            ? '项目 ${result.project} 镜像 ${result.image} 构建完成'
            : '项目 ${result.project} 构建失败（exit ${result.exitCode}）',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_test',
    callback: (args, extra) => guardToolCall(() async {
      final result = await _withCancellation(
        extra,
        (cancellation) => projectService.testProject(
          project: args['project'] as String?,
          path: args['path'] as String?,
          name: args['name'] as String,
          command: (args['command'] as List).cast<String>(),
          cancellation: cancellation,
        ),
      );
      return (
        data: result.toJson(),
        summary: result.testsPassed
            ? '项目 ${result.project} 测试通过'
            : '项目 ${result.project} 测试失败（exit ${result.exitCode}）',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_resource_record',
    callback: (args, extra) => guardToolCall(() async {
      final result = await projectService.recordProjectResource(
        project: args['project'] as String?,
        path: args['path'] as String?,
        kind: args['kind'] as String,
        reference: args['reference'] as String,
        purpose: args['purpose'] as String,
        taskId: args['taskId'] as String?,
        dependsOn: (args['dependsOn'] as List?)?.cast<String>() ?? const [],
        supersedes: (args['supersedes'] as List?)?.cast<String>() ?? const [],
        temporary: args['temporary'] as bool? ?? false,
        resultsCollected: args['resultsCollected'] as bool? ?? false,
        keep: args['keep'] as bool?,
      );
      return (data: result, summary: '已登记项目资源 ${result['id']}');
    }),
  );
  registerCatalogTool(
    service,
    'project_cleanup_plan',
    callback: (args, extra) => guardToolCall(() async {
      final workspaceAction = args['workspaceAction'] as String?;
      final preauthorized = args['preauthorized'] == true;
      if (preauthorized &&
          (args['prepareApproval'] != true ||
              args['mode'] != 'workspace' ||
              workspaceAction != null)) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          '预授权仅用于指定目录的工作区释放计划。',
        );
      }
      if (workspaceAction != null &&
          (args['prepareApproval'] != true || args['mode'] != 'workspace')) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          '暂停与恢复必须使用工作区审批计划。',
        );
      }
      if (args.containsKey('prepareApproval') &&
          (!const ['workspace', 'deep'].contains(args['mode']) ||
              args['path'] == null ||
              args['project'] != null)) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'prepareApproval 仅支持指定 path 的 workspace 或 deep 模式。',
        );
      }
      if (args['mode'] case final String mode) {
        final path = args['path'] as String?;
        if (path == null || args['project'] != null) {
          throw const GcmException(
            GcmErrorCode.invalidArgument,
            '显式回收预览模式需要 path，不能同时指定 project。',
          );
        }
        if (args['prepareApproval'] == true) {
          if (mode == 'deep') {
            final plan = await projectService.planDeepCleanup(
              path: path,
              kubernetes: kubernetes,
            );
            return (data: plan, summary: '逐卷二次确认 ${plan['planId'] ?? '无可批准项'}');
          }
          final plan = workspaceAction == null
              ? await projectService.planWorkspaceRelease(
                  path: path,
                  kubernetes: kubernetes,
                  preauthorized: preauthorized,
                )
              : await projectService.planWorkspacePower(
                  path: path,
                  kubernetes: kubernetes,
                  action: WorkspacePowerAction.values.byName(workspaceAction),
                );
          final action = switch (workspaceAction) {
            'pause' => '暂停',
            'resume' => '恢复',
            _ => '释放',
          };
          return (
            data: plan,
            summary: '工作区$action计划 ${plan['planId'] ?? '无可批准项'}',
          );
        }
        final preview = await projectService.previewDirectoryCleanup(
          path: path,
          mode: CleanupPreviewMode.values.byName(mode),
          kubernetes: kubernetes,
        );
        return (
          data: preview,
          summary:
              '${preview['path']} · $mode，只读预览：'
              '${(preview['candidates'] as List).length} 个候选，'
              '${(preview['unavailable'] as List).length} 项无法读取',
        );
      }
      final result = await projectService.planProjectCleanup(
        project: args['project'] as String?,
        path: args['path'] as String?,
      );
      return (
        data: result,
        summary:
            '待 agent 确认清理计划 ${result['planId']}：${(result['candidates'] as List).length} 个候选，尚未删除',
      );
    }),
  );
  registerCatalogTool(
    service,
    'project_cleanup_policy',
    callback: (args, extra) => guardToolCall(() async {
      final policy = await projectService.readDirectoryCleanupPolicy(
        args['path'] as String,
      );
      return (
        data: policy.toJson(),
        summary:
            '${policy.path} · ${policy.longTermRetention ? '长期保留' : '目录清理策略'}',
      );
    }),
  );
  registerCatalogTool(
    service,
    'project_cleanup_policy_tighten',
    callback: (args, extra) => guardToolCall(() async {
      final policy = await projectService.tightenDirectoryCleanupPolicy(
        args['path'] as String,
        DirectoryPolicyRestriction.values.byName(args['action'] as String),
      );
      return (data: policy.toJson(), summary: '已限制 ${policy.path} 的目录回收策略');
    }),
  );
  registerCatalogTool(
    service,
    'project_cleanup_execute',
    callback: (args, extra) => guardToolCall(() async {
      final result = await projectService.executeProjectCleanup(
        project: args['project'] as String?,
        path: args['path'] as String?,
        planId: args['planId'] as String,
        approved: (args['approved'] as List).cast<String>(),
        confirmedVolume: args['confirmedVolume'] as String?,
        preauthorized: args['preauthorized'] == true,
        source: RetainedCleanupSource.mcp,
      );
      return (
        data: result,
        summary: result['workspaceAction'] != null
            ? '工作区${result['workspaceAction'] == 'pause' ? '暂停' : '恢复'}：'
                  '成功 ${(result['changed'] as List).length} 项，'
                  '跳过 ${(result['skipped'] as List).length} 项，失败 ${(result['failed'] as List).length} 项'
            : '清理结果：已删除 ${(result['deleted'] as List).length} 项，'
                  '已不存在 ${(result['alreadyAbsent'] as List?)?.length ?? 0} 项，'
                  '待核对 ${(result['pending'] as List?)?.length ?? 0} 项，'
                  '跳过 ${(result['skipped'] as List).length} 项，失败 ${(result['failed'] as List).length} 项',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_cleanup_history_batch_plan',
    callback: (args, extra) => guardToolCall(() async {
      final results = await projectService.planCleanupHistoryBatch(
        (args['paths'] as List).cast<String>(),
      );
      return (
        data: {'directories': results},
        summary: '${results.length} 个目录的历史回收预览',
      );
    }),
  );
  registerCatalogTool(
    service,
    'project_cleanup_history_batch_execute',
    callback: (args, extra) => guardToolCall(() async {
      final results = await projectService.executeCleanupHistoryBatch([
        for (final group in (args['approvals'] as List).cast<Map>())
          (
            path: group['path'] as String,
            planId: group['planId'] as String,
            approved: (group['approved'] as List).cast<String>(),
          ),
      ], source: RetainedCleanupSource.mcp);
      return (
        data: {'directories': results},
        summary: '${results.length} 个目录的历史回收结果',
      );
    }),
  );
  registerCatalogTool(
    service,
    'project_startup_inventory',
    callback: (args, extra) => guardToolCall(() async {
      final (:status, :records) = projectService.startupInventory;
      final (:limit, :offset) = listPageArguments(args);
      final page = listPageSlice(records, limit: limit, offset: offset);
      return (
        data: {
          'status': status,
          'records': page,
          ...listPageEnvelope(
            total: records.length,
            returned: page.length,
            offset: offset,
          ),
        },
        summary: '启动盘点 $status，${page.length}/${records.length} 项',
      );
    }),
  );
  registerCatalogTool(
    service,
    'project_cleanup_records',
    callback: (args, extra) => guardToolCall(() async {
      final records = await projectService.retainedCleanupRecords(
        args['path'] as String,
        planId: args['planId'] as String?,
      );
      final (:limit, :offset) = listPageArguments(args);
      final page = listPageSlice(records, limit: limit, offset: offset);
      final observed = [
        for (final record in page)
          await projectService.observeRetainedCleanupRecord(
            record,
            kubernetes: kubernetes,
          ),
      ];
      return (
        data: {
          'records': observed,
          ...listPageEnvelope(
            total: records.length,
            returned: page.length,
            offset: offset,
          ),
        },
        summary: '留存容器回收记录 ${page.length}/${records.length} 项',
      );
    }),
  );
  registerCatalogTool(
    service,
    'project_cleanup_recheck',
    callback: (args, extra) => guardToolCall(() async {
      final result = await projectService.recheckRetainedCleanup(
        path: args['path'] as String,
        planId: args['planId'] as String,
        kubernetes: kubernetes,
      );
      return (
        data: result,
        summary:
            '可重新批准 ${(result['candidates'] as List).length} 项，'
            '其余重查结果 ${(result['records'] as List).length} 项。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_reclaim',
    callback: (args, extra) => guardToolCall(() async {
      final result = await projectService.reclaimProject(
        project: args['project'] as String?,
        path: args['path'] as String?,
        dryRun: args['dryRun'] as bool? ?? false,
        force: args['force'] as bool? ?? true,
        approvedImages: (args['approvedImages'] as Map?)?.map(
          (key, value) => MapEntry(key.toString(), value.toString()),
        ),
      );
      return (
        data: result.toJson(),
        summary:
            '项目 ${result.project} 回收：删除 ${result.deletedContainers.length} 个容器、'
            '${result.deletedImages.length} 个镜像，释放 ${result.disk.reclaimedBytes} 字节',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_publish',
    callback: (args, extra) => guardToolCall(() async {
      final throttler = _ProgressThrottler(extra);
      final result = await _withCancellation(extra, (cancellation) async {
        var lines = 0;
        try {
          return await projectService.publishProject(
            project: args['project'] as String?,
            path: args['path'] as String?,
            name: args['name'] as String,
            deleteLocal: args['deleteLocal'] as bool? ?? false,
            expectedImageId: args['expectedImageId'] as String?,
            cancellation: cancellation,
            onProgress: (line) {
              lines += 1;
              throttler.emit(lines.toDouble(), message: line);
            },
          );
        } finally {
          throttler.flush();
        }
      });
      return (
        data: result.toJson(),
        summary: '项目 ${result.project} 已推送 ${result.pushed.length} 个镜像',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_restore',
    callback: (args, extra) => guardToolCall(() async {
      final throttler = _ProgressThrottler(extra);
      final result = await _withCancellation(extra, (cancellation) async {
        var lines = 0;
        try {
          return await projectService.restoreProject(
            project: args['project'] as String?,
            path: args['path'] as String?,
            name: args['name'] as String,
            cancellation: cancellation,
            onProgress: (line) {
              lines += 1;
              throttler.emit(lines.toDouble(), message: line);
            },
          );
        } finally {
          throttler.flush();
        }
      });
      return (
        data: result.toJson(),
        summary: '项目 ${result.project} 已恢复 ${result.restored.length} 个镜像',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_resource_release_keep',
    callback: (args, extra) => guardToolCall(() async {
      final result = await projectService.releaseProjectResourceKeep(
        project: args['project'] as String?,
        path: args['path'] as String?,
        recordId: args['recordId'] as String,
      );
      return (data: result, summary: '已解除资源 ${result['id']} 的保留');
    }),
  );

  registerCatalogTool(
    service,
    'project_cleanup_preview',
    callback: (args, extra) => guardToolCall(() async {
      final path = args['path'] as String;
      final mode = args['mode'] as String;
      final preview = await projectService.previewDirectoryCleanup(
        path: path,
        mode: CleanupPreviewMode.values.byName(mode),
        kubernetes: kubernetes,
      );
      return (
        data: preview,
        summary:
            '${preview['path']} · $mode，只读预览：'
            '${(preview['candidates'] as List).length} 个候选，'
            '${(preview['confirmationRequired'] as List).length} 项待确认，'
            '${(preview['unavailable'] as List).length} 项无法读取',
      );
    }),
  );

  registerCatalogTool(
    service,
    'directory_list',
    callback: (args, extra) => guardToolCall(() async {
      final statuses = await projectService.managedDirectoryStatuses();
      final sorted = statuses.entries.toList(growable: false)
        ..sort((a, b) => a.key.compareTo(b.key));
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'directories': slice
              .map(
                (entry) => <String, Object?>{
                  'path': entry.key,
                  'status': entry.value,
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
            '共 ${sorted.length} 个已登记管理目录，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((e) => '${e.key}(${e.value})'))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'directory_register',
    callback: (args, extra) => guardToolCall(() async {
      final canonical = await projectService.registerDirectory(
        args['path'] as String,
      );
      return (
        data: <String, Object?>{'path': canonical, 'registered': true},
        summary: '已登记管理目录 $canonical（仅写入元数据，未修改磁盘文件或认领任何运行时资源）。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'directory_unregister',
    callback: (args, extra) => guardToolCall(() async {
      final path = args['path'] as String;
      final forceUnverifiedLegacy =
          (args['forceUnverifiedLegacy'] as bool?) ?? false;
      final removed = await projectService.unregisterDirectory(
        path,
        forceUnverifiedLegacy: forceUnverifiedLegacy,
      );
      return (
        data: <String, Object?>{'path': path, 'removed': removed},
        summary: removed
            ? '已取消登记管理目录 $path（仅移除元数据登记，未删除磁盘文件或 Docker/Kubernetes 对象）。'
            : '管理目录 $path 未登记，无需取消。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'resource_protection_list',
    callback: (args, extra) => guardToolCall(() async {
      final kind = args['kind'] as String;
      final protection = await projectService.readResourceProtection(
        kind,
        kubernetes: kubernetes,
      );
      final sorted = protection.entries.toList(growable: false)
        ..sort((a, b) => a.key.identity.compareTo(b.key.identity));
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'kind': kind,
          'resources': slice
              .map((entry) {
                final value = entry.value;
                return <String, Object?>{
                  'kind': entry.key.kind,
                  'identity': entry.key.identity,
                  'group': value.group.name,
                  'groupLabel': value.group.label,
                  'builtin': value.builtin,
                  'inUse': value.inUse,
                  'retained': value.retained,
                  'eligible': value.eligible,
                  'incomplete': value.incomplete,
                  'directoryKnown': value.directoryKnown,
                  'directories': value.directories.toList()..sort(),
                  'references': value.references.toList()..sort(),
                  'reasons': value.reasons.toList()..sort(),
                };
              })
              .toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个 $kind 资源保护记录，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((e) => '${e.key.identity}(${e.value.group.name})'))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_image_history',
    callback: (args, extra) => guardToolCall(() async {
      final path = args['path'] as String;
      final records = await projectService.imageHistoryRecords(path);
      final page = listPageArguments(args);
      final slice = listPageSlice(
        records,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'path': path,
          'records': slice,
          ...listPageEnvelope(
            total: records.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary: '目录 $path 共 ${records.length} 条历史镜像审计记录，本页 ${slice.length} 条。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'project_build_logs',
    callback: (args, extra) => guardToolCall(() async {
      final project = args['project'] as String;
      final name = args['name'] as String;
      final content = await projectService.buildLogStore.readLatest(
        project: project,
        imageName: name,
      );
      return (
        data: <String, Object?>{
          'project': project,
          'name': name,
          'found': content != null,
          'content': ?content,
        },
        summary: content == null
            ? '未找到项目 $project 镜像 $name 的构建失败日志。'
            : '已读取项目 $project 镜像 $name 的最新构建失败日志（${content.length} 字符）。',
      );
    }),
  );
}

Future<T> _withCancellation<T>(
  RequestHandlerExtra extra,
  Future<T> Function(Stream<void> cancellation) operation,
) async {
  final cancellation = StreamController<void>();
  final abortSubscription = extra.signal.onAbort.listen((_) {
    if (!cancellation.isClosed) cancellation.add(null);
  });
  try {
    return await operation(cancellation.stream);
  } finally {
    await abortSubscription.cancel();
    // StreamController.close() waits for a listener that may never have been
    // attached (short operations do not need to subscribe to cancellation).
    unawaited(cancellation.close());
  }
}

class _ProgressThrottler {
  _ProgressThrottler(this._extra);

  static const Duration _minInterval = Duration(milliseconds: 100);

  final RequestHandlerExtra _extra;
  DateTime? _lastSentAt;
  Timer? _timer;
  double? _pendingProgress;
  String? _pendingMessage;

  void emit(double progress, {String? message}) {
    if (_extra.meta?['progressToken'] == null) return;
    _pendingProgress = progress;
    _pendingMessage = message;
    final now = DateTime.now();
    final last = _lastSentAt;
    if (last == null || now.difference(last) >= _minInterval) {
      _sendNow(now);
    } else {
      _timer ??= Timer(_minInterval - now.difference(last), () {
        _timer = null;
        if (_pendingProgress != null) {
          _sendNow(DateTime.now());
        }
      });
    }
  }

  void flush() {
    _timer?.cancel();
    _timer = null;
    if (_pendingProgress != null) {
      _sendNow(DateTime.now());
    }
  }

  void _sendNow(DateTime now) {
    final progress = _pendingProgress;
    if (progress == null) return;
    final message = _pendingMessage;
    _pendingProgress = null;
    _pendingMessage = null;
    _lastSentAt = now;
    _sendProgress(_extra, progress, message: message);
  }
}

void _sendProgress(
  RequestHandlerExtra extra,
  double progress, {
  double? total,
  String? message,
}) {
  if (extra.meta?['progressToken'] == null) return;
  try {
    unawaited(
      extra
          .sendProgress(progress, total: total, message: message)
          .catchError((Object _) {}),
    );
  } on StateError {
    // A notification can race client disconnect; the operation still finishes.
  }
}
