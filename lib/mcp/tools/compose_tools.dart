library;

import '../tool_catalog.dart';
import '../tool_registrar.dart';

import '../../services/compose_project_input.dart';
import '../../services/compose_service.dart';
import '../../services/errors.dart';
import 'pagination.dart';
import 'system_tools.dart';

/// Registers the compose domain tools on [service].
void registerComposeTools(
  ToolRegistrar service,
  ComposeService composeService,
) {
  registerCatalogTool(
    service,
    'compose_list',
    callback: (args, extra) => guardToolCall(() async {
      final projects = await composeService.listProjects(
        path: args['path'] as String?,
        projectName: args['projectName'] as String?,
        service: args['service'] as String?,
      );
      // issue #31：稳定排序（项目名升序）后统一分页。
      final sorted = List.of(projects)
        ..sort((a, b) => a.name.compareTo(b.name));
      final page = listPageArguments(args);
      final slice = listPageSlice(
        sorted,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'projects': slice.map((p) => p.toWire()).toList(growable: false),
          ...listPageEnvelope(
            total: sorted.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${sorted.length} 个 Compose 项目，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((p) => p.name))}',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_events',
    callback: (args, extra) => guardToolCall(() async {
      final events = await composeService.readEvents(
        path: args['path'] as String?,
        projectName: args['projectName'] as String?,
        service: args['service'] as String?,
        containerId: args['containerId'] as String?,
        since: args['since'] as String?,
      );
      final page = listPageArguments(args);
      final slice = listPageSlice(
        events,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'events': slice
              .map((event) => event.toWire())
              .toList(growable: false),
          ...listPageEnvelope(
            total: events.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary: 'Docker 保留 ${events.length} 条匹配事件，本页 ${slice.length} 条。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_config',
    callback: (args, extra) => guardToolCall(() async {
      if (args['mode'] == 'effective') {
        if (args['summary'] == true) {
          throw const GcmException(
            GcmErrorCode.invalidArgument,
            'Compose summary is only available in static mode.',
          );
        }
        final config = await composeService.effectiveConfig(
          composeProjectInputFromArgs(args),
        );
        return (
          data: <String, Object?>{'valid': true, 'config': config},
          summary: 'Compose 生效配置校验通过。',
        );
      }
      if (composeProjectInputProperties.keys.any(
        (key) => key != 'file' && args.containsKey(key),
      )) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'Compose project options require effective mode.',
        );
      }
      final file = args['file'];
      if (file is! String || file.isEmpty) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'compose_config requires a local file.',
        );
      }
      final data = await composeService.validateConfig(
        file,
        summary: args['summary'] == true,
      );
      return (data: data, summary: 'Compose 格式校验通过；未启动资源。');
    }),
  );

  registerCatalogTool(
    service,
    'compose_up',
    callback: (args, extra) => guardToolCall(() async {
      final result = await composeService.upProject(
        composeProjectInputFromArgs(args),
        path: args['path'] as String?,
        services: (args['services'] as List?)?.cast<String>() ?? const [],
        noDeps: args['noDeps'] == true,
        wait: args['wait'] == true,
        build: args['build'] == true,
        noBuild: args['noBuild'] == true,
        dryRun: args['dryRun'] == true,
        forceRecreate: args['forceRecreate'] == true,
        pull: args['pull'] as String?,
        protectRollout: args['protectRollout'] == true,
      );
      return (
        data: result.toWire(),
        summary:
            'compose up 完成（exit ${result.exitCode}）'
            '${result.truncated ? '，输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_run',
    callback: (args, extra) => guardToolCall(() async {
      if (args['background'] == true) {
        final data = composeService.submitTask(
          composeProjectInputFromArgs(args),
          path: args['path'] as String,
          service: args['service'] as String,
          command: (args['command'] as List?)?.cast<String>() ?? const [],
          entrypoint: args['entrypoint'] as String?,
          stdin: args['stdin'] as String?,
          volumes: (args['volumes'] as List?)?.cast<String>() ?? const [],
          noDeps: args['noDeps'] == true,
          rm: args['rm'] != false,
        );
        return (data: data, summary: '已提交后台 Compose 任务。');
      }
      final result = await composeService.runService(
        composeProjectInputFromArgs(args),
        path: args['path'] as String,
        service: args['service'] as String,
        command: (args['command'] as List?)?.cast<String>() ?? const [],
        entrypoint: args['entrypoint'] as String?,
        stdin: args['stdin'] as String?,
        volumes: (args['volumes'] as List?)?.cast<String>() ?? const [],
        noDeps: args['noDeps'] == true,
        rm: args['rm'] != false,
      );
      return (
        data: <String, Object?>{
          'containerId': result.containerId,
          ...result.output.toJson(),
          'removed': result.removed,
          'resourceWarning': ?result.resourceWarning,
        },
        summary: 'compose run 完成（exit ${result.output.exitCode}）。',
      );
    }),
  );

  for (final (name, operation) in [
    ('compose_task_status', composeService.taskStatus),
    ('compose_task_wait', composeService.waitTask),
    ('compose_task_cancel', composeService.cancelTask),
  ]) {
    registerCatalogTool(
      service,
      name,
      callback: (args, extra) => guardToolCall(() async {
        final data = await operation(args['taskId'] as String);
        return (data: data, summary: 'Compose 任务状态为 ${data['state']}。');
      }),
    );
  }

  registerCatalogTool(
    service,
    'compose_exec',
    callback: (args, extra) => guardToolCall(() async {
      final result = await composeService.execService(
        composeProjectInputFromArgs(args),
        path: args['path'] as String,
        service: args['service'] as String,
        command: (args['command'] as List).cast<String>(),
        index: args['index'] as int?,
      );
      return (
        data: result.toJson(),
        summary: 'compose exec 完成（exit ${result.exitCode}）。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_logs',
    callback: (args, extra) => guardToolCall(() async {
      final name = args['service'] as String;
      final result = await composeService.readServiceLogs(
        composeProjectInputFromArgs(args),
        path: args['path'] as String,
        service: name,
        index: args['index'] as int?,
        tail: args['tail'] as int? ?? containerLogsDefaultTail,
        since: args['since'] as String?,
      );
      return (
        data: <String, Object?>{
          'stdout': result.stdout,
          'stderr': result.stderr,
          'truncated': result.truncated,
        },
        summary:
            '已读取 Compose 服务 $name 的日志'
            '${result.truncated ? '；输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_stop',
    callback: (args, extra) => guardToolCall(() async {
      final result = await composeService.stopService(
        composeProjectInputFromArgs(args),
        path: args['path'] as String,
        service: args['service'] as String,
      );
      return (
        data: result.toWire(),
        summary: 'compose stop 完成（exit ${result.exitCode}）。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_down',
    callback: (args, extra) => guardToolCall(() async {
      final file = args['file'] as String?;
      final path = args['path'] as String?;
      final projectName = args['projectName'] as String?;
      final removeOrphans = args['removeOrphans'] == true;
      final removeVolumes = args['removeVolumes'] == true;
      final hasFile = file != null && file.isNotEmpty;
      final hasPath = path != null && path.isNotEmpty;
      final ComposeRunResult result;
      if (hasFile) {
        result = await composeService.downProject(
          ComposeProjectInput(
            files: <String>[file],
            projectName: projectName == null || projectName.isEmpty
                ? null
                : projectName,
          ),
          path: hasPath ? path : null,
          removeOrphans: removeOrphans,
          removeVolumes: removeVolumes,
        );
      } else if (hasPath) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'compose_down 指定 path 时必须提供 file（Compose 文件绝对路径）。',
        );
      } else if (removeVolumes) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'compose_down 启用 removeVolumes 时必须提供 file（Compose 文件绝对路径）。',
        );
      } else {
        result = await composeService.down(
          file: file,
          projectName: projectName,
          removeOrphans: removeOrphans,
        );
      }
      return (
        data: result.toWire(),
        summary:
            'compose down 完成（exit ${result.exitCode}'
            '${removeVolumes ? '，已请求删除关联卷' : ''}）'
            '${result.truncated ? '，输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_detect',
    callback: (args, extra) => guardToolCall(() async {
      final status = await composeService.detect();
      return (
        data: <String, Object?>{
          'installed': status.installed,
          'detail': status.detail,
        },
        summary: status.installed
            ? 'Docker Compose 插件可用。'
            : 'Docker Compose 插件不可用。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_build',
    callback: (args, extra) => guardToolCall(() async {
      final timeoutSeconds = args['timeoutSeconds'] as int?;
      final buildArgs =
          (args['buildArgs'] as Map?)?.map(
            (key, value) => MapEntry(key as String, value as String),
          ) ??
          const <String, String>{};
      final result = await composeService.buildServices(
        composeProjectInputFromArgs(args),
        path: args['path'] as String?,
        services:
            (args['services'] as List?)?.cast<String>() ?? const <String>[],
        noCache: args['noCache'] == true,
        pull: args['pull'] == true,
        buildArgs: buildArgs,
        timeout: timeoutSeconds == null
            ? null
            : Duration(seconds: timeoutSeconds),
      );
      return (
        data: result.toWire(),
        summary:
            'compose build 完成（exit ${result.exitCode}）'
            '${result.truncated ? '，输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_pull',
    callback: (args, extra) => guardToolCall(() async {
      final timeoutSeconds = args['timeoutSeconds'] as int?;
      final result = await composeService.pullServices(
        composeProjectInputFromArgs(args),
        path: args['path'] as String?,
        services:
            (args['services'] as List?)?.cast<String>() ?? const <String>[],
        ignorePullFailures: args['ignorePullFailures'] == true,
        policy: args['policy'] as String?,
        timeout: timeoutSeconds == null
            ? null
            : Duration(seconds: timeoutSeconds),
      );
      return (
        data: result.toWire(),
        summary:
            'compose pull 完成（exit ${result.exitCode}）'
            '${result.truncated ? '，输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_restart',
    callback: (args, extra) => guardToolCall(() async {
      final result = await composeService.restartServices(
        composeProjectInputFromArgs(args),
        path: args['path'] as String?,
        services:
            (args['services'] as List?)?.cast<String>() ?? const <String>[],
        timeoutSeconds: args['timeoutSeconds'] as int?,
        noDeps: args['noDeps'] == true,
      );
      return (
        data: result.toWire(),
        summary:
            'compose restart 完成（exit ${result.exitCode}）'
            '${result.truncated ? '，输出已截断' : ''}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_ps',
    callback: (args, extra) => guardToolCall(() async {
      final rows = await composeService.psServices(
        composeProjectInputFromArgs(args),
        path: args['path'] as String?,
        services:
            (args['services'] as List?)?.cast<String>() ?? const <String>[],
        all: args['all'] != false,
      );
      final page = listPageArguments(args);
      final slice = listPageSlice(rows, limit: page.limit, offset: page.offset);
      return (
        data: <String, Object?>{
          'containers': slice
              .map((row) => row.toWire())
              .toList(growable: false),
          ...listPageEnvelope(
            total: rows.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            'compose ps 共 ${rows.length} 个服务容器，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((r) => '${r.service}(${r.state})'))}。',
      );
    }),
  );

  registerCatalogTool(
    service,
    'compose_task_list',
    callback: (args, extra) => guardToolCall(() async {
      final tasks = composeService.listTasks(
        project: args['project'] as String?,
        includeCompleted: args['includeCompleted'] != false,
      );
      final page = listPageArguments(args);
      final slice = listPageSlice(
        tasks,
        limit: page.limit,
        offset: page.offset,
      );
      return (
        data: <String, Object?>{
          'tasks': slice,
          ...listPageEnvelope(
            total: tasks.length,
            returned: slice.length,
            offset: page.offset,
          ),
        },
        summary:
            '共 ${tasks.length} 个后台 Compose 任务，本页 ${slice.length} 个'
            '${listSummaryPreview(slice.map((t) => '${t['taskId']}(${t['state']})'))}。',
      );
    }),
  );
}

/// Converts registry-validated options into Compose global arguments.
ComposeProjectInput composeProjectInputFromArgs(Map<String, dynamic> args) {
  final file = args['file'] as String?;
  final files = (args['files'] as List?)?.cast<String>();
  if (file != null && files != null) {
    throw const GcmException(
      GcmErrorCode.invalidArgument,
      'Provide either file or files for the Compose project.',
    );
  }
  return ComposeProjectInput(
    files: file == null ? files ?? const [] : [file],
    envFiles: (args['envFiles'] as List?)?.cast<String>() ?? const [],
    profiles: (args['profiles'] as List?)?.cast<String>() ?? const [],
    projectName: args['projectName'] as String?,
  );
}
