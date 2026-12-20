import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/features/settings/mcp_settings_controller.dart';
import 'package:ghost_container_manager/launcher/maclauncher_bridge.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/app_update_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:maclauncher_sdk/maclauncher_sdk.dart';
import 'package:mcp_dart/mcp_dart.dart'
    show Implementation, McpClient, StreamableHttpClientTransport;

void main() {
  late FakeContainerBridge containerBridge;
  late ContainerService containerService;
  late FakeMacLauncherSdk sdk;

  setUp(() {
    containerBridge = FakeContainerBridge();
    containerService = ContainerService(bridge: containerBridge);
    sdk = FakeMacLauncherSdk();
  });

  tearDown(() async {
    containerService.stopPolling();
    await containerService.dispose();
    await sdk.close();
  });

  test(
    'registers SDK window and version callbacks using actual update results',
    () async {
      var opened = 0;
      final connector = FakeSdkConnector(sdk);
      final launcher = MacLauncherBridge(
        containers: containerService,
        sdkConnector: connector.call,
        onOpenWindow: () async {
          opened++;
        },
        updates: AppUpdateService(
          currentVersion: '1.1.1',
          readJson: (_) async => {
            'draft': false,
            'prerelease': false,
            'tag_name': 'v1.1.2',
            'assets': [
              {
                'name': 'GhostContainerManager-1.1.2.dmg',
                'size': 123,
                'browser_download_url': 'https://github.com/Ghost233/GhostContainerManager/releases/download/v1.1.2/GhostContainerManager-1.1.2.dmg',
                'digest': 'sha256:${'c' * 64}',
              },
            ],
          },
        ),
      );
      addTearDown(launcher.dispose);
      await launcher.connect();
      expect(
        connector.app!.methods,
        containsAll([kMethodOpenWindow, kMethodVersionStatus]),
      );
      await connector.app!.onOpenWindow!();
      expect(opened, 1);
      final status = await connector.app!.onVersionStatus!();
      expect(status.state, VersionQueryState.success);
      expect(status.currentVersion, '1.1.1');
      expect(status.hasUpdate, isTrue);
      expect(status.latestVersion, '1.1.2');
      expect(status.sha256, 'c' * 64);
    },
  );

  test(
    'reports update lookup failure to Launcher without fabricating no-update',
    () async {
      final connector = FakeSdkConnector(sdk);
      final launcher = MacLauncherBridge(
        containers: containerService,
        sdkConnector: connector.call,
        updates: AppUpdateService(
          currentVersion: '1.1.1',
          readJson: (_) async => throw StateError('offline'),
        ),
      );
      addTearDown(launcher.dispose);
      await launcher.connect();
      final status = await connector.app!.onVersionStatus!();
      expect(status.state, VersionQueryState.failure);
      expect(status.failureReason, contains('offline'));
      expect(status.hasUpdate, isNull);
    },
  );

  test('app callbacks remain available while Docker is offline and recover services later', () async {
    containerBridge.containerListThrows = true;
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: connector.call,
      onOpenWindow: () async {},
    );
    addTearDown(launcher.dispose);
    await launcher.connect();
    expect(connector.services, isEmpty);
    expect(connector.app!.onVersionStatus, isNotNull);
    expect(connector.app!.onOpenWindow, isNotNull);
    containerBridge.containerListThrows = false;
    containerBridge.containers = [snapshot(id: 'recovered', labels: _optIn)];
    await containerService.refresh();
    await _flushAsync();
    expect(connector.services!.keys, ['recovered']);
  });

  test(
    'Launcher starts MCP independently of Docker and reports bind failure',
    () async {
      containerBridge.containerListThrows = true;
      final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(occupied.close);
      final mcp = McpSettingsController(
        systemService: SystemService(bridge: containerBridge),
        containerService: containerService,
      )..port = occupied.port;
      addTearDown(mcp.dispose);
      final connector = FakeSdkConnector(sdk);
      final launcher = MacLauncherBridge(
        containers: containerService,
        mcp: mcp,
        sdkConnector: connector.call,
      );
      addTearDown(launcher.dispose);
      await launcher.connect();

      expect(connector.services!.keys, ['gcm-mcp']);
      final service = connector.services!['gcm-mcp']!;
      expect(service.name, 'GCM MCP');
      expect(service.methods, unorderedEquals([kMethodStart, kMethodStatus]));
      expect((await service.onStatus!()).state, ServiceState.stopped);
      await expectLater(
        service.onStart!(),
        throwsA(
          isStateError.having(
            (error) => error.message,
            'message',
            contains('启动失败'),
          ),
        ),
      );
      expect((await service.onStatus!()).state, ServiceState.failed);

      mcp.port = 0;
      await Future.wait([mcp.sync(), service.onStart!(), service.onStart!()]);
      final status = await service.onStatus!();
      expect(status.state, ServiceState.running);
      expect(status.ready, isTrue);
      final client = McpClient(
        const Implementation(name: 'launcher-test', version: '1'),
      );
      addTearDown(client.close);
      await client.connect(
        StreamableHttpClientTransport(Uri.parse(mcp.endpoint)),
      );
      final port = mcp.boundPort;
      await service.onStart!();
      expect(mcp.boundPort, port);
      expect(containerBridge.startCalls, 0);
      expect(containerBridge.stopCalls, 0);

      await mcp.setEnabled(false);
      await expectLater(service.onStart!(), throwsStateError);
      expect(mcp.enabled, isFalse);
      expect(mcp.running, isFalse);
    },
  );

  test(
    'connect exports only explicitly opted-in long-lived services',
    () async {
      containerBridge.containers = [
        snapshot(id: 'web', labels: _optIn),
        snapshot(id: 'worker', status: 'stopped', labels: _optIn),
        snapshot(
          id: 'old-managed-tag',
          labels: const {'com.ghost233.managed': 'true'},
        ),
        snapshot(
          id: 'old-role-tag',
          labels: const {'com.ghost233.role': 'queue'},
        ),
        snapshot(id: 'unlabelled'),
        snapshot(id: 'outside', labels: const {'com.example.managed': 'true'}),
        snapshot(id: 'wrong-prefix', labels: const {'com.ghost233': 'true'}),
        snapshot(
          id: 'opt-out',
          labels: const {'com.ghost233.launcher.service': 'false'},
        ),
        snapshot(
          id: 'compose-long-lived',
          labels: const {
            ..._optIn,
            'com.docker.compose.project': 'shop',
            'com.docker.compose.service': 'web',
            'com.docker.compose.oneoff': 'False',
          },
        ),
      ];
      final connector = FakeSdkConnector(sdk);
      final launcher = MacLauncherBridge(
        containers: containerService,
        sdkConnector: connector.call,
      );

      await launcher.connect();

      expect(connector.projectId, 'com.ghost233.ghostcontainermanager');
      expect(connector.projectName, 'Ghost Container Manager');
      expect(
        connector.services?.keys,
        unorderedEquals(['web', 'worker', 'compose-long-lived']),
      );
      expect(connector.services?['web']?.name, 'web');
      expect(connector.services?['worker']?.name, 'worker');
    },
  );

  test('excludes Kubernetes-managed and Compose one-off containers even when opted in', () async {
    containerBridge.containers = [
      snapshot(
        id: 'pod-current',
        labels: const {
          ..._optIn,
          'io.kubernetes.pod.uid': 'pod-uid-1',
          'io.kubernetes.pod.namespace': 'default',
        },
      ),
      snapshot(
        id: 'pod-old-container',
        labels: const {
          ..._optIn,
          'io.kubernetes.pod.uid': 'pod-uid-1',
          'io.kubernetes.pod.namespace': 'default',
          'io.kubernetes.container.name': 'web',
        },
      ),
      snapshot(
        id: 'pod-docker-type',
        labels: const {..._optIn, 'io.kubernetes.docker.type': 'container'},
      ),
      snapshot(
        id: 'compose-one-off',
        labels: const {
          ..._optIn,
          'com.docker.compose.project': 'shop',
          'com.docker.compose.oneoff': 'True',
        },
      ),
      snapshot(
        id: 'compose-service',
        labels: const {
          ..._optIn,
          'com.docker.compose.project': 'shop',
          'com.docker.compose.service': 'api',
          'com.docker.compose.oneoff': 'False',
        },
      ),
    ];
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: connector.call,
    );
    addTearDown(launcher.dispose);

    await launcher.connect();

    expect(connector.services?.keys, ['compose-service']);
  });

  test('container named gcm-mcp or carrying that ID cannot override the MCP service', () async {
    final occupied = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(occupied.close);
    final mcp = McpSettingsController(
      systemService: SystemService(bridge: containerBridge),
      containerService: containerService,
    );
    addTearDown(mcp.dispose);
    containerBridge.containers = [
      snapshot(id: 'gcm-mcp', labels: _optIn),
      snapshot(id: 'renamed-container', labels: _optIn, dockerId: 'gcm-mcp'),
      snapshot(id: 'web', labels: _optIn),
    ];
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      mcp: mcp,
      sdkConnector: connector.call,
    );
    addTearDown(launcher.dispose);

    await launcher.connect();

    expect(connector.services!.keys, unorderedEquals(['gcm-mcp', 'web']));
    final service = connector.services!['gcm-mcp']!;
    expect(service.name, 'GCM MCP');
    expect(service.methods, unorderedEquals([kMethodStart, kMethodStatus]));
    expect(connector.services!['web']!.name, 'web');

    final containerOnly = FakeSdkConnector(sdk);
    final withoutMcp = MacLauncherBridge(
      containers: containerService,
      sdkConnector: containerOnly.call,
    );
    addTearDown(withoutMcp.dispose);
    await withoutMcp.connect();
    expect(containerOnly.services!.keys, ['web']);
  });

  test('connect follows opt-in additions, opt-out, and re-opt-in through snapshots', () async {
    containerBridge.containers = [snapshot(id: 'web', labels: _optIn)];
    final factory = _FakeSdkFactory();
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: factory.call,
    );
    addTearDown(() async {
      await launcher.dispose();
      await factory.close();
    });
    await launcher.connect();
    expect(factory.registrations.single.services.keys, ['web']);

    containerBridge.containers = [
      ...containerBridge.containers,
      snapshot(
        id: 'legacy-worker',
        labels: const {'com.ghost233.role': 'test'},
      ),
      snapshot(id: 'worker', labels: _optIn),
      snapshot(id: 'outside', labels: const {'com.example.managed': 'true'}),
    ];
    await containerService.listContainers(const ContainerQuery());
    await _flushAsync();

    expect(factory.registrations, hasLength(2));
    expect(factory.registrations[0].sdk.disposeCalls, 1);
    expect(
      factory.registrations[1].services.keys,
      unorderedEquals(['web', 'worker']),
    );

    containerBridge.containers.removeWhere(
      (container) => (container['configuration'] as Map)['id'] == 'worker',
    );
    await containerService.listContainers(const ContainerQuery());
    await _flushAsync();

    expect(factory.registrations, hasLength(3));
    expect(factory.registrations[1].sdk.disposeCalls, 1);
    expect(factory.registrations[2].services.keys, ['web']);
    expect(containerBridge.startCalls, 0);
    expect(containerBridge.stopCalls, 0);

    await containerService.listContainers(const ContainerQuery());
    await _flushAsync();
    expect(factory.registrations, hasLength(3));

    containerBridge.containers = [
      for (final container in containerBridge.containers)
        if ((container['configuration'] as Map)['id'] == 'web')
          snapshot(id: 'web', status: 'stopped')
        else
          container,
    ];
    await containerService.listContainers(const ContainerQuery());
    await _flushAsync();
    expect(factory.registrations, hasLength(4));
    expect(factory.registrations[3].services, isEmpty);

    containerBridge.containers = [
      snapshot(id: 'web', status: 'stopped', labels: _optIn),
    ];
    await containerService.listContainers(const ContainerQuery());
    await _flushAsync();
    expect(factory.registrations, hasLength(5));
    expect(factory.registrations[4].services.keys, ['web']);
    expect(containerBridge.startCalls, 0);
    expect(containerBridge.stopCalls, 0);
  });

  test('concurrent connect shares one SDK registration', () async {
    containerBridge.containers = [snapshot(id: 'web', labels: _optIn)];
    final factory = _FakeSdkFactory();
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: factory.call,
    );
    addTearDown(() async {
      await launcher.dispose();
      await factory.close();
    });

    await Future.wait([launcher.connect(), launcher.connect()]);
    await launcher.connect();

    expect(factory.registrations, hasLength(1));
  });

  test(
    'dispose during initial discovery prevents late SDK connection',
    () async {
      final gatedBridge = _GatedListBridge();
      gatedBridge.containers = [snapshot(id: 'web', labels: _optIn)];
      final gatedService = ContainerService(bridge: gatedBridge);
      addTearDown(() async {
        if (!gatedBridge.gate.isCompleted) gatedBridge.gate.complete();
        gatedService.stopPolling();
        await gatedService.dispose();
      });
      final factory = _FakeSdkFactory();
      final launcher = MacLauncherBridge(
        containers: gatedService,
        sdkConnector: factory.call,
      );

      final pending = launcher.connect();
      final outcome = pending.then<Object?>(
        (_) => null,
        onError: (Object error) => error,
      );
      await _flushAsync();
      await launcher.dispose();
      gatedBridge.gate.complete();

      expect(await outcome, isA<StateError>());
      expect(factory.registrations, isEmpty);
    },
  );

  test('disconnect and dispose never write containers', () async {
    containerBridge.containers = [
      snapshot(id: 'web', status: 'stopped', labels: _optIn),
    ];
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: connector.call,
    );
    await launcher.connect();
    containerBridge.calls.clear();

    sdk.emit(SdkConnectionStatus(SdkConnectionState.disconnected));
    await Future<void>.delayed(Duration.zero);
    await launcher.dispose();

    expect(sdk.disposeCalls, 1);
    expect(containerBridge.calls, isEmpty);
  });

  test('onStart uses ContainerService and preserves failures', () async {
    containerBridge.containers = [
      snapshot(id: 'web', status: 'stopped', labels: _optIn),
    ];
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: connector.call,
    );
    await launcher.connect();
    final onStart = connector.services!['web']!.onStart;
    expect(onStart, isNotNull);
    containerBridge.calls.clear();

    await onStart!();

    expect(containerBridge.startCalls, 1);
    expect(containerBridge.calls, ['containerStart:web']);
    containerBridge.writeFailures['start:web'] = 'start denied';
    await expectLater(
      onStart(),
      throwsA(
        isA<GcmException>().having(
          (error) => error.message,
          'message',
          contains('start denied'),
        ),
      ),
    );
  });

  test('onRecycle restarts through Service and preserves failures', () async {
    containerBridge.containers = [snapshot(id: 'web', labels: _optIn)];
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: connector.call,
    );
    await launcher.connect();
    final onRecycle = connector.services!['web']!.onRecycle;
    expect(onRecycle, isNotNull);
    containerBridge.calls.clear();

    await onRecycle!();

    expect(containerBridge.stopCalls, 1);
    expect(containerBridge.startCalls, 1);
    expect(
      containerBridge.calls.where(
        (call) =>
            call == 'containerStop:web timeout=5' ||
            call == 'containerStart:web',
      ),
      ['containerStop:web timeout=5', 'containerStart:web'],
    );
    containerBridge.writeFailures['stop:web'] = 'stop denied';
    await expectLater(
      onRecycle(),
      throwsA(
        isA<GcmException>().having(
          (error) => error.message,
          'message',
          contains('stop denied'),
        ),
      ),
    );
    expect(containerBridge.startCalls, 1);
  });

  test(
    'onStatus inspects fresh runtime state and preserves failures',
    () async {
      containerBridge.containers = [snapshot(id: 'web', labels: _optIn)];
      final connector = FakeSdkConnector(sdk);
      final launcher = MacLauncherBridge(
        containers: containerService,
        sdkConnector: connector.call,
      );
      await launcher.connect();
      final onStatus = connector.services!['web']!.onStatus;
      expect(onStatus, isNotNull);
      containerBridge.calls.clear();

      final cases = <(String, ServiceState)>[
        ('stopped', ServiceState.stopped),
        ('running', ServiceState.running),
        ('stopping', ServiceState.stopping),
        ('future-wire-state', ServiceState.unknown),
      ];
      for (final (wireState, expected) in cases) {
        containerBridge.containers = [
          snapshot(id: 'web', status: wireState, labels: _optIn),
        ];
        final status = await onStatus!();
        expect(status.state, expected);
        expect(status.instanceId, isNull);
        expect(status.ready, isNull);
        expect(status.observedAt, isNull);
      }
      expect(
        containerBridge.calls.where((call) => call == 'containerInspect:web'),
        hasLength(cases.length),
      );

      containerBridge.inspectFailures['web'] = 'inspect denied';
      await expectLater(
        onStatus!(),
        throwsA(
          isA<GcmException>().having(
            (error) => error.message,
            'message',
            contains('inspect denied'),
          ),
        ),
      );
    },
  );

  test('onStatus follows synthetic Service activities', () async {
    containerBridge.containers = [
      snapshot(id: 'web', status: 'stopped', labels: _optIn),
    ];
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: connector.call,
    );
    await launcher.connect();
    final onStatus = connector.services!['web']!.onStatus!;

    containerBridge.startGate = Completer<void>();
    final starting = containerService.start('web');
    expect((await onStatus()).state, ServiceState.starting);
    containerBridge.startGate!.complete();
    await starting;

    containerBridge.stopGate = Completer<void>();
    final stopping = containerService.stop('web');
    expect((await onStatus()).state, ServiceState.stopping);
    containerBridge.stopGate!.complete();
    await stopping;
  });

  test('onLogs returns the recent batch and cancels at EOF', () async {
    final logBridge = _TrackingLogsBridge();
    logBridge.containers = [snapshot(id: 'web', labels: _optIn)];
    final logService = ContainerService(bridge: logBridge);
    addTearDown(() async {
      logService.stopPolling();
      await logService.dispose();
      if (logBridge.logEvents.hasListener || logBridge.logsCancelled) {
        await logBridge.logEvents.close();
      }
    });
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: logService,
      sdkConnector: connector.call,
    );
    await launcher.connect();
    final onLogs = connector.services!['web']!.onLogs;
    expect(onLogs, isNotNull);

    logBridge.logEvents.add(
      BridgeLogEvent.data(source: 'stdio', bytes: utf8.encode('first\nsecond')),
    );
    logBridge.logEvents.add(
      BridgeLogEvent.data(
        source: 'stdio',
        bytes: utf8.encode('-continued\nthird\n'),
      ),
    );
    logBridge.logEvents.add(
      BridgeLogEvent.data(source: 'boot', bytes: utf8.encode('boot line\n')),
    );
    logBridge.logEvents.add(const BridgeLogEvent.eof());

    final batch = await onLogs!(LogQuery(limit: 2));

    expect(batch.entries.map((entry) => entry.text), ['third', 'boot line']);
    expect(batch.entries[0].stream, LogStream.unknown);
    expect(batch.entries[1].stream, LogStream.app);
    expect(batch.entries.every((entry) => entry.timestamp == null), isTrue);
    expect(batch.truncated, isTrue);
    expect(batch.observedAt, isNotNull);
    expect(batch.observedAt!.isUtc, isTrue);
    expect(batch.instanceId, isNull);
    expect(logBridge.logsCancelled, isTrue);
  });

  test('onLogs bounds a continuous stream without EOF', () async {
    final logBridge = _TrackingLogsBridge();
    logBridge.containers = [snapshot(id: 'web', labels: _optIn)];
    final logService = ContainerService(bridge: logBridge);
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: logService,
      sdkConnector: connector.call,
    );
    addTearDown(() async {
      await launcher.dispose();
      logService.stopPolling();
      await logService.dispose();
      if (logBridge.logEvents.hasListener || logBridge.logsCancelled) {
        await logBridge.logEvents.close();
      }
    });
    await launcher.connect();

    final onLogs = connector.services!['web']!.onLogs!;
    final pending = onLogs(LogQuery(limit: 500));
    await logBridge.listened.future;

    var sequence = 0;
    final timer = Timer.periodic(const Duration(milliseconds: 5), (_) {
      if (logBridge.logsCancelled) return;
      logBridge.logEvents.add(
        BridgeLogEvent.data(
          source: 'stdio',
          bytes: utf8.encode('line ${sequence++}\n'),
        ),
      );
    });
    try {
      final batch = await pending.timeout(const Duration(seconds: 1));
      timer.cancel();

      expect(batch.entries, isNotEmpty);
      expect(batch.entries.length, lessThan(500));
      expect(batch.truncated, isNull);
      expect(batch.observedAt, isNotNull);
      expect(logBridge.logsCancelled, isTrue);
    } finally {
      timer.cancel();
    }
  });

  test('dispose cancels an in-flight log read', () async {
    final logBridge = _TrackingLogsBridge();
    logBridge.containers = [snapshot(id: 'web', labels: _optIn)];
    final logService = ContainerService(bridge: logBridge);
    addTearDown(() async {
      logService.stopPolling();
      await logService.dispose();
      if (logBridge.logEvents.hasListener || logBridge.logsCancelled) {
        await logBridge.logEvents.close();
      }
    });
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: logService,
      sdkConnector: connector.call,
    );
    await launcher.connect();
    final onLogs = connector.services!['web']!.onLogs!;

    final pending = onLogs(LogQuery());
    final outcome = pending.then<Object>(
      (batch) => batch,
      onError: (Object error) => error,
    );
    await logBridge.listened.future;
    await launcher.dispose().timeout(const Duration(seconds: 1));

    expect(sdk.disposeCalls, 1);
    expect(logBridge.logsCancelled, isTrue);
    expect(
      await outcome,
      isA<StateError>().having(
        (error) => error.message,
        'message',
        contains('disposed'),
      ),
    );
  });

  test('onLogs surfaces Service log failures', () async {
    containerBridge.containers = [snapshot(id: 'web', labels: _optIn)];
    containerBridge.logResponses['web'] = [
      const BridgeLogEvent.error('xpc died'),
    ];
    final connector = FakeSdkConnector(sdk);
    final launcher = MacLauncherBridge(
      containers: containerService,
      sdkConnector: connector.call,
    );
    await launcher.connect();
    final onLogs = connector.services!['web']!.onLogs!;

    await expectLater(
      onLogs(LogQuery()),
      throwsA(
        isA<StateError>().having(
          (error) => error.message,
          'message',
          contains('xpc died'),
        ),
      ),
    );
  });
}

