import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/docker_volume_identity.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';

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

  group('Wave 2a compose operations', () {
    test('buildServices, pullServices, restartServices, psServices, and downProject', () async {
      var changes = 0;
      final svc = ComposeService(
        bridge: bridge,
        containerService: containerService,
        onChanged: () => changes++,
      );
      final input = ComposeProjectInput(
        files: const ['/tmp/compose.yaml'],
        projectName: 'shop',
      );

      await svc.buildServices(
        input,
        services: const ['web'],
        noCache: true,
        pull: true,
        buildArgs: const {'ENV': 'prod'},
      );
      expect(
        bridge.calls.last,
        'composeRun --file /tmp/compose.yaml --project-name shop build --no-cache --pull --build-arg ENV=prod web',
      );
      expect(changes, 1);

      await svc.pullServices(
        input,
        services: const ['web'],
        ignorePullFailures: true,
        policy: 'always',
      );
      expect(
        bridge.calls.last,
        'composeRun --file /tmp/compose.yaml --project-name shop pull --ignore-pull-failures --policy always web',
      );
      expect(changes, 2);

      await svc.restartServices(
        input,
        services: const ['web'],
        timeoutSeconds: 10,
        noDeps: true,
      );
      expect(
        bridge.calls.last,
        'composeRun --file /tmp/compose.yaml --project-name shop restart --timeout 10 --no-deps web',
      );
      expect(changes, 3);

      bridge.composeRunScript = [
        const BridgeCommandResult(
          exitCode: 0,
          stdout:
              '{"ID":"abc","Name":"shop-web-1","Service":"web","Project":"shop","Image":"web:1","State":"running","Status":"Up 2m","Health":"healthy","ExitCode":0,"Publishers":[{"URL":"127.0.0.1","TargetPort":80,"PublishedPort":8080,"Protocol":"tcp"}]}\n'
              '{"ID":"def","Name":"shop-db-1","Service":"db","Project":"shop","Image":"postgres:16","State":"exited","Status":"Exited (0)","Health":"","ExitCode":0}\n',
          stderr: '',
        ),
        const BridgeCommandResult(exitCode: 0, stdout: '', stderr: ''),
      ];
      final rows = await svc.psServices(input);
      expect(rows, hasLength(2));
      expect(rows.first.service, 'web');
      expect(rows.first.health, 'healthy');
      expect(rows.first.ports.single.hostPort, 8080);
      expect(rows.last.health, isNull);
      expect(changes, 3); // read-only

      await svc.downProject(input);
      expect(
        bridge.calls.last,
        'composeRun --file /tmp/compose.yaml --project-name shop down',
      );
      await svc.downProject(
        input,
        removeOrphans: true,
        removeVolumes: true,
        removeImages: 'local',
      );
      expect(
        bridge.calls.last,
        'composeRun --file /tmp/compose.yaml --project-name shop down --remove-orphans --volumes --rmi local',
      );
      expect(changes, 5);
    });

    test('listTasks returns tracked task snapshots', () async {
      final root = await Directory.systemTemp.createTemp('gcm-compose-tasks-');
      addTearDown(() => root.delete(recursive: true));
      final registry = DirectoryRegistry(File('${root.path}/registry.json'));
      final composeFile = File('${root.path}/compose.yaml');
      await composeFile.writeAsString('services: {}\n');
      bridge.composeRunScript = const [
        BridgeCommandResult(exitCode: 0, stdout: '{"name":"demo"}', stderr: ''),
      ];
      final svc = ComposeService(
        bridge: bridge,
        containerService: containerService,
        directoryRegistry: registry,
      );
      expect(svc.listTasks(), isEmpty);
      final submitted = svc.submitTask(
        ComposeProjectInput(files: [composeFile.path]),
        path: root.path,
        service: 'worker',
      );
      final taskId = submitted['taskId']! as String;
      final allTasks = svc.listTasks();
      expect(allTasks, hasLength(1));
      expect(allTasks.single['taskId'], taskId);
      expect(allTasks.single['service'], 'worker');
      expect(allTasks.single['state'], 'starting');
      // Wait for background task to settle (fails inspect in default fake) so teardown is clean.
      await expectLater(svc.waitTask(taskId), throwsA(isA<GcmException>()));
      expect(svc.listTasks().single['state'], 'failed');
      expect(svc.listTasks(includeCompleted: false), isEmpty);
      expect(svc.listTasks(project: 'other'), isEmpty);
    });

    test(
      'readServiceLogs passes keepTail and restart/down scale timeouts',
      () async {
        final root = await Directory.systemTemp.createTemp('gcm-compose-v122-');
        addTearDown(() => root.delete(recursive: true));
        final base = await root.resolveSymbolicLinks();
        final registry = DirectoryRegistry(File('$base/registry.json'));
        final composeFile = File('$base/compose.yaml')
          ..writeAsStringSync('services:\n  web:\n    image: nginx:latest\n');
        bridge.composeRunScript = const [
          BridgeCommandResult(
            exitCode: 0,
            stdout: '{"name":"shop"}',
            stderr: '',
          ),
        ];
        final svc = ComposeService(
          bridge: bridge,
          containerService: containerService,
          directoryRegistry: registry,
        );
        final input = ComposeProjectInput(
          files: [composeFile.path],
          projectName: 'shop',
        );
        await svc.readServiceLogs(input, path: base, service: 'web', tail: 50);
        expect(bridge.composeCaptureKeepTails.single, isTrue);

        await svc.restartServices(input, timeoutSeconds: 10);
        expect(bridge.composeRunTimeouts.last, const Duration(seconds: 600));
        await svc.restartServices(input, timeoutSeconds: 700);
        expect(bridge.composeRunTimeouts.last, const Duration(seconds: 820));
        await svc.downProject(input, timeoutSeconds: 800);
        expect(bridge.composeRunTimeouts.last, const Duration(seconds: 920));
      },
    );

    test('downProject blocks protected volumes and keep images when projectService is wired', () async {
      final root = await Directory.systemTemp.createTemp('gcm-compose-down-');
      addTearDown(() => root.delete(recursive: true));
      final base = await root.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$base/registry.json'));
      final downBridge = _ComposeGuardBridge();
      final containers = ContainerService(bridge: downBridge);
      addTearDown(containers.dispose);
      final images = ImageService(bridge: downBridge);
      final staticVolRefs = <String, List<String>>{};
      final projects = ProjectService(
        cli: BridgeProjectCli(downBridge),
        containerService: containers,
        imageService: images,
        directoryRegistry: registry,
        resourceDirectory: '$base/resources',
        readComposeVolumeReferences: (_, _, _, volume) async =>
            staticVolRefs[volume] ?? const <String>[],
      );
      final svc = ComposeService(
        bridge: downBridge,
        containerService: containers,
        directoryRegistry: registry,
        projectService: projects,
      );
      final input = ComposeProjectInput(
        files: ['$base/missing-compose.yaml'],
        projectName: 'shop',
      );

      // Protected volume of this project blocks downProject(removeVolumes: true).
      downBridge.volumes['shop_data'] = <String, Object?>{
        'Name': 'shop_data',
        'Driver': 'local',
        'Scope': 'local',
        'Mountpoint': '/var/lib/docker/volumes/shop_data/_data',
        'CreatedAt': '2026-11-01T00:00:00Z',
        'Labels': const {
          'com.docker.compose.project': 'shop',
          'com.docker.compose.volume': 'data',
        },
        'Options': null,
      };
      staticVolRefs['shop_data'] = ['other/data'];
      await expectLater(
        svc.downProject(input, removeVolumes: true),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );
      // Removing protection reference (only persistentData remains) allows down.
      staticVolRefs.clear();
      await svc.downProject(input, removeVolumes: true);

      // Keep image blocks downProject(removeImages: 'all').
      final keptId = 'sha256:${'a' * 64}';
      downBridge.images = [
        <String, Object?>{
          'reference': 'shop:v1',
          'digest': keptId,
          'repoDigests': <String>[],
        },
      ];
      downBridge.imageInspectResponses['shop:v1'] = <String, Object?>{
        ...downBridge.images.single,
        'config': <String, Object?>{
          'labels': const {'com.ghost233.project': 'shop'},
        },
      };
      await projects.recordProjectResource(
        project: 'shop',
        kind: 'image',
        reference: 'shop:v1',
        purpose: 'frozen runtime',
        keep: true,
      );
      final row = snapshotPayload(
        id: 'shop-web',
        image: 'shop:v1',
        labels: const {'com.docker.compose.project': 'shop'},
      );
      (row['configuration']! as Map<String, Object?>)['docker'] = {
        'Id': 'b' * 64,
        'Image': keptId,
      };
      downBridge.containers = [row];
      await expectLater(
        svc.downProject(input, removeImages: 'all'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );
    });

    test('downProject blocks mounted anonymous volumes lacking project label and build-only/profiled keep images', () async {
      final root = await Directory.systemTemp.createTemp('gcm-compose-ap12-');
      addTearDown(() => root.delete(recursive: true));
      final base = await root.resolveSymbolicLinks();
      final composeFile = File('$base/compose.yaml')
        ..writeAsStringSync('name: shop\nservices:\n  worker:\n    build: .\n');
      final registry = DirectoryRegistry(File('$base/registry.json'));
      final downBridge = _ComposeGuardBridge();
      final containers = ContainerService(bridge: downBridge);
      addTearDown(containers.dispose);
      final images = ImageService(bridge: downBridge);
      final staticVolRefs = <String, List<String>>{};
      final projects = ProjectService(
        cli: BridgeProjectCli(downBridge),
        containerService: containers,
        imageService: images,
        directoryRegistry: registry,
        resourceDirectory: '$base/resources',
        readComposeVolumeReferences: (_, _, _, volume) async =>
            staticVolRefs[volume] ?? const <String>[],
      );
      final svc = ComposeService(
        bridge: downBridge,
        containerService: containers,
        directoryRegistry: registry,
        projectService: projects,
      );
      final input = ComposeProjectInput(
        files: [composeFile.path],
        projectName: 'shop',
      );
      final anon = 'c' * 64;
      downBridge.volumes[anon] = <String, Object?>{
        'Name': anon,
        'Driver': 'local',
        'Scope': 'local',
        'Mountpoint': '/var/lib/docker/volumes/$anon/_data',
        'CreatedAt': '2026-12-01T00:00:00Z',
        'Labels': const <String, String>{'com.docker.volume.anonymous': ''},
        'Options': null,
      };
      staticVolRefs[anon] = const <String>['other/ref'];
      final cRow = snapshotPayload(
        id: 'shop-worker-1',
        image: 'shop-worker:latest',
        labels: const {'com.docker.compose.project': 'shop'},
      );
      (cRow['configuration']! as Map<String, Object?>)['mounts'] = <Object?>[
        <String, Object?>{
          'destination': '/var/lib/data',
          'source': anon,
          'type': <String, Object?>{'volume': <String, Object?>{}},
        },
      ];
      downBridge.containers = [cRow];
      await expectLater(
        svc.downProject(input, removeVolumes: true),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );

      // With zero containers running, build-only service image shop-worker:latest is still matched via --profile * config.
      downBridge.containers = const [];
      final keptId = 'sha256:${'e' * 64}';
      downBridge.images = [
        <String, Object?>{
          'reference': 'shop-worker:latest',
          'digest': keptId,
          'repoDigests': <String>[],
        },
      ];
      downBridge.imageInspectResponses['shop-worker:latest'] =
          <String, Object?>{
            ...downBridge.images.single,
            'config': <String, Object?>{
              'labels': const {'com.ghost233.project': 'shop'},
            },
          };
      await projects.recordProjectResource(
        project: 'shop',
        kind: 'image',
        reference: 'shop-worker:latest',
        purpose: 'keep worker image',
        keep: true,
      );
      downBridge.composeRunScript = <BridgeCommandResult>[
        BridgeCommandResult(
          exitCode: 0,
          stdout: jsonEncode(<String, Object?>{
            'name': 'shop',
            'services': <String, Object?>{
              'worker': <String, Object?>{
                'build': <String, Object?>{'context': base},
              },
            },
          }),
          stderr: '',
        ),
      ];
      await expectLater(
        svc.downProject(input, removeImages: 'local'),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );
      expect(
        downBridge.calls.any(
          (call) =>
              call.startsWith('composeRun ') && call.contains('--profile *'),
        ),
        isTrue,
      );
    });

    test('static snapshot evicts failed cache entries and marks deleted compose files incomplete', () async {
      final root = await Directory.systemTemp.createTemp('gcm-compose-snap-');
      addTearDown(() => root.delete(recursive: true));
      final base = await root.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$base/registry.json'));
      final svc = ComposeService(
        bridge: bridge,
        containerService: containerService,
        directoryRegistry: registry,
      );

      // Transient failure is NOT cached for 2s.
      bridge.containerListThrows = true;
      await expectLater(
        svc.readStaticVolumeReferences(base, 'shop', 'data', 'shop_data'),
        throwsA(isA<GcmException>()),
      );
      bridge.containerListThrows = false;
      expect(
        await svc.readStaticVolumeReferences(base, 'shop', 'data', 'shop_data'),
        isEmpty,
      );

      // Deleted registered compose file/dir yields null (incomplete) instead of throwing.
      final wsDir = await Directory('$base/ws').create();
      final missingFile = '${wsDir.path}/compose.yaml';
      final id = 'c' * 64;
      await registry.registerContainers(
        wsDir.path,
        [id],
        composeSources: {
          id: ComposeProjectInput(files: [missingFile], projectName: 'shop'),
        },
      );
      final svc2 = ComposeService(
        bridge: bridge,
        containerService: containerService,
        directoryRegistry: registry,
      );
      expect(
        await svc2.readStaticVolumeReferences(wsDir.path, 'shop', 'data', 'v'),
        isNull,
      );
    });

    test('downProject(path:, removeVolumes: true) skips its own Compose lock but still blocks other guards', () async {
      const engineId = 'engine-compose';
      Future<
        ({
          String base,
          String dirId,
          DirectoryRegistry registry,
          _ComposeGuardBridge downBridge,
          ProjectService projects,
          ComposeService svc,
          ComposeProjectInput input,
          String shopVolId,
          Future<String> Function(String project, String name, String member)
          registerReleasedVolume,
        })
      >
      createEnv(String suffix) async {
        final root = await Directory.systemTemp.createTemp(
          'gcm-compose-lock-$suffix-',
        );
        addTearDown(() => root.delete(recursive: true));
        final base = await root.resolveSymbolicLinks();
        final composeFile = File('$base/compose.yaml')
          ..writeAsStringSync(
            'name: shop\nservices:\n  web:\n    image: shop:v1\n',
          );
        final registry = DirectoryRegistry(File('$base/registry.json'));
        final downBridge = _ComposeGuardBridge();
        final containers = ContainerService(bridge: downBridge);
        addTearDown(containers.dispose);
        final images = ImageService(bridge: downBridge);
        final projects = ProjectService(
          cli: BridgeProjectCli(downBridge),
          containerService: containers,
          imageService: images,
          directoryRegistry: registry,
          resourceDirectory: '$base/resources',
          readComposeVolumeReferences: (_, _, _, _) async => const <String>[],
        );
        final svc = ComposeService(
          bridge: downBridge,
          containerService: containers,
          directoryRegistry: registry,
          projectService: projects,
        );
        final dirId = (await registry.directoryIdentity(base))!;
        Future<String> registerReleasedVolume(
          String project,
          String name,
          String member,
        ) async {
          final row = <String, Object?>{
            'Name': name,
            'Driver': 'local',
            'Scope': 'local',
            'Mountpoint': '/var/lib/docker/volumes/$name/_data',
            'CreatedAt': '2026-11-01T00:00:00Z',
            'Labels': <String, String>{
              'com.docker.compose.project': project,
              'com.docker.compose.volume': 'data',
            },
            'Options': null,
          };
          downBridge.volumes[name] = row;
          final fingerprint = dockerVolumeIdentity(row, engineId)!;
          await registry.registerContainers(
            base,
            [member],
            volumes: {fingerprint: name},
          );
          await registry.reclaimRetainedContainer(
            base,
            member,
            planId: 'b-release-$project',
            reference: '$project-web-1',
            source: RetainedCleanupSource.manual,
            time: DateTime.utc(2026, 11, 2),
            expectedDirectoryIdentity: dirId,
            workspaceKind: 'container',
            reclaim: (_, _, beforeDelete) async {
              await beforeDelete(
                engineId: engineId,
                workspaceVolumes: [
                  <String, Object?>{
                    'reference': name,
                    'identity': fingerprint,
                    'composeProject': project,
                    'composeVolumeRole': 'data',
                  },
                ],
              );
              return (
                status: RetainedCleanupStatus.deleted,
                reason: 'absenceVerified',
              );
            },
          );
          return fingerprint;
        }

        final shopVolId = await registerReleasedVolume(
          'shop',
          'shop_data',
          '1' * 64,
        );
        final input = ComposeProjectInput(
          files: [composeFile.path],
          projectName: 'shop',
        );
        return (
          base: base,
          dirId: dirId,
          registry: registry,
          downBridge: downBridge,
          projects: projects,
          svc: svc,
          input: input,
          shopVolId: shopVolId,
          registerReleasedVolume: registerReleasedVolume,
        );
      }

      const nameConfig = BridgeCommandResult(
        exitCode: 0,
        stdout: '{"name":"shop"}',
        stderr: '',
      );

      // (a) Managed downProject succeeds without self-blocking on its own lock.
      final okEnv = await createEnv('ok');
      okEnv.downBridge.composeRunScript = const [nameConfig];
      final result = await okEnv.svc.downProject(
        okEnv.input,
        path: okEnv.base,
        removeVolumes: true,
      );
      expect(result.exitCode, 0);
      expect(
        okEnv.downBridge.calls.any(
          (call) =>
              call.startsWith('composeRun ') && call.contains('down --volumes'),
        ),
        isTrue,
      );

      // (b1) Unmanaged downProject (path == null) does NOT skip an active shop lock.
      final lockEnv = await createEnv('unmanaged');
      final lockAcquired = Completer<void>();
      final releaseLock = Completer<void>();
      final holder = lockEnv.registry.withComposeProjectLock('shop', () async {
        lockAcquired.complete();
        await releaseLock.future;
      });
      await lockAcquired.future;
      try {
        await expectLater(
          lockEnv.svc.downProject(lockEnv.input, removeVolumes: true),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );
      } finally {
        releaseLock.complete();
        await holder;
      }

      // (b2) A different Compose project's busy lock still blocks.
      final otherEnv = await createEnv('other-lock');
      await otherEnv.registerReleasedVolume('other', 'other_data', '2' * 64);
      final otherAcquired = Completer<void>();
      final releaseOther = Completer<void>();
      final otherHolder = otherEnv.registry.withComposeProjectLock(
        'other',
        () async {
          otherAcquired.complete();
          await releaseOther.future;
        },
      );
      await otherAcquired.future;
      try {
        otherEnv.downBridge.composeRunScript = const [nameConfig];
        await expectLater(
          otherEnv.svc.downProject(
            otherEnv.input,
            path: otherEnv.base,
            removeVolumes: true,
          ),
          throwsA(
            isA<GcmException>().having(
              (e) => e.code,
              'code',
              GcmErrorCode.conflict,
            ),
          ),
        );
      } finally {
        releaseOther.complete();
        await otherHolder;
      }

      // (b3) Real pendingIntent still blocks.
      final intentEnv = await createEnv('intent');
      await intentEnv.registry.createIntent(
        operationId: 'op-pending-1',
        directory: intentEnv.base,
        businessName: 'web',
        runtimeName: 'shop-web-1',
      );
      intentEnv.downBridge.composeRunScript = const [nameConfig];
      await expectLater(
        intentEnv.svc.downProject(
          intentEnv.input,
          path: intentEnv.base,
          removeVolumes: true,
        ),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );

      // (b4) longTermRetention still blocks.
      final retainEnv = await createEnv('retain');
      await retainEnv.registry.setCleanupPolicy(
        retainEnv.base,
        expectedIdentity: retainEnv.dirId,
        longTermRetention: true,
      );
      retainEnv.downBridge.composeRunScript = const [nameConfig];
      await expectLater(
        retainEnv.svc.downProject(
          retainEnv.input,
          path: retainEnv.base,
          removeVolumes: true,
        ),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );

      // (b5) deletePending volume record still blocks.
      final deleteEnv = await createEnv('delete-pending');
      await deleteEnv.registry.reclaimRetainedContainer(
        deleteEnv.base,
        'docker:${deleteEnv.shopVolId}',
        planId: 'vol-delete-1',
        reference: 'shop_data',
        source: RetainedCleanupSource.manual,
        time: DateTime.utc(2026, 11, 3),
        expectedDirectoryIdentity: deleteEnv.dirId,
        workspaceKind: 'volume',
        volumeTarget: <String, Object?>{
          'id': 'docker:${deleteEnv.shopVolId}',
          'identity': deleteEnv.shopVolId,
          'kind': 'volume',
          'engine': 'docker',
          'reference': 'shop_data',
        },
        reclaim: (_, _, beforeDelete) async {
          await beforeDelete(engineId: engineId);
          return (
            status: RetainedCleanupStatus.pending,
            reason: 'stillPresent',
          );
        },
      );
      deleteEnv.downBridge.composeRunScript = const [nameConfig];
      await expectLater(
        deleteEnv.svc.downProject(
          deleteEnv.input,
          path: deleteEnv.base,
          removeVolumes: true,
        ),
        throwsA(
          isA<GcmException>().having(
            (e) => e.code,
            'code',
            GcmErrorCode.conflict,
          ),
        ),
      );

      // (b6) keep image still blocks when removeImages is also requested.
      final keepEnv = await createEnv('keep');
      final keptId = 'sha256:${'f' * 64}';
      keepEnv.downBridge.images = [
        <String, Object?>{
          'reference': 'shop:v1',
          'digest': keptId,
          'repoDigests': <String>[],
        },
      ];
      keepEnv.downBridge.imageInspectResponses['shop:v1'] = <String, Object?>{
        ...keepEnv.downBridge.images.single,
        'config': const <String, Object?>{
          'labels': <String, String>{'com.ghost233.project': 'shop'},
        },
      };
      await keepEnv.projects.recordProjectResource(
        project: 'shop',
        kind: 'image',
        reference: 'shop:v1',
        purpose: 'keep runtime',
        keep: true,
      );
      keepEnv.downBridge.composeRunScript = <BridgeCommandResult>[
        nameConfig,
        const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"name":"shop","services":{"web":{"image":"shop:v1"}}}',
          stderr: '',
        ),
      ];
      await expectLater(
        keepEnv.svc.downProject(
          keepEnv.input,
          path: keepEnv.base,
          removeVolumes: true,
          removeImages: 'all',
        ),
        throwsA(
          isA<GcmException>()
              .having((e) => e.code, 'code', GcmErrorCode.conflict)
              .having((e) => e.message, 'message', contains('images')),
        ),
      );
    });
  });
}

class _ComposeGuardBridge extends FakeContainerBridge {
  _ComposeGuardBridge() {
    statusResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"ID":"engine-compose"}',
      stderr: '',
    );
  }

  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    if (arguments case ['volume', 'ls', '--quiet']) {
      return BridgeCommandResult(
        exitCode: 0,
        stdout: volumes.keys.join('\n'),
        stderr: '',
      );
    }
    if (arguments case ['volume', 'inspect', ...final names]) {
      return BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode([for (final name in names) ?volumes[name]]),
        stderr: '',
      );
    }
    if (arguments case ['container', 'ls', '--all', '--quiet', '--no-trunc']) {
      return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
    }
    return super.cliRun(arguments, timeout: timeout);
  }
}
