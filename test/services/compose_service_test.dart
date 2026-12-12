import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';

import 'container_service_test.dart' show snapshotPayload;

void main() {
  late FakeContainerBridge bridge;
  late ContainerService containerService;
  late ComposeService service;

  ComposeService build({int? maxOutputBytes}) => ComposeService(
    bridge: bridge,
    containerService: containerService,
    maxOutputBytes: maxOutputBytes ?? ComposeService.defaultMaxOutputBytes,
  );

  setUp(() {
    bridge = FakeContainerBridge();
    containerService = ContainerService(bridge: bridge);
    service = build();
  });

  group('detect', () {
    test('default fake → installed (help lists up/down)', () async {
      final status = await service.detect();

      expect(status.installed, isTrue);
      expect(bridge.calls, contains('composeHelp'));
    });

    test('help failure → not installed with stderr detail', () async {
      bridge.composeHelpResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error: unknown command "compose"',
      );

      final status = await service.detect();

      expect(status.installed, isFalse);
      expect(status.detail, contains('unknown command'));
    });
  });

  group('listProjects', () {
    test(
      'aggregates by com.docker.compose.project with service names',
      () async {
        bridge.containers = [
          snapshotPayload(
            id: 'shop-web',
            labels: const {
              'com.docker.compose.project': 'shop',
              'com.docker.compose.service': 'web',
            },
          ),
          snapshotPayload(
            id: 'shop-db',
            status: 'stopped',
            startedAt: null,
            labels: const {
              'com.docker.compose.project': 'shop',
              'com.docker.compose.service': 'db',
            },
          ),
          snapshotPayload(
            id: 'blog-web',
            labels: const {'com.docker.compose.project': 'blog'},
          ),
          snapshotPayload(id: 'plain'), // no compose labels
        ];

        final projects = await service.listProjects();

        expect(projects, hasLength(2));
        final shop = projects.firstWhere((p) => p.name == 'shop');
        expect(shop.services, hasLength(2));
        expect(shop.runningCount, 1);
        expect(
          shop.services.map((s) => s.serviceName),
          containsAll(['web', 'db']),
        );
        expect(projects.firstWhere((p) => p.name == 'blog').runningCount, 1);
      },
    );
  });

  test(
    'browse keeps same-name Compose projects with different sources separate',
    () async {
      bridge.containers = [
        snapshotPayload(
          id: 'one',
          labels: const {
            'com.docker.compose.project': 'shop',
            'com.docker.compose.service': 'web',
            'com.docker.compose.project.working_dir': '/one',
            'com.docker.compose.project.config_files': '/one/compose.yaml',
          },
        ),
        snapshotPayload(
          id: 'two',
          labels: const {
            'com.docker.compose.project': 'shop',
            'com.docker.compose.service': 'db',
            'com.docker.compose.project.working_dir': '/two',
            'com.docker.compose.project.config_files': '/two/compose.yaml',
          },
        ),
      ];
      final entries = await service.listBrowseProjects();
      expect(entries, hasLength(2));
      expect(entries.map((e) => e.workingDirectory), ['/one', '/two']);
      expect(
        entries.every((e) => e.managedDirectory == null && e.source == null),
        isTrue,
      );
      expect((await service.listProjects()).single.services, hasLength(2));
    },
  );

  test('browse reports failure without changing legacy wire output', () async {
    final row = snapshotPayload(
      id: 'web',
      status: 'stopped',
      labels: const {'com.docker.compose.project': 'shop'},
    );
    (row['configuration']! as Map<String, Object?>)['docker'] = {
      'State': {'Status': 'exited', 'ExitCode': 42},
    };
    bridge.containers = [row];
    final entry = (await service.listBrowseProjects()).single.services.single;
    expect(entry.failure, '异常退出（42）');
    expect(entry.toWire(), isNot(contains('failure')));
    expect(
      (await service.listProjects()).single.services.single.toWire(),
      entry.toWire(),
    );
  });

  test('browse exposes only currently registered matching source', () async {
    final temp = await Directory.systemTemp.createTemp('gcm-compose-browse-');
    addTearDown(() => temp.delete(recursive: true));
    final path = await temp.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('$path/registry.json'));
    final id = 'a' * 64;
    final source = ComposeProjectInput(
      files: ['$path/compose.yaml'],
      projectName: 'shop',
    );
    await registry.registerContainers(path, [id], composeSources: {id: source});
    final row = snapshotPayload(
      id: 'web',
      labels: {
        'com.docker.compose.project': 'shop',
        'com.docker.compose.service': 'web',
        'com.docker.compose.project.working_dir': path,
        'com.docker.compose.project.config_files': '$path/compose.yaml',
      },
    );
    (row['configuration']! as Map<String, Object?>)['docker'] = {'Id': id};
    bridge.containers = [row];
    service = ComposeService(
      bridge: bridge,
      containerService: containerService,
      directoryRegistry: registry,
    );
    final entry = (await service.listBrowseProjects()).single;
    expect(entry.managedDirectory, path);
    expect(entry.directoryIdentity, await registry.directoryIdentity(path));
    expect(entry.directoryIdentity, isNotNull);
    expect(entry.source?.files, ['$path/compose.yaml']);
    (row['configuration']! as Map<String, Object?>)['labels'] = {
      'com.docker.compose.project': 'shop',
      'com.docker.compose.project.working_dir': path,
      'com.docker.compose.project.config_files': '/untrusted/compose.yaml',
    };
    expect((await service.listBrowseProjects()).single.source, isNull);
    (row['configuration']! as Map<String, Object?>)['labels'] = {
      'com.docker.compose.project': 'shop',
      'com.docker.compose.project.working_dir': '/untrusted',
      'com.docker.compose.project.config_files': '$path/compose.yaml',
    };
    expect((await service.listBrowseProjects()).single.source, isNull);
  });

  test('browse rejects a directory with mixed historical identities', () async {
    final root = await Directory.systemTemp.createTemp('gcm-compose-stale-');
    addTearDown(() => root.delete(recursive: true));
    final base = await root.resolveSymbolicLinks();
    final work = Directory('$base/work');
    await work.create();
    final registry = DirectoryRegistry(File('$base/registry.json'));
    await registry.registerContainers(work.path, ['a' * 64]);
    await work.rename('$base/old');
    await work.create();
    final id = 'b' * 64;
    await registry.registerContainers(work.path, [id]);
    final row = snapshotPayload(
      id: 'web',
      labels: {
        'com.docker.compose.project': 'shop',
        'com.docker.compose.project.working_dir': work.path,
        'com.docker.compose.project.config_files': '${work.path}/compose.yaml',
      },
    );
    (row['configuration']! as Map<String, Object?>)['docker'] = {'Id': id};
    bridge.containers = [row];
    service = ComposeService(
      bridge: bridge,
      containerService: containerService,
      directoryRegistry: registry,
    );
    expect(
      await registry.cleanupDirectoryStatus(
        work.path,
        await registry.directoryIdentity(work.path),
      ),
      'identityChanged',
    );
    final entry = (await service.listBrowseProjects()).single;
    expect(entry.managedDirectory, isNull);
    expect(entry.directoryIdentity, isNull);
    expect(entry.source, isNull);
  });

  test(
    'same-name projects in different directories reject Compose logs',
    () async {
      final root = await Directory.systemTemp.createTemp('gcm-compose-logs-');
      addTearDown(() => root.delete(recursive: true));
      final base = await root.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$base/registry.json'));
      final paths = ['$base/one', '$base/two'];
      final ids = ['a' * 64, 'b' * 64];
      final rows = <Map<String, Object?>>[];
      for (var i = 0; i < paths.length; i++) {
        await Directory(paths[i]).create();
        final input = ComposeProjectInput(
          files: ['${paths[i]}/compose.yaml'],
          projectName: 'shop',
        );
        await registry.registerContainers(
          paths[i],
          [ids[i]],
          composeSources: {ids[i]: input},
        );
        final row = snapshotPayload(
          id: 'web$i',
          labels: {
            'com.docker.compose.project': 'shop',
            'com.docker.compose.service': 'web',
            'com.docker.compose.project.working_dir': paths[i],
            'com.docker.compose.project.config_files':
                '${paths[i]}/compose.yaml',
          },
        );
        (row['configuration']! as Map<String, Object?>)['docker'] = {
          'Id': ids[i],
        };
        rows.add(row);
      }
      bridge.containers = rows;
      bridge.composeRunScript = [
        const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"name":"shop"}',
          stderr: '',
        ),
      ];
      service = ComposeService(
        bridge: bridge,
        containerService: containerService,
        directoryRegistry: registry,
      );
      for (final path in paths) {
        await expectLater(
          service.readServiceLogs(
            ComposeProjectInput(
              files: ['$path/compose.yaml'],
              projectName: 'shop',
            ),
            path: path,
            service: 'web',
            tail: 10,
          ),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );
      }
      expect(
        bridge.calls.where((call) => call.startsWith('composeCapture')),
        isEmpty,
      );
    },
  );

  group('up', () {
    test('relative file path → INVALID_ARGUMENT', () {
      // up() validates synchronously (non-async body) before returning.
      expect(
        () => service.up(file: 'compose.yaml'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.invalidArgument,
          ),
        ),
      );
    });

    test('unknown pull policy → INVALID_ARGUMENT', () {
      expect(
        () => service.up(file: '/tmp/compose.yaml', pull: 'sometimes'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.invalidArgument,
          ),
        ),
      );
    });

    test('happy path passes plugin arguments through', () async {
      bridge.composeRunScript = [
        const BridgeCommandResult(
          exitCode: 0,
          stdout: 'plan: would create 2 containers',
          stderr: '',
        ),
      ];

      final result = await service.up(
        file: '/tmp/compose.yaml',
        projectName: 'shop',
        dryRun: true,
      );

      expect(result.exitCode, 0);
      expect(result.output, contains('would create 2 containers'));
      expect(result.truncated, isFalse);
      expect(
        bridge.calls,
        contains(
          'composeRun --file /tmp/compose.yaml --project-name shop '
          '--dry-run up --detach --pull missing',
        ),
      );
    });

    test('plugin missing → NOT_FOUND with install hint', () async {
      bridge.composeHelpResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error: unknown command "compose"',
      );

      await expectLater(
        service.up(file: '/tmp/compose.yaml'),
        throwsA(
          isA<GcmException>()
              .having((e) => e.code, 'code', GcmErrorCode.notFound)
              .having(
                (e) => e.hint,
                'hint',
                contains('docker compose version'),
              ),
        ),
      );
    });

    test(
      'CLI failure surfaces as INTERNAL with cli source and output hint',
      () async {
        bridge.composeRunScript = [
          const BridgeCommandResult(
            exitCode: 2,
            stdout: '',
            stderr: 'Error: compose failed',
          ),
        ];

        await expectLater(
          service.up(file: '/tmp/compose.yaml'),
          throwsA(
            isA<GcmException>()
                .having((e) => e.code, 'code', GcmErrorCode.internal)
                .having((e) => e.source, 'source', 'cli')
                .having((e) => e.hint, 'hint', 'Error: compose failed'),
          ),
        );
      },
    );

    test('output over maxOutputBytes is tail-truncated', () async {
      service = build(maxOutputBytes: 16);
      bridge.composeRunScript = [
        BridgeCommandResult(
          exitCode: 0,
          stdout: '0123456789abcdefghij-尾部',
          stderr: '',
        ),
      ];

      final result = await service.up(file: '/tmp/compose.yaml');

      expect(result.truncated, isTrue);
      expect(result.output, contains('截断'));
      expect(result.output, endsWith('尾部'));
    });
  });

  group('down', () {
    test('neither file nor projectName → INVALID_ARGUMENT', () {
      expect(
        () => service.down(),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.invalidArgument,
          ),
        ),
      );
    });

    test('projectName + removeOrphans map to plugin arguments', () async {
      await service.down(projectName: 'shop', removeOrphans: true);

      expect(
        bridge.calls,
        contains('composeRun --project-name shop down --remove-orphans'),
      );
    });
  });
}