const _optIn = <String, String>{'com.ghost233.launcher.service': 'true'};

Map<String, Object?> snapshot({
  required String id,
  String status = 'running',
  Map<String, String> labels = const {},
  String? dockerId,
}) {
  return <String, Object?>{
    'configuration': <String, Object?>{
      'id': id,
      'image': <String, Object?>{'reference': 'docker.io/library/nginx:latest'},
      'labels': labels,
      if (dockerId != null) 'docker': <String, Object?>{'Id': dockerId},
    },
    'status': status,
    'networks': <Object?>[],
  };
}

class _GatedListBridge extends FakeContainerBridge {
  final gate = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> containerList() async {
    calls.add('containerList');
    await gate.future;
    return containers;
  }
}

class _TrackingLogsBridge extends FakeContainerBridge {
  _TrackingLogsBridge() {
    logEvents.onListen = () {
      if (!listened.isCompleted) listened.complete();
    };
    logEvents.onCancel = () {
      logsCancelled = true;
    };
  }

  final logEvents = StreamController<BridgeLogEvent>();
  final listened = Completer<void>();
  bool logsCancelled = false;

  @override
  Stream<BridgeLogEvent> containerLogs(String id, {int? tail}) {
    calls.add('containerLogs:$id');
    return logEvents.stream;
  }
}

