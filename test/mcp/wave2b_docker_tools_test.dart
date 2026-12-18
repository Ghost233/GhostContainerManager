import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/mcp/tool_catalog.dart';
import 'package:ghost_container_manager/mcp/tool_registry.dart';
import 'package:ghost_container_manager/mcp/tools/catalog_tools.dart';
import 'package:ghost_container_manager/services/compose_project_input.dart';
import 'package:ghost_container_manager/services/compose_service.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/mount_service.dart';
import 'package:ghost_container_manager/services/network_service.dart';
import 'package:ghost_container_manager/services/project_build_log_store.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/resource_protection.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

import '../services/container_service_test.dart' show snapshotPayload;

class _SpyMountService extends MountService {
  _SpyMountService({required super.containerService, super.bridge});

  final List<ReadResourceProtection?> deleteProtections = [];
  final List<ReadResourceProtection?> pruneProtections = [];
  ReadResourceProtection? overrideProtection;

  @override
  Future<void> deleteVolume(
    String name, {
    bool force = false,
    ReadResourceProtection? readProtection,
  }) {
    deleteProtections.add(readProtection);
    return super.deleteVolume(
      name,
      force: force,
      readProtection: overrideProtection ?? readProtection,
    );
  }

  @override
  Future<VolumePruneResult> pruneVolumes({
    bool all = false,
    List<String> filters = const <String>[],
    ReadResourceProtection? readProtection,
  }) {
    pruneProtections.add(readProtection);
    return super.pruneVolumes(
      all: all,
      filters: filters,
      readProtection: overrideProtection ?? readProtection,
    );
  }
}

class _NoopProjectCli implements ProjectCli {
  @override
  Future<BridgeCommandResult> run(
    List<String> args, {
    Duration? timeout,
  }) async {
    if (args.contains('--quiet')) {
      return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
    }
    return const BridgeCommandResult(exitCode: 0, stdout: '[]', stderr: '');
  }

  @override
  ProjectCliProcess start(List<String> args) => _NoopProjectCliProcess();
}

class _NoopProjectCliProcess implements ProjectCliProcess {
  @override
  Stream<String> get stdoutLines => const Stream.empty();

  @override
  Stream<String> get stderrLines => const Stream.empty();

  @override
  Future<int> get exitCode => Future.value(0);

  @override
  void terminate() {}
}

class _MemoryBuildLogStore implements ProjectBuildLogStore {
  @override
  Future<String> write({
    required String project,
    required String imageName,
    required String dockerfile,
    required String stage,
    required String reason,
    required String logTail,
  }) async => '/memory/$project-$imageName.log';

  @override
  Future<String?> readLatest({
    required String project,
    required String imageName,
  }) async => null;
}

Map<String, Object?> _containerWithDockerId(
  String id,
  String dockerId, {
  String status = 'running',
  Map<String, String> labels = const <String, String>{},
}) {
  final payload = snapshotPayload(id: id, status: status, labels: labels);
  final config = payload['configuration']! as Map<String, Object?>;
  final docker = <String, Object?>{
    'Id': dockerId,
    'Name': '/$id',
    'State': <String, Object?>{
      'Status': status == 'running' ? 'running' : 'exited',
      'Running': status == 'running',
      'Paused': false,
    },
  };
  config['docker'] = docker;
  payload['docker'] = docker;
  return payload;
}