Future<void> _flushAsync() async {
  for (var i = 0; i < 20; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class _SdkRegistration {
  _SdkRegistration(this.sdk, this.services);

  final FakeMacLauncherSdk sdk;
  final Map<String, ServiceCallbacks> services;
}

class _FakeSdkFactory {
  final registrations = <_SdkRegistration>[];

  MacLauncherSdk call({
    required String projectId,
    required String projectName,
    required SdkEntry? entry,
    required Map<String, ServiceCallbacks> services,
    required AppCallbacks app,
  }) {
    final sdk = FakeMacLauncherSdk();
    registrations.add(_SdkRegistration(sdk, services));
    return sdk;
  }

  Future<void> close() async {
    for (final registration in registrations) {
      await registration.sdk.close();
    }
  }
}

class FakeSdkConnector {
  FakeSdkConnector(this.sdk);

  final FakeMacLauncherSdk sdk;
  String? projectId;
  String? projectName;
  Map<String, ServiceCallbacks>? services;
  AppCallbacks? app;

  MacLauncherSdk call({
    required String projectId,
    required String projectName,
    required SdkEntry? entry,
    required Map<String, ServiceCallbacks> services,
    required AppCallbacks app,
  }) {
    this.projectId = projectId;
    this.projectName = projectName;
    this.services = services;
    this.app = app;
    return sdk;
  }
}

class FakeMacLauncherSdk implements MacLauncherSdk {
  final _states = StreamController<SdkConnectionStatus>.broadcast();

  int disposeCalls = 0;

  @override
  Stream<SdkConnectionStatus> get states => _states.stream;

  void emit(SdkConnectionStatus status) {
    _states.add(status);
  }

  @override
  Future<void> dispose() async {
    disposeCalls++;
  }

  Future<void> close() => _states.close();

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnimplementedError('${invocation.memberName}');
  }
}