void main() {
  late Directory tempDir;
  late String rootPath;
  late FakeContainerBridge bridge;
  late DirectoryRegistry directoryRegistry;
  late ImageDeletionAudit deletionAudit;
  late SystemService systemService;
  late ContainerService containerService;
  late ImageService imageService;
  late _SpyMountService mountService;
  late NetworkService networkService;
  late ProjectService projectService;
  late ComposeService composeService;
  late GcmMcpServer server;
  late McpClient client;

  void expectContentParity(CallToolResult result) {
    final structured = result.structuredContent;
    expect(structured, isNotNull);
    final text = (result.content.single as TextContent).text;
    final encoded = jsonEncode(structured);
    expect(text, contains(encoded));
  }

  Future<CallToolResult> queryTool(
    String tool, [
    Map<String, Object?> arguments = const <String, Object?>{},
  ]) async {
    final result = await client.callTool(
      CallToolRequest(
        name: 'gcm_query',
        arguments: <String, Object?>{'tool': tool, 'arguments': arguments},
      ),
    );
    expectContentParity(result);
    return result;
  }

  Future<CallToolResult> callTool(
    String tool, [
    Map<String, Object?> arguments = const <String, Object?>{},
  ]) async {
    final result = await client.callTool(
      CallToolRequest(
        name: 'gcm_call',
        arguments: <String, Object?>{'tool': tool, 'arguments': arguments},
      ),
    );
    expectContentParity(result);
    return result;
  }

  Future<CallToolResult> helpTool([
    Map<String, Object?> arguments = const <String, Object?>{},
  ]) async {
    final result = await client.callTool(
      CallToolRequest(name: 'gcm_help', arguments: arguments),
    );
    expectContentParity(result);
    return result;
  }

  setUp(() async {
    final base = await Directory('.tooling').create(recursive: true);
    tempDir = await base.createTemp('gcm-w2b-mcp-');
    rootPath = await tempDir.resolveSymbolicLinks();
    bridge = FakeContainerBridge()
      ..statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout:
            '{"ID":"engine-w2b-1","Name":"orbstack","ServerVersion":"28.1.0",'
            '"OperatingSystem":"Ubuntu 24.04","OSType":"linux",'
            '"Architecture":"aarch64","KernelVersion":"6.12.0",'
            '"NCPU":8,"MemTotal":17179869184,"Driver":"overlayfs",'
            '"DockerRootDir":"/var/lib/docker",'
            '"Containers":2,"ContainersRunning":1,"ContainersPaused":0,'
            '"ContainersStopped":1,"Images":3}',
        stderr: '',
      )
      ..contextShowResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'orbstack\n',
        stderr: '',
      )
      ..composeVersionResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"version":"v2.32.4"}',
        stderr: '',
      )
      ..composeHelpResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'Usage: docker compose\nCommands:\n  up\n  down\n  build\n',
        stderr: '',
      );
    directoryRegistry = DirectoryRegistry(File('$rootPath/registry.json'));
    deletionAudit = ImageDeletionAudit(File('$rootPath/audit.db'));
    systemService = SystemService(bridge: bridge);
    containerService = ContainerService(bridge: bridge);
    addTearDown(containerService.dispose);
    imageService = ImageService(bridge: bridge, deletionAudit: deletionAudit);
    mountService = _SpyMountService(
      containerService: containerService,
      bridge: bridge,
    );
    networkService = NetworkService(
      bridge: bridge,
      containerService: containerService,
    );
    projectService = ProjectService(
      cli: _NoopProjectCli(),
      containerService: containerService,
      imageService: imageService,
      buildLogStore: _MemoryBuildLogStore(),
      resourceDirectory: '$rootPath/resources',
      directoryRegistry: directoryRegistry,
    );
    composeService = ComposeService(
      bridge: bridge,
      containerService: containerService,
      directoryRegistry: directoryRegistry,
      projectService: projectService,
    );
    server = GcmMcpServer(
      systemService: systemService,
      containerService: containerService,
      imageService: imageService,
      mountService: mountService,
      networkService: networkService,
      composeService: composeService,
      projectService: projectService,
      port: 0,
      enableJsonResponse: true,
    );
    await server.start();
    client = McpClient(
      const Implementation(name: 'wave2b-test', version: '1'),
      options: const McpClientOptions(protocolVersion: '2025-06-18'),
    );
    await client.connect(
      StreamableHttpClientTransport(
        Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
      ),
    );
  });

  tearDown(() async {
    await client.close();
    await server.stop();
    deletionAudit.close();
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  test('entry surface stays 3 and catalogRevision is deterministic', () async {
    final listed = await client.listTools();
    expect(listed.tools.map((t) => t.name).toSet(), const <String>{
      'gcm_help',
      'gcm_query',
      'gcm_call',
    });

    final firstHelp = await helpTool();
    final secondHelp = await helpTool(<String, Object?>{'domain': 'system'});
    final rev1 = firstHelp.structuredContent!['catalogRevision'] as String;
    final rev2 = secondHelp.structuredContent!['catalogRevision'] as String;
    expect(rev1, matches(RegExp(r'^[0-9a-f]{12}$')));
    expect(rev2, rev1);
    expect(GcmToolRegistry().catalogRevision, rev1);
    // 124 total minus registry(3) and kubernetes(23) not wired in this fixture.
    expect(firstHelp.structuredContent!['totalTools'], 98);
    expect(kToolCatalog, hasLength(124));
  });

  test('system_status enrichment and graceful fallback', () async {
    final res = await queryTool('system_status');
    expect(res.isError, isNot(true));
    final data = res.structuredContent!;
    expect(data['ready'], isTrue);
    expect(data['engineId'], 'engine-w2b-1');
    expect(data['context'], 'orbstack');
    expect(data['composeVersion'], 'v2.32.4');
    final engine = data['engine'] as Map<String, Object?>;
    expect(engine['os'], 'Ubuntu 24.04');
    expect(engine['architecture'], 'aarch64');
    expect(engine['ncpu'], 8);
    expect(engine['memTotal'], 17179869184);
    expect(engine['driver'], 'overlayfs');
    expect((data['compose'] as Map)['installed'], isTrue);

    // Minimal docker info without extended fields and failing context/compose.
    bridge
      ..statusResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"ContainersRunning":0,"Containers":0,"Images":0}',
        stderr: '',
      )
      ..contextShowResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'unsupported',
      )
      ..composeVersionResult = const BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'missing',
      );
    final minimal = await queryTool('system_status');
    expect(minimal.isError, isNot(true));
    final minData = minimal.structuredContent!;
    expect(minData['ready'], isTrue);
    expect(minData.containsKey('context'), isFalse);
    expect(minData.containsKey('composeVersion'), isFalse);
    expect(minData.containsKey('engine'), isFalse);
    expect(minData.containsKey('engineId'), isFalse);
  });

  test('system_df breakdown, verbose mode, failure fallback, and no-project wiring', () async {
    bridge.diskUsageResult = const BridgeCommandResult(
      exitCode: 0,
      stdout:
          '{"Type":"Images","TotalCount":"4","Active":"2","Size":"100MB","Reclaimable":"40MB (40%)"}\n'
          '{"Type":"Containers","TotalCount":"2","Active":"1","Size":"10MB","Reclaimable":"2MB (20%)"}\n'
          '{"Type":"Local Volumes","TotalCount":"3","Active":"1","Size":"50MB","Reclaimable":"10MB (20%)"}\n'
          '{"Type":"Build Cache","TotalCount":"5","Active":"0","Size":"20MB","Reclaimable":"20MB"}\n',
      stderr: '',
    );
    final df = await queryTool('system_df');
    expect(df.isError, isNot(true));
    final data = df.structuredContent!;
    expect(data['available'], isTrue);
    expect(data['imagesBytes'], isA<int>());
    expect(data['containersBytes'], isA<int>());
    expect(data['volumesBytes'], isA<int>());
    expect(data['buildCacheBytes'], isA<int>());
    expect(
      data['totalBytes'],
      (data['imagesBytes']! as int) +
          (data['containersBytes']! as int) +
          (data['volumesBytes']! as int) +
          (data['buildCacheBytes']! as int),
    );
    expect(data['reclaimableBytes'], data['totalReclaimableBytes']);
    expect(data['reclaimableBytes'], greaterThan(0));
    expect((data['images'] as Map)['totalCount'], 4);
    expect((data['containers'] as Map)['active'], 1);
    expect((data['volumes'] as Map)['totalCount'], 3);
    expect((data['buildCache'] as Map)['totalCount'], 5);
    expect(data['entries'], hasLength(4));

    // Verbose object response.
    bridge.diskUsageResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '{"Images":[{"Repository":"alpine"}],"Volumes":[]}',
      stderr: '',
    );
    final verbose = await queryTool('system_df', <String, Object?>{
      'verbose': true,
    });
    expect(verbose.isError, isNot(true));
    expect(verbose.structuredContent!['available'], isTrue);
    expect(verbose.structuredContent!['verbose'], isTrue);
    expect(
      (verbose.structuredContent!['raw'] as Map)['Images'],
      isA<List<Object?>>(),
    );
    expect(bridge.calls, contains('systemDiskUsage verbose'));

    // Empty / failing response -> available: false without isError.
    bridge.diskUsageResult = const BridgeCommandResult(
      exitCode: 0,
      stdout: '[]',
      stderr: '',
    );
    final empty = await queryTool('system_df');
    expect(empty.isError, isNot(true));
    expect(empty.structuredContent!['available'], isFalse);

    bridge.diskUsageResult = const BridgeCommandResult(
      exitCode: 1,
      stdout: '',
      stderr: 'daemon unreachable',
    );
    final failed = await queryTool('system_df');
    expect(failed.isError, isNot(true));
    expect(failed.structuredContent!['available'], isFalse);

    // Always registered even without projectService.
    final minimalRegistry = buildBusinessToolRegistry(
      systemService: systemService,
      containerService: containerService,
    );
    expect(minimalRegistry.tools.containsKey('system_df'), isTrue);
  });

  test(
    'system_info, system_context_list, system_prune, system_builder_prune',
    () async {
      final info = await queryTool('system_info');
      expect(info.isError, isNot(true));
      expect(info.structuredContent!['context'], 'orbstack');
      expect(info.structuredContent!['composeVersion'], 'v2.32.4');
      expect((info.structuredContent!['engine'] as Map)['cpus'], 8);

      bridge.contextsResult = const BridgeCommandResult(
        exitCode: 0,
        stdout:
            '{"Name":"zeta","Current":false,"Description":"remote","DockerEndpoint":"ssh://z"}\n'
            '{"Name":"orbstack","Current":true,"Description":"local","DockerEndpoint":"unix:///orb.sock"}\n',
        stderr: '',
      );
      final contexts = await queryTool('system_context_list', <String, Object?>{
        'limit': 1,
        'offset': 0,
      });
      expect(contexts.isError, isNot(true));
      expect(contexts.structuredContent!['total'], 2);
      expect(contexts.structuredContent!['hasMore'], isTrue);
      expect(
        ((contexts.structuredContent!['contexts'] as List).single
            as Map)['name'],
        'orbstack',
      );

      bridge.systemPruneResult = const BridgeCommandResult(
        exitCode: 0,
        stdout:
            'Deleted Containers:\nc1\n\nDeleted Networks:\nn1\n\n'
            'Total reclaimed space: 10MB\n',
        stderr: '',
      );
      final pruned = await callTool('system_prune', <String, Object?>{
        'all': true,
        'volumes': false,
        'filters': <String>['until=24h'],
      });
      expect(pruned.isError, isNot(true));
      expect(pruned.structuredContent!['deletedContainers'], <String>['c1']);
      expect(pruned.structuredContent!['deletedNetworks'], <String>['n1']);
      expect(bridge.systemPruneRequests.single, <String, Object?>{
        'all': true,
        'volumes': false,
        'filters': <String>['until=24h'],
      });

      bridge.builderPruneResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'Deleted build cache objects:\nbc1\n\nTotal: 5MB\n',
        stderr: '',
      );
      final bPruned = await callTool('system_builder_prune', <String, Object?>{
        'all': true,
      });
      expect(bPruned.isError, isNot(true));
      expect(bPruned.structuredContent!['deletedCaches'], <String>['bc1']);
      expect(bridge.builderPruneRequests.single['all'], isTrue);
    },
  );

  test(
    'container new ops, kill SIGKILL, and create port/mount validation',
    () async {
      final fullId = '1' * 64;
      bridge.containers = <Map<String, Object?>>[
        _containerWithDockerId('web', fullId, status: 'running'),
        _containerWithDockerId(
          'old',
          '2' * 64,
          status: 'stopped',
          labels: const <String, String>{'env': 'tmp'},
        ),
      ];

      final paused = await callTool('container_pause', <String, Object?>{
        'id': 'web',
        'dockerId': fullId,
      });
      expect(paused.isError, isNot(true));
      expect(paused.structuredContent, <String, Object?>{
        'id': 'web',
        'paused': true,
      });
      expect(bridge.calls, contains('containerPause:$fullId'));

      final unpaused = await callTool('container_unpause', <String, Object?>{
        'id': 'web',
        'dockerId': fullId,
      });
      expect(unpaused.isError, isNot(true));
      expect(unpaused.structuredContent!['paused'], isFalse);
      expect(bridge.calls, contains('containerUnpause:$fullId'));

      bridge.containerTopResults['web'] = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'PID USER COMMAND\n1 root nginx\n',
        stderr: '',
      );
      final top = await queryTool('container_top', <String, Object?>{
        'id': 'web',
        'psArgs': <String>['-o', 'pid,user,comm'],
      });
      expect(top.isError, isNot(true));
      expect(top.structuredContent!['titles'], <String>[
        'PID',
        'USER',
        'COMMAND',
      ]);
      expect(bridge.containerTopRequests.single.psArgs, <String>[
        '-o',
        'pid,user,comm',
      ]);

      bridge.containerDiffResults['web'] = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'A /tmp/new\nC /etc/conf\nD /tmp/gone\n',
        stderr: '',
      );
      final diff = await queryTool('container_diff', <String, Object?>{
        'id': 'web',
      });
      expect(diff.isError, isNot(true));
      expect(diff.structuredContent!['changes'], <Map<String, Object?>>[
        <String, Object?>{'kind': 'added', 'code': 'A', 'path': '/tmp/new'},
        <String, Object?>{'kind': 'modified', 'code': 'C', 'path': '/etc/conf'},
        <String, Object?>{'kind': 'deleted', 'code': 'D', 'path': '/tmp/gone'},
      ]);

      final cpEntry = catalogEntryByName('container_cp')!;
      expect(cpEntry.annotations.readOnlyHint, isFalse);
      expect(cpEntry.annotations.destructiveHint, isTrue);

      final cpFrom = await callTool('container_cp', <String, Object?>{
        'id': 'web',
        'direction': 'from',
        'containerPath': '/app/out.txt',
        'hostPath': '/tmp/out.txt',
        'archive': true,
        'followLink': true,
        'dockerId': fullId,
      });
      expect(cpFrom.isError, isNot(true));
      expect(cpFrom.structuredContent!['copied'], isTrue);

      final cpTo = await callTool('container_cp', <String, Object?>{
        'id': 'web',
        'direction': 'to',
        'containerPath': '/app/in.txt',
        'hostPath': '/tmp/in.txt',
      });
      expect(cpTo.isError, isNot(true));
      expect(bridge.copyRequests, hasLength(2));
      expect(bridge.copyRequests[0]['direction'], 'from');
      expect(bridge.copyRequests[0]['id'], fullId);
      expect(bridge.copyRequests[0]['archive'], isTrue);
      expect(bridge.copyRequests[1]['direction'], 'to');

      final badCp = await callTool('container_cp', <String, Object?>{
        'id': 'web',
        'direction': 'from',
        'containerPath': '/app/a',
        'hostPath': 'relative/path',
      });
      expect(badCp.isError, isTrue);
      expect(
        (badCp.structuredContent!['error'] as Map)['code'],
        'INVALID_ARGUMENT',
      );

      final killed = await callTool('container_kill', <String, Object?>{
        'id': 'web',
        'signal': 'SIGKILL',
      });
      expect(killed.isError, isNot(true));
      expect(bridge.killRequests.last['signal'], 'KILL');

      final renamed = await callTool('container_rename', <String, Object?>{
        'id': 'web',
        'newName': 'web-v2',
        'dockerId': fullId,
      });
      expect(renamed.isError, isNot(true));
      expect(renamed.structuredContent!['newName'], 'web-v2');
      expect(bridge.renameRequests.single, <String, Object?>{
        'id': fullId,
        'newName': 'web-v2',
      });

      final pruned = await callTool('container_prune', <String, Object?>{
        'labelFilter': 'env=tmp',
      });
      expect(pruned.isError, isNot(true));
      expect(pruned.structuredContent!['deletedIds'], <String>['2' * 64]);
      expect(bridge.containerPruneRequests.single, <String>['label=env=tmp']);

      // container_create port bindings and bind/volume/tmpfs mounts.
      final created = await callTool('container_create', <String, Object?>{
        'name': 'svc',
        'image': 'alpine:3.20',
        'ports': <Object?>[
          '127.0.0.1:8080:80',
          '[::1]:8443:443/udp',
          <String, Object?>{
            'hostIp': '127.0.0.1',
            'host': 9000,
            'container': 90,
          },
          <String, Object?>{'hostIp': '::1', 'host': 9001, 'container': 91},
          <String, Object?>{'host': 7000, 'container': 70},
        ],
        'mounts': <Map<String, Object?>>[
          <String, Object?>{'source': '/tmp/host', 'target': '/data'},
          <String, Object?>{
            'type': 'bind',
            'source': '/tmp/ro',
            'target': '/ro',
            'readonly': true,
          },
          <String, Object?>{
            'type': 'volume',
            'source': 'pgdata',
            'target': '/var/lib/pg',
          },
          <String, Object?>{
            'type': 'tmpfs',
            'target': '/tmp/cache',
            'readonly': true,
          },
        ],
      });
      expect(
        created.isError,
        isNot(true),
        reason: '${created.structuredContent}',
      );
      expect(bridge.createRequests.single['ports'], <String>[
        '127.0.0.1:8080:80',
        '[::1]:8443:443/udp',
        '127.0.0.1:9000:90/tcp',
        '[::1]:9001:91/tcp',
        '7000:70/tcp',
      ]);
      expect(bridge.createRequests.single['mounts'], <Map<String, Object?>>[
        <String, Object?>{
          'source': '/tmp/host',
          'target': '/data',
          'readonly': false,
        },
        <String, Object?>{
          'type': 'bind',
          'source': '/tmp/ro',
          'target': '/ro',
          'readonly': true,
        },
        <String, Object?>{
          'type': 'volume',
          'source': 'pgdata',
          'target': '/var/lib/pg',
          'readonly': false,
        },
        <String, Object?>{
          'type': 'tmpfs',
          'target': '/tmp/cache',
          'readonly': true,
        },
      ]);

      for (final invalidArgs in <Map<String, Object?>>[
        <String, Object?>{
          'image': 'alpine:3.20',
          'ports': <Object?>['999.0.0.1:80:80'],
        },
        <String, Object?>{
          'image': 'alpine:3.20',
          'ports': <Object?>[
            <String, Object?>{'hostIp': '   ', 'host': 80, 'container': 80},
          ],
        },
        <String, Object?>{
          'image': 'alpine:3.20',
          'mounts': <Object?>[
            <String, Object?>{'type': 'bind', 'target': '/data'},
          ],
        },
        <String, Object?>{
          'image': 'alpine:3.20',
          'mounts': <Object?>[
            <String, Object?>{'type': 'invalid', 'target': '/data'},
          ],
        },
      ]) {
        final bad = await callTool('container_create', invalidArgs);
        expect(bad.isError, isTrue, reason: '$invalidArgs');
        expect(
          (bad.structuredContent!['error'] as Map)['code'],
          'INVALID_ARGUMENT',
        );
      }
    },
  );

  test(
    'image_build, tag, push, inspect raw, history, prune, deletion_audit',
    () async {
      bridge.imageBuildResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'Successfully built abc\n',
        stderr: '',
      );
      final built = await callTool('image_build', <String, Object?>{
        'contextDir': '/tmp/ctx',
        'dockerfile': 'Dockerfile.prod',
        'tag': 'demo:v1',
        'buildArgs': <String, String>{'ENV': 'prod'},
        'target': 'runtime',
        'noCache': true,
        'platform': 'linux/arm64',
        'timeoutSeconds': 300,
      });
      expect(built.isError, isNot(true));
      expect(built.structuredContent!['tag'], 'demo:v1');
      expect(bridge.imageBuildRequests.single['noCache'], isTrue);
      expect(
        bridge.imageBuildRequests.single['timeout'],
        const Duration(seconds: 300),
      );

      final tagged = await callTool('image_tag', <String, Object?>{
        'source': 'demo:v1',
        'target': 'demo:latest',
      });
      expect(tagged.isError, isNot(true));
      expect(tagged.structuredContent!['tagged'], isTrue);
      expect(bridge.imageTagRequests.single.target, 'demo:latest');

      final pushed = await callTool('image_push', <String, Object?>{
        'reference': 'demo:latest',
        'timeoutSeconds': 120,
      });
      expect(pushed.isError, isNot(true));
      expect(bridge.imagePushCalls, <String>['demo:latest']);
      expect(
        catalogEntryByName('image_push')!.annotations.openWorldHint,
        isTrue,
      );

      bridge.imageInspectRawResults['demo:v1'] = BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode(<Map<String, Object?>>[
          <String, Object?>{
            'Id': 'sha256:${'a' * 64}',
            'Os': 'linux',
            'Architecture': 'arm64',
            'Size': 2048,
            'RootFS': <String, Object?>{
              'Layers': <String>['sha256:1', 'sha256:2'],
            },
            'Config': <String, Object?>{
              'Env': <String>['FOO=bar'],
              'Cmd': <String>['/bin/app'],
              'Labels': <String, String>{'app': 'demo'},
            },
          },
        ]),
        stderr: '',
      );
      final inspected = await queryTool('image_inspect', <String, Object?>{
        'reference': 'demo:v1',
      });
      expect(inspected.isError, isNot(true));
      final img = inspected.structuredContent!['image'] as Map<String, Object?>;
      expect(img['layers'], 2);
      expect(img['platforms'], <String>['linux/arm64']);
      expect((img['config'] as Map)['env'], <String>['FOO=bar']);
      expect(
        (inspected.structuredContent!['raw'] as Map)['Architecture'],
        'arm64',
      );
      expect(bridge.calls, contains('imageInspectRaw:demo:v1'));

      bridge.imageHistoryResults['demo:v1'] = const BridgeCommandResult(
        exitCode: 0,
        stdout: '{"ID":"sha256:111","CreatedBy":"ADD rootfs /","Size":"1MB","Tags":["demo:v1"]}\n',
        stderr: '',
      );
      final history = await queryTool('image_history', <String, Object?>{
        'reference': 'demo:v1',
      });
      expect(history.isError, isNot(true));
      expect((history.structuredContent!['layers'] as List), hasLength(1));

      // image_deletion_audit supports source filter and includeEngineId.
      deletionAudit.record(
        source: ImageDeletionSource.ui,
        project: 'p1',
        reference: 'demo:old',
        imageId: 'sha256:${'b' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
        engineId: 'engine-w2b-1',
      );
      deletionAudit.record(
        source: ImageDeletionSource.mcp,
        project: 'p1',
        reference: 'demo:older',
        imageId: 'sha256:${'c' * 64}',
        reason: 'eligible',
        result: ImageDeletionResult.deleted,
        engineId: 'engine-w2b-1',
      );
      final audit = await queryTool('image_deletion_audit', <String, Object?>{
        'source': 'ui',
        'includeEngineId': true,
      });
      expect(audit.isError, isNot(true));
      final entries = audit.structuredContent!['entries'] as List<Object?>;
      expect(entries, hasLength(1));
      expect((entries.single! as Map)['source'], 'ui');
      expect((entries.single! as Map)['engineId'], 'engine-w2b-1');

      // image_prune success.
      bridge.imagePruneResult = const BridgeCommandResult(
        exitCode: 0,
        stdout: 'Deleted Images:\nuntagged: old:1\ndeleted: sha256:dead\n\nTotal reclaimed space: 3MB\n',
        stderr: '',
      );
      final pruned = await callTool('image_prune', <String, Object?>{
        'all': false,
        'filters': <String>['until=1h'],
      });
      expect(pruned.isError, isNot(true));
      expect(pruned.structuredContent!['untagged'], <String>['old:1']);
      expect(pruned.structuredContent!['deleted'], <String>['sha256:dead']);
    },
  );

  test('image_prune surfaces ImageDeletionBlocked(keep) cleanly', () async {
    final localBridge = FakeContainerBridge();
    final keptId = 'sha256:${'f' * 64}';
    localBridge.images = <Map<String, Object?>>[
      <String, Object?>{'reference': keptId, 'digest': keptId},
    ];
    final localImages = ImageService(bridge: localBridge)
      ..bindImageRetention(
        (_, imageId) async => (keep: imageId == keptId, project: 'demo'),
      );
    final localContainers = ContainerService(bridge: localBridge);
    addTearDown(localContainers.dispose);
    final localServer = GcmMcpServer(
      systemService: SystemService(bridge: localBridge),
      containerService: localContainers,
      imageService: localImages,
      port: 0,
      enableJsonResponse: true,
    );
    await localServer.start();
    addTearDown(localServer.stop);
    final localClient = McpClient(
      const Implementation(name: 'keep-test', version: '1'),
      options: const McpClientOptions(protocolVersion: '2025-06-18'),
    );
    await localClient.connect(
      StreamableHttpClientTransport(
        Uri.parse('http://127.0.0.1:${localServer.boundPort}/mcp'),
      ),
    );
    addTearDown(localClient.close);

    final blocked = await localClient.callTool(
      const CallToolRequest(
        name: 'gcm_call',
        arguments: <String, Object?>{
          'tool': 'image_prune',
          'arguments': <String, Object?>{},
        },
      ),
    );
    expectContentParity(blocked);
    expect(blocked.isError, isTrue);
    final error = blocked.structuredContent!['error'] as Map<String, Object?>;
    expect(error['code'], 'CONFLICT');
    expect((error['details'] as Map)['reason'], 'keep');
    expect(localBridge.imagePruneRequests, isEmpty);
  });

  test('mount volume CRUD, prune, and readProtection forwarding', () async {
    final created = await callTool('mount_volume_create', <String, Object?>{
      'name': 'app-data',
      'driver': 'local',
      'labels': <String, String>{'tier': 'db'},
      'opts': <String, String>{'type': 'none'},
    });
    expect(created.isError, isNot(true));
    expect(created.structuredContent!['name'], 'app-data');
    expect(bridge.volumeCreateRequests.single['labels'], <String, String>{
      'tier': 'db',
    });

    final inspected = await queryTool('mount_volume_inspect', <String, Object?>{
      'name': 'app-data',
    });
    expect(inspected.isError, isNot(true));
    expect(inspected.structuredContent!['driver'], 'local');

    // Protected volume blocks both delete and prune; verify real callback forwarded.
    mountService.overrideProtection = (_) async =>
        <ResourceKey, ResourceProtection>{
          (kind: 'volume', identity: 'app-data'): const ResourceProtection(
            retained: true,
            reasons: <String>{'keep'},
          ),
        };
    final blockedDel = await callTool('mount_volume_delete', <String, Object?>{
      'name': 'app-data',
    });
    expect(blockedDel.isError, isTrue);
    expect((blockedDel.structuredContent!['error'] as Map)['code'], 'CONFLICT');
    expect(mountService.deleteProtections.last, isNotNull);
    expect(
      await mountService.deleteProtections.last!('volume'),
      isA<Map<ResourceKey, ResourceProtection>>(),
    );
    expect(bridge.deletedVolumes, isEmpty);

    final blockedPrune = await callTool('mount_volume_prune');
    expect(blockedPrune.isError, isTrue);
    expect(
      (blockedPrune.structuredContent!['error'] as Map)['code'],
      'CONFLICT',
    );
    expect(mountService.pruneProtections.last, isNotNull);
    expect(bridge.volumePruneRequests, isEmpty);

    // Unprotected delete & prune succeed.
    mountService.overrideProtection = (_) async => const {};
    final deleted = await callTool('mount_volume_delete', <String, Object?>{
      'name': 'app-data',
      'force': true,
    });
    expect(deleted.isError, isNot(true));
    expect(deleted.structuredContent!['deleted'], isTrue);
    expect(bridge.deletedVolumes.single, (name: 'app-data', force: true));

    await callTool('mount_volume_create', <String, Object?>{'name': 'scratch'});
    final pruned = await callTool('mount_volume_prune', <String, Object?>{
      'all': true,
    });
    expect(pruned.isError, isNot(true));
    expect(pruned.structuredContent!['deletedVolumes'], <String>['scratch']);
    expect(bridge.volumePruneRequests.single['all'], isTrue);

    // Without projectService, readProtection passed to MountService is null.
    final noProjSpy = _SpyMountService(
      containerService: containerService,
      bridge: bridge,
    );
    final noProjRegistry = buildBusinessToolRegistry(
      systemService: systemService,
      containerService: containerService,
      mountService: noProjSpy,
    );
    expect(noProjRegistry.tools.containsKey('mount_volume_prune'), isTrue);
    final noProjServer = GcmMcpServer(
      systemService: systemService,
      containerService: containerService,
      mountService: noProjSpy,
      port: 0,
      enableJsonResponse: true,
    );
    await noProjServer.start();
    addTearDown(noProjServer.stop);
    final noProjClient = McpClient(
      const Implementation(name: 'no-proj-test', version: '1'),
      options: const McpClientOptions(protocolVersion: '2025-06-18'),
    );
    await noProjClient.connect(
      StreamableHttpClientTransport(
        Uri.parse('http://127.0.0.1:${noProjServer.boundPort}/mcp'),
      ),
    );
    addTearDown(noProjClient.close);
    await noProjClient.callTool(
      const CallToolRequest(
        name: 'gcm_call',
        arguments: <String, Object?>{
          'tool': 'mount_volume_prune',
          'arguments': <String, Object?>{},
        },
      ),
    );
    expect(noProjSpy.pruneProtections.single, isNull);
  });

  test('network create, connect, disconnect, delete, and prune', () async {
    final created = await callTool('network_create', <String, Object?>{
      'name': 'backend',
      'driver': 'bridge',
      'subnet': '172.28.0.0/16',
      'gateway': '172.28.0.1',
      'internal': true,
      'labels': <String, String>{'env': 'dev'},
    });
    expect(created.isError, isNot(true));
    final nativeId = created.structuredContent!['nativeId'] as String?;
    expect(nativeId, isNotNull);
    expect(bridge.networkCreateRequests.single['internal'], isTrue);

    final connected = await callTool('network_connect', <String, Object?>{
      'network': 'backend',
      'container': 'web',
      'aliases': <String>[' api '],
    });
    expect(connected.isError, isNot(true));
    expect(connected.structuredContent!['aliases'], <String>['api']);
    expect(bridge.networkConnectRequests.single['aliases'], <String>['api']);

    final disconnected = await callTool('network_disconnect', <String, Object?>{
      'network': 'backend',
      'container': 'web',
      'force': true,
    });
    expect(disconnected.isError, isNot(true));
    expect(bridge.networkDisconnectRequests.single['force'], isTrue);

    // Built-in network delete blocked.
    final builtin = await callTool('network_delete', <String, Object?>{
      'id': 'bridge',
    });
    expect(builtin.isError, isTrue);
    expect((builtin.structuredContent!['error'] as Map)['code'], 'CONFLICT');

    // Mismatched expectedNativeId blocked.
    bridge.networkInspectResults['backend'] = BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode(<Map<String, Object?>>[
        <String, Object?>{
          'Name': 'backend',
          'Id': nativeId,
          'Driver': 'bridge',
          'Scope': 'local',
        },
      ]),
      stderr: '',
    );
    final mismatch = await callTool('network_delete', <String, Object?>{
      'id': 'backend',
      'expectedNativeId': '0' * 64,
    });
    expect(mismatch.isError, isTrue);
    expect((mismatch.structuredContent!['error'] as Map)['code'], 'CONFLICT');

    final deleted = await callTool('network_delete', <String, Object?>{
      'id': 'backend',
      'expectedNativeId': nativeId,
    });
    expect(deleted.isError, isNot(true));
    expect(deleted.structuredContent!['deleted'], isTrue);

    await callTool('network_create', <String, Object?>{'name': 'unused-net'});
    final pruned = await callTool('network_prune');
    expect(pruned.isError, isNot(true));
    expect(pruned.structuredContent!['deletedNetworks'], <String>[
      'unused-net',
    ]);
  });

  test(
    'compose build, pull, restart, ps, task_list, and down removeVolumes',
    () async {
      bridge.composeRunScript = <BridgeCommandResult>[
        const BridgeCommandResult(exitCode: 0, stdout: 'built ok', stderr: ''),
        const BridgeCommandResult(exitCode: 0, stdout: 'pulled ok', stderr: ''),
        const BridgeCommandResult(
          exitCode: 0,
          stdout: 'restarted ok',
          stderr: '',
        ),
        BridgeCommandResult(
          exitCode: 0,
          stdout: jsonEncode(<Map<String, Object?>>[
            <String, Object?>{
              'ID': 'c' * 64,
              'Name': 'shop-web-1',
              'Service': 'web',
              'Project': 'shop',
              'Image': 'nginx:latest',
              'State': 'running',
              'Status': 'Up 2m',
              'Health': 'healthy',
              'Publishers': <Map<String, Object?>>[
                <String, Object?>{
                  'URL': '127.0.0.1',
                  'PublishedPort': 8080,
                  'TargetPort': 80,
                  'Protocol': 'tcp',
                },
              ],
            },
          ]),
          stderr: '',
        ),
        const BridgeCommandResult(exitCode: 0, stdout: 'down ok', stderr: ''),
        const BridgeCommandResult(
          exitCode: 0,
          stdout: 'down -v ok',
          stderr: '',
        ),
        const BridgeCommandResult(
          exitCode: 0,
          stdout: 'down name ok',
          stderr: '',
        ),
      ];

      final built = await callTool('compose_build', <String, Object?>{
        'file': '/tmp/compose.yaml',
        'services': <String>['web'],
        'noCache': true,
        'pull': true,
        'buildArgs': <String, String>{'K': 'V'},
        'timeoutSeconds': 600,
      });
      expect(built.isError, isNot(true));
      expect(
        bridge.calls.last,
        contains('build --no-cache --pull --build-arg K=V web'),
      );

      final pulled = await callTool('compose_pull', <String, Object?>{
        'file': '/tmp/compose.yaml',
        'ignorePullFailures': true,
        'policy': 'always',
      });
      expect(pulled.isError, isNot(true));
      expect(
        bridge.calls.last,
        contains('pull --ignore-pull-failures --policy always'),
      );

      final restarted = await callTool('compose_restart', <String, Object?>{
        'file': '/tmp/compose.yaml',
        'timeoutSeconds': 10,
        'noDeps': true,
      });
      expect(restarted.isError, isNot(true));
      expect(bridge.calls.last, contains('restart --timeout 10 --no-deps'));

      final ps = await queryTool('compose_ps', <String, Object?>{
        'file': '/tmp/compose.yaml',
      });
      expect(ps.isError, isNot(true));
      expect(ps.structuredContent!['total'], 1);
      final row = (ps.structuredContent!['containers'] as List).single as Map;
      expect(row['service'], 'web');
      expect(row['health'], 'healthy');

      // compose_down default omits --volumes; removeVolumes=true forwards --volumes.
      final downDefault = await callTool('compose_down', <String, Object?>{
        'file': '/tmp/compose.yaml',
      });
      expect(downDefault.isError, isNot(true));
      expect(bridge.calls.last, isNot(contains('--volumes')));

      final downVolumes = await callTool('compose_down', <String, Object?>{
        'file': '/tmp/compose.yaml',
        'removeOrphans': true,
        'removeVolumes': true,
      });
      expect(downVolumes.isError, isNot(true));
      expect(bridge.calls.last, contains('--remove-orphans --volumes'));

      // projectName-only still works without removeVolumes, rejected with it.
      final downByName = await callTool('compose_down', <String, Object?>{
        'projectName': 'shop',
      });
      expect(downByName.isError, isNot(true));
      expect(bridge.calls.last, contains('--project-name shop down'));

      final downByNameVolumes = await callTool(
        'compose_down',
        <String, Object?>{'projectName': 'shop', 'removeVolumes': true},
      );
      expect(downByNameVolumes.isError, isTrue);
      expect(
        (downByNameVolumes.structuredContent!['error'] as Map)['code'],
        'INVALID_ARGUMENT',
      );

      // compose_down rejects path without file, and forwards optional path when file is given.
      final downPathOnly = await callTool('compose_down', <String, Object?>{
        'path': rootPath,
        'projectName': 'shop',
      });
      expect(downPathOnly.isError, isTrue);
      expect(
        (downPathOnly.structuredContent!['error'] as Map)['code'],
        'INVALID_ARGUMENT',
      );

      final downWs = await Directory('$rootPath/compose-down-ws').create();
      final downCompose = File('${downWs.path}/compose.yaml')
        ..writeAsStringSync('services: {}\n');
      bridge.composeRunScript = <BridgeCommandResult>[
        const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"name":"downshop"}',
          stderr: '',
        ),
        const BridgeCommandResult(exitCode: 0, stdout: 'down ok', stderr: ''),
      ];
      final downWithPath = await callTool('compose_down', <String, Object?>{
        'file': downCompose.path,
        'path': downWs.path,
      });
      expect(downWithPath.isError, isNot(true));
      expect(bridge.calls.last, contains('down'));

      // compose_task_list lists background tasks tracked by ComposeService.
      final ws = await Directory('$rootPath/compose-ws').create();
      final composeFile = File('${ws.path}/compose.yaml')
        ..writeAsStringSync('services: {}\n');
      bridge.composeRunScript = <BridgeCommandResult>[
        const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"name":"shop"}',
          stderr: '',
        ),
      ];
      final emptyTasks = await queryTool('compose_task_list');
      expect(emptyTasks.isError, isNot(true));
      expect(emptyTasks.structuredContent!['total'], 0);

      final submitted = composeService.submitTask(
        ComposeProjectInput(files: <String>[composeFile.path]),
        path: ws.path,
        service: 'worker',
      );
      final taskId = submitted['taskId']! as String;
      final listed = await queryTool('compose_task_list');
      expect(listed.isError, isNot(true));
      expect(listed.structuredContent!['total'], 1);
      expect(
        ((listed.structuredContent!['tasks'] as List).single as Map)['taskId'],
        taskId,
      );
      await expectLater(
        composeService.waitTask(taskId),
        throwsA(isA<GcmException>()),
      );
      final activeOnly = await queryTool('compose_task_list', <String, Object?>{
        'includeCompleted': false,
      });
      expect(activeOnly.structuredContent!['total'], 0);
    },
  );

  test(
    'directory_register and directory_unregister are metadata-only',
    () async {
      final ws = await Directory('$rootPath/my-project').create();
      final marker = File('${ws.path}/keep.txt')..writeAsStringSync('hello');

      final reg = await callTool('directory_register', <String, Object?>{
        'path': ws.path,
      });
      expect(reg.isError, isNot(true));
      expect(reg.structuredContent!['registered'], isTrue);
      final canonical = reg.structuredContent!['path']! as String;

      final listed = await queryTool('directory_list');
      expect(
        (listed.structuredContent!['directories'] as List).map(
          (d) => (d as Map)['path'],
        ),
        contains(canonical),
      );

      final unreg = await callTool('directory_unregister', <String, Object?>{
        'path': canonical,
      });
      expect(unreg.isError, isNot(true));
      expect(unreg.structuredContent!['removed'], isTrue);
      expect(marker.existsSync(), isTrue);
      expect(marker.readAsStringSync(), 'hello');

      // Second unregister is idempotent and returns removed: false.
      final again = await callTool('directory_unregister', <String, Object?>{
        'path': canonical,
      });
      expect(again.isError, isNot(true));
      expect(again.structuredContent!['removed'], isFalse);

      // Relative paths rejected.
      final rel = await callTool('directory_register', <String, Object?>{
        'path': 'relative/dir',
      });
      expect(rel.isError, isTrue);
      expect(
        (rel.structuredContent!['error'] as Map)['code'],
        'INVALID_ARGUMENT',
      );
    },
  );

  test('gcm_query rejects every new write tool', () async {
    const newWriteTools = <String>[
      'system_prune',
      'system_builder_prune',
      'container_pause',
      'container_unpause',
      'container_rename',
      'container_cp',
      'container_prune',
      'image_build',
      'image_tag',
      'image_push',
      'image_prune',
      'mount_volume_create',
      'mount_volume_delete',
      'mount_volume_prune',
      'network_create',
      'network_delete',
      'network_connect',
      'network_disconnect',
      'network_prune',
      'compose_build',
      'compose_pull',
      'compose_restart',
      'directory_register',
      'directory_unregister',
    ];
    for (final tool in newWriteTools) {
      expect(
        catalogEntryByName(tool)!.annotations.readOnlyHint,
        isFalse,
        reason: tool,
      );
      final res = await queryTool(tool);
      expect(res.isError, isTrue, reason: tool);
      expect(
        (res.structuredContent!['error'] as Map)['code'],
        'INVALID_ARGUMENT',
        reason: tool,
      );
    }
  });
}
