library;

import 'dart:async';
import 'dart:convert';

import '../services/system_parser.dart';
import 'container_bridge.dart';

class FakeContainerBridge implements ContainerBridge {
  /// Probed CLI path; null simulates "not installed".
  String? binaryPath = '/opt/homebrew/bin/docker';

  BridgeCommandResult versionResult = _jsonOk(
    '{"Client":{"Version":"29.8.2"},"Server":{"Version":"28.1.0"}}',
  );
  BridgeCommandResult _statusResult = _jsonOk(
    '{"ContainersRunning":1,"Containers":2,"Images":3,"DockerRootDir":"/engine/data"}',
  );
  BridgeCommandResult get statusResult => _statusResult;
  set statusResult(BridgeCommandResult value) {
    _statusResult = value;
    invalidateDockerEngineIdCache(this);
  }

  /// Scripted ping outcomes, consumed one per call; repeats the last entry
  /// when exhausted. Defaults to a single success.
  List<BridgePingResult> pingScript = [
    const BridgePingResult.ok(
      apiServerVersion: '28.1.0',
      appRoot: '/engine/data',
    ),
  ];

  /// Recorded calls as "method arg1 arg2 ..." strings.
  final List<String> calls = <String>[];

  static const _ok = BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');

  static BridgeCommandResult _jsonOk(String stdout) =>
      BridgeCommandResult(exitCode: 0, stdout: stdout, stderr: '');

  @override
  Future<String?> locateBinary({String? customPath}) async {
    calls.add('locateBinary${customPath != null ? ' custom=$customPath' : ''}');
    return customPath ?? binaryPath;
  }

  @override
  Future<BridgeCommandResult> systemVersion() async {
    calls.add('systemVersion');
    return versionResult;
  }

  @override
  Future<BridgeCommandResult> systemStatus() async {
    calls.add('systemStatus');
    return statusResult;
  }

  BridgeCommandResult diskUsageResult = _jsonOk('[]');
  BridgeCommandResult contextShowResult = _jsonOk('default\n');
  BridgeCommandResult contextsResult = _jsonOk(
    '{"Name":"default","Current":true,"Description":"Current DOCKER_HOST based configuration","DockerEndpoint":"unix:///var/run/docker.sock"}\n',
  );
  BridgeCommandResult systemPruneResult = _jsonOk(
    'Total reclaimed space: 0B\n',
  );
  BridgeCommandResult builderPruneResult = _jsonOk('Total: 0B\n');
  final List<Map<String, Object?>> systemPruneRequests =
      <Map<String, Object?>>[];
  final List<Map<String, Object?>> builderPruneRequests =
      <Map<String, Object?>>[];

  @override
  Future<BridgeCommandResult> systemDiskUsage({bool verbose = false}) async {
    calls.add('systemDiskUsage${verbose ? ' verbose' : ''}');
    return diskUsageResult;
  }

  @override
  Future<BridgeCommandResult> systemContextShow() async {
    calls.add('systemContextShow');
    return contextShowResult;
  }

  @override
  Future<BridgeCommandResult> systemContexts() async {
    calls.add('systemContexts');
    return contextsResult;
  }

  @override
  Future<BridgeCommandResult> systemPrune({
    bool all = false,
    bool volumes = false,
    List<String> filters = const [],
  }) async {
    calls.add('systemPrune all=$all volumes=$volumes');
    systemPruneRequests.add(<String, Object?>{
      'all': all,
      'volumes': volumes,
      'filters': List<String>.unmodifiable(filters),
    });
    return systemPruneResult;
  }

  @override
  Future<BridgeCommandResult> builderPrune({
    bool all = false,
    List<String> filters = const [],
  }) async {
    calls.add('builderPrune all=$all');
    builderPruneRequests.add(<String, Object?>{
      'all': all,
      'filters': List<String>.unmodifiable(filters),
    });
    return builderPruneResult;
  }

  @override
  Future<BridgePingResult> ping() async {
    calls.add('ping');
    if (pingScript.length > 1) return pingScript.removeAt(0);
    return pingScript.first;
  }

  BridgeCommandResult cliRunResult = _ok;
  final List<Map<String, Object?>> cliRunRequests = <Map<String, Object?>>[];
  final List<List<String>> cliStartRequests = <List<String>>[];
  final List<FakeBridgeCliProcess> cliProcessScript = <FakeBridgeCliProcess>[];
  final List<FakeBridgeCliProcess> cliStartedProcesses =
      <FakeBridgeCliProcess>[];

  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    calls.add('cliRun ${arguments.join(' ')}');
    cliRunRequests.add(<String, Object?>{
      'arguments': List<String>.unmodifiable(arguments),
      'timeout': timeout,
    });
    return cliRunResult;
  }

  @override
  BridgeCliProcess cliStart(List<String> arguments) {
    calls.add('cliStart ${arguments.join(' ')}');
    cliStartRequests.add(List<String>.unmodifiable(arguments));
    final process = cliProcessScript.isNotEmpty
        ? cliProcessScript.removeAt(0)
        : (FakeBridgeCliProcess()..finish(0));
    cliStartedProcesses.add(process);
    return process;
  }

  // -- container domain (T2a) ---------------------------------------------

  /// Whether [containerList] throws ("connection invalid") before answering.
  bool containerListThrows = false;

  /// Scripted container snapshot lists consumed one per [containerList]
  /// call; when empty, the current [containers] value is returned instead.
  /// Use this to script poll-after-poll state changes.
  final List<List<Map<String, Object?>>> containerListResponses =
      <List<Map<String, Object?>>>[];

  /// Current container set as snapshot maps (mutate between polls to
  /// simulate runtime-side changes).
  List<Map<String, Object?>> containers = <Map<String, Object?>>[];

  /// Inspect failures keyed by container id (thrown as [BridgeCallException]).
  final Map<String, String> inspectFailures = <String, String>{};

  /// Stats failures keyed by container id.
  final Map<String, String> statsFailures = <String, String>{};

  /// Scripted stats payloads keyed by container id (falls back to a
  /// plausible running snapshot).
  final Map<String, Map<String, Object?>> statsResponses =
      <String, Map<String, Object?>>{};

  /// Scripted log event sequences keyed by container id.
  final Map<String, List<BridgeLogEvent>> logResponses =
      <String, List<BridgeLogEvent>>{};

  final List<({String id, int tail, String? since})> logReadRequests = [];
  BridgeExecResult logReadResult = const BridgeExecResult(
    exitCode: 0,
    stdout: '',
    stderr: '',
  );

  @override
  Future<List<Map<String, Object?>>> containerList() async {
    calls.add('containerList');
    if (containerListThrows) {
      throw const BridgeCallException('connection invalid');
    }
    return containerListResponses.isNotEmpty
        ? containerListResponses.removeAt(0)
        : containers;
  }

  @override
  Future<List<Map<String, Object?>>> containerListByLabels(
    List<String> labels,
  ) async {
    final rows = await containerList();
    return rows
        .where((row) {
          final configuration = row['configuration'];
          final values = configuration is Map ? configuration['labels'] : null;
          if (values is! Map) return false;
          return labels.every((label) {
            final equals = label.indexOf('=');
            return equals < 0
                ? values.containsKey(label)
                : values[label.substring(0, equals)] ==
                      label.substring(equals + 1);
          });
        })
        .toList(growable: false);
  }

  @override
  Future<Map<String, Object?>> containerInspect(String id) async {
    calls.add('containerInspect:$id');
    final failure = inspectFailures[id];
    if (failure != null) throw BridgeCallException(failure);
    final index = _indexOf(id);
    if (index < 0) throw BridgeCallException('container "$id" not found');
    return containers[index];
  }

  @override
  Future<Map<String, Object?>> containerStats(String id) async {
    calls.add('containerStats:$id');
    final failure = statsFailures[id];
    if (failure != null) throw BridgeCallException(failure);
    return statsResponses[id] ??
        <String, Object?>{
          'id': id,
          'memoryUsageBytes': 64 * 1024 * 1024,
          'memoryLimitBytes': 512 * 1024 * 1024,
          'cpuUsageUsec': 250000,
          'networkRxBytes': 1024,
          'networkTxBytes': 2048,
          'numProcesses': 3,
        };
  }

  @override
  Stream<BridgeLogEvent> containerLogs(String id, {int? tail = 500}) {
    calls.add('containerLogs:$id');
    if (tail != null) logStreamTails.add(tail);
    final events = logResponses[id] ?? const <BridgeLogEvent>[];
    return Stream.fromIterable(events);
  }

  final List<int> logStreamTails = <int>[];

  Stream<BridgeLogEvent> streamLogs(String id, {int? tail = 500}) =>
      containerLogs(id, tail: tail);

  @override
  Future<BridgeExecResult> containerReadLogs(
    String id, {
    required int tail,
    String? since,
  }) async {
    logReadRequests.add((id: id, tail: tail, since: since));
    return logReadResult;
  }

  /// Scripted write failures keyed as `operation:id` (for example
  /// `start:web`). Optional gates hold a write after recording its call.
  final Map<String, String> writeFailures = <String, String>{};
  Completer<void>? createGate;
  Completer<void>? startGate;
  Completer<void>? stopGate;
  Completer<void>? deleteGate;
  Completer<void>? killGate;

  final List<Map<String, Object?>> createRequests = <Map<String, Object?>>[];
  final List<Map<String, Object?>> killRequests = <Map<String, Object?>>[];
  final List<Map<String, Object?>> execRequests = <Map<String, Object?>>[];
  final List<Map<String, Object?>> renameRequests = <Map<String, Object?>>[];
  final List<Map<String, Object?>> copyRequests = <Map<String, Object?>>[];
  final List<List<String>> containerPruneRequests = <List<String>>[];
  BridgeCommandResult? containerPruneResult;
  final Map<String, BridgeCommandResult> containerTopResults =
      <String, BridgeCommandResult>{};
  final Map<String, BridgeCommandResult> containerDiffResults =
      <String, BridgeCommandResult>{};
  final List<({String id, List<String> psArgs})> containerTopRequests = [];
  BridgeExecResult execResult = const BridgeExecResult(
    exitCode: 0,
    stdout: '',
    stderr: '',
  );
  Completer<void>? execGate;
  int startCalls = 0;
  int stopCalls = 0;
  int deleteCalls = 0;
  bool stoppedGracefully = true;

  @override
  Future<void> containerCreate({
    required String id,
    required String image,
    List<String> command = const [],
    List<String> env = const [],
    List<String> ports = const [],
    String? network,
    List<Map<String, Object?>> mounts = const [],
    Map<String, String> labels = const {},
  }) async {
    calls.add('containerCreate:$id');
    createRequests.add(<String, Object?>{
      'id': id,
      'image': image,
      'command': command,
      'env': env,
      'ports': ports,
      'network': network,
      'mounts': mounts,
      'labels': labels,
    });
    _throwWriteFailure('create', id);
    if (createGate != null) await createGate!.future;
    if (_indexOf(id) >= 0) {
      throw BridgeCallException('container "$id" already exists');
    }
    containers.add(<String, Object?>{
      'status': 'stopped',
      'configuration': <String, Object?>{
        'id': id,
        'image': <String, Object?>{'reference': image},
        'labels': labels,
        'mounts': mounts,
        'initProcess': <String, Object?>{
          'arguments': command,
          'environment': env,
        },
      },
      'networks': network == null
          ? <Object?>[]
          : <Object?>[
              <String, Object?>{'network': network},
            ],
      'ports': <Object?>[],
    });
  }

  @override
  Future<void> containerStart(String id) async {
    calls.add('containerStart:$id');
    startCalls++;
    _throwWriteFailure('start', id);
    if (startGate != null) await startGate!.future;
    _setContainerState(id, 'running');
  }

  @override
  Future<bool> containerStop(String id, {int timeoutSeconds = 5}) async {
    calls.add('containerStop:$id timeout=$timeoutSeconds');
    stopCalls++;
    _throwWriteFailure('stop', id);
    if (stopGate != null) await stopGate!.future;
    _setContainerState(id, 'stopped');
    return stoppedGracefully;
  }

  @override
  Future<void> containerDelete(String id, {bool force = false}) async {
    calls.add('containerDelete:$id force=$force');
    deleteCalls++;
    _throwWriteFailure('delete', id);
    if (deleteGate != null) await deleteGate!.future;
    final index = _indexOf(id);
    if (index < 0) {
      throw BridgeCallException('container "$id" not found');
    }
    final status = containers[index]['status'] as String? ?? 'unknown';
    if (status == 'stopping') {
      throw BridgeCallException('container "$id" is stopping');
    }
    if (status == 'running' && !force) {
      throw BridgeCallException('container "$id" is running');
    }
    containers.removeAt(index);
  }

  @override
  Future<void> containerPause(String id) async {
    calls.add('containerPause:$id');
    _throwWriteFailure('pause', id);
    final index = _indexOf(id);
    if (index < 0) throw BridgeCallException('container "$id" not found');
    _setDockerPausedState(index, paused: true);
  }

  @override
  Future<void> containerUnpause(String id) async {
    calls.add('containerUnpause:$id');
    _throwWriteFailure('unpause', id);
    final index = _indexOf(id);
    if (index < 0) throw BridgeCallException('container "$id" not found');
    _setDockerPausedState(index, paused: false);
  }

  void _setDockerPausedState(int index, {required bool paused}) {
    final previous = Map<String, Object?>.of(containers[index]);
    final config = Map<String, Object?>.of(
      (previous['configuration'] as Map?)?.cast<String, Object?>() ?? const {},
    );
    final docker = Map<String, Object?>.of(
      (config['docker'] as Map?)?.cast<String, Object?>() ?? const {},
    );
    final state = Map<String, Object?>.of(
      (docker['State'] as Map?)?.cast<String, Object?>() ?? const {},
    );
    state['Status'] = paused ? 'paused' : 'running';
    state['Paused'] = paused;
    docker['State'] = state;
    config['docker'] = docker;
    previous['configuration'] = config;
    previous['docker'] = docker;
    containers[index] = previous;
  }

  @override
  Future<void> containerRename(String id, String newName) async {
    calls.add('containerRename:$id:$newName');
    renameRequests.add(<String, Object?>{'id': id, 'newName': newName});
    _throwWriteFailure('rename', id);
    final index = _indexOf(id);
    if (index < 0) throw BridgeCallException('container "$id" not found');
    if (_indexOf(newName) >= 0) {
      throw BridgeCallException('container "$newName" already exists');
    }
    final previous = Map<String, Object?>.of(containers[index]);
    final config = Map<String, Object?>.of(
      (previous['configuration'] as Map?)?.cast<String, Object?>() ?? const {},
    );
    config['id'] = newName;
    if (config['docker'] is Map) {
      final docker = Map<String, Object?>.of(
        (config['docker']! as Map).cast<String, Object?>(),
      );
      docker['Name'] = '/$newName';
      config['docker'] = docker;
      previous['docker'] = docker;
    }
    previous['id'] = newName;
    previous['configuration'] = config;
    containers[index] = previous;
  }

  @override
  Future<void> containerCopyFrom(
    String id, {
    required String containerPath,
    required String hostPath,
    bool archive = false,
    bool followLink = false,
  }) async {
    calls.add('containerCopyFrom:$id:$containerPath->$hostPath');
    copyRequests.add(<String, Object?>{
      'direction': 'from',
      'id': id,
      'containerPath': containerPath,
      'hostPath': hostPath,
      'archive': archive,
      'followLink': followLink,
    });
    _throwWriteFailure('copyFrom', id);
    if (_indexOf(id) < 0) {
      throw BridgeCallException('container "$id" not found');
    }
  }

  @override
  Future<void> containerCopyTo(
    String id, {
    required String hostPath,
    required String containerPath,
    bool archive = false,
    bool followLink = false,
  }) async {
    calls.add('containerCopyTo:$id:$hostPath->$containerPath');
    copyRequests.add(<String, Object?>{
      'direction': 'to',
      'id': id,
      'hostPath': hostPath,
      'containerPath': containerPath,
      'archive': archive,
      'followLink': followLink,
    });
    _throwWriteFailure('copyTo', id);
    if (_indexOf(id) < 0) {
      throw BridgeCallException('container "$id" not found');
    }
  }

  @override
  Future<BridgeCommandResult> containerPrune({
    List<String> filters = const [],
  }) async {
    calls.add('containerPrune ${filters.join(',')}'.trimRight());
    containerPruneRequests.add(List<String>.unmodifiable(filters));
    final scripted = containerPruneResult;
    if (scripted != null) return scripted;
    final labelFilters = filters
        .where((f) => f.startsWith('label='))
        .map((f) => f.substring(6))
        .toList(growable: false);
    final removed = <String>[];
    final kept = <Map<String, Object?>>[];
    for (final row in containers) {
      final isStopped = row['status'] == 'stopped';
      var matches = isStopped;
      if (matches && labelFilters.isNotEmpty) {
        final config = row['configuration'];
        final labels = config is Map ? config['labels'] : null;
        matches =
            labels is Map &&
            labelFilters.every((filter) {
              final eq = filter.indexOf('=');
              return eq < 0
                  ? labels.containsKey(filter)
                  : labels[filter.substring(0, eq)] == filter.substring(eq + 1);
            });
      }
      if (matches) {
        final config = row['configuration'];
        final docker = config is Map ? config['docker'] : null;
        final dockerId = docker is Map ? docker['Id'] as String? : null;
        removed.add(dockerId ?? _snapshotId(row) ?? '');
      } else {
        kept.add(row);
      }
    }
    containers = kept;
    final buffer = StringBuffer();
    if (removed.isNotEmpty) {
      buffer.writeln('Deleted Containers:');
      for (final id in removed) {
        buffer.writeln(id);
      }
      buffer.writeln();
    }
    buffer.writeln('Total reclaimed space: 0B');
    return BridgeCommandResult(
      exitCode: 0,
      stdout: buffer.toString(),
      stderr: '',
    );
  }

  @override
  Future<BridgeCommandResult> containerTop(
    String id, {
    List<String> psArgs = const [],
  }) async {
    calls.add('containerTop:$id');
    containerTopRequests.add((
      id: id,
      psArgs: List<String>.unmodifiable(psArgs),
    ));
    final scripted = containerTopResults[id];
    if (scripted != null) return scripted;
    if (_indexOf(id) < 0) {
      return BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error: No such container: $id',
      );
    }
    return _jsonOk('UID PID PPID CMD\nroot 1 0 /bin/sh\n');
  }

  @override
  Future<BridgeCommandResult> containerDiff(String id) async {
    calls.add('containerDiff:$id');
    final scripted = containerDiffResults[id];
    if (scripted != null) return scripted;
    if (_indexOf(id) < 0) {
      return BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error: No such container: $id',
      );
    }
    return _ok;
  }

  @override
  Future<String> containerKill(String id, {String signal = 'KILL'}) async {
    calls.add('containerKill:$id signal=$signal');
    killRequests.add(<String, Object?>{'id': id, 'signal': signal});
    _throwWriteFailure('kill', id);
    if (killGate != null) await killGate!.future;
    if (_indexOf(id) < 0) {
      throw BridgeCallException('container "$id" not found');
    }
    if (signal == 'KILL' || signal == 'SIGKILL') {
      _setContainerState(id, 'stopped');
    }
    return containers[_indexOf(id)]['status'] as String? ?? 'unknown';
  }

  @override
  Future<BridgeExecResult> containerExec({
    required String id,
    required List<String> command,
    List<String> env = const [],
    String? workdir,
    String? user,
    int timeoutSeconds = 60,
  }) async {
    calls.add('containerExec:$id');
    execRequests.add(<String, Object?>{
      'id': id,
      'command': command,
      'env': env,
      'workdir': workdir,
      'user': user,
      'timeoutSeconds': timeoutSeconds,
    });
    _throwWriteFailure('exec', id);
    if (execGate != null) await execGate!.future;
    return execResult;
  }

  void _throwWriteFailure(String operation, String id) {
    final failure = writeFailures['$operation:$id'];
    if (failure != null) throw BridgeCallException(failure);
  }

  int _indexOf(String id) {
    return containers.indexWhere((snapshot) {
      if (_snapshotId(snapshot) == id) return true;
      final configuration = snapshot['configuration'];
      final docker = configuration is Map ? configuration['docker'] : null;
      return docker is Map && docker['Id'] == id;
    });
  }

  void _setContainerState(String id, String state) {
    final index = _indexOf(id);
    if (index < 0) {
      throw BridgeCallException('container "$id" not found');
    }
    final previous = containers[index];
    if (previous['status'] == state) return;
    containers[index] = <String, Object?>{
      ...previous,
      'status': state,
      'startedAt': state == 'running' ? DateTime.now().toIso8601String() : null,
    };
  }

  // -- volume domain ---------------------------------------------------------

  final Map<String, Map<String, Object?>> volumes =
      <String, Map<String, Object?>>{};
  final List<Map<String, Object?>> volumeCreateRequests =
      <Map<String, Object?>>[];
  final Map<String, String> volumeCreateFailures = <String, String>{};
  final Map<String, BridgeCommandResult> volumeInspectResults =
      <String, BridgeCommandResult>{};
  final Map<String, String> volumeDeleteFailures = <String, String>{};
  final List<({String name, bool force})> deletedVolumes = [];
  final List<Map<String, Object?>> volumePruneRequests =
      <Map<String, Object?>>[];
  BridgeCommandResult? volumePruneResult;

  @override
  Future<BridgeCommandResult> volumeCreate({
    required String name,
    String? driver,
    Map<String, String> labels = const {},
    Map<String, String> opts = const {},
  }) async {
    calls.add('volumeCreate:$name');
    volumeCreateRequests.add(<String, Object?>{
      'name': name,
      'driver': driver,
      'labels': Map<String, String>.unmodifiable(labels),
      'opts': Map<String, String>.unmodifiable(opts),
    });
    final failure = volumeCreateFailures[name];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    volumes.putIfAbsent(
      name,
      () => <String, Object?>{
        'Name': name,
        'Driver': driver ?? 'local',
        'Scope': 'local',
        'Mountpoint': '/var/lib/docker/volumes/$name/_data',
        'CreatedAt': '2026-11-01T00:00:00Z',
        'Labels': Map<String, String>.of(labels),
        'Options': opts.isEmpty ? null : Map<String, String>.of(opts),
      },
    );
    return BridgeCommandResult(exitCode: 0, stdout: '$name\n', stderr: '');
  }

  @override
  Future<BridgeCommandResult> volumeInspect(String name) async {
    calls.add('volumeInspect:$name');
    final explicit = volumeInspectResults[name];
    if (explicit != null) return explicit;
    final volume = volumes[name];
    if (volume == null) {
      return BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error response from daemon: get $name: no such volume',
      );
    }
    return BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode([volume]),
      stderr: '',
    );
  }

  @override
  Future<BridgeCommandResult> volumeDelete(
    String name, {
    bool force = false,
  }) async {
    calls.add('volumeDelete:$name force=$force');
    deletedVolumes.add((name: name, force: force));
    final failure = volumeDeleteFailures[name];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    final removed =
        volumes.remove(name) != null ||
        volumeInspectResults.remove(name) != null;
    if (!removed && !force) {
      return BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error response from daemon: remove $name: no such volume',
      );
    }
    return BridgeCommandResult(exitCode: 0, stdout: '$name\n', stderr: '');
  }

  @override
  Future<BridgeCommandResult> volumePrune({
    bool all = false,
    List<String> filters = const [],
  }) async {
    calls.add('volumePrune all=$all');
    volumePruneRequests.add(<String, Object?>{
      'all': all,
      'filters': List<String>.unmodifiable(filters),
    });
    final scripted = volumePruneResult;
    if (scripted != null) return scripted;
    final removed = volumes.keys.toList(growable: false);
    volumes.clear();
    final buffer = StringBuffer();
    if (removed.isNotEmpty) {
      buffer.writeln('Deleted Volumes:');
      for (final name in removed) {
        buffer.writeln(name);
      }
      buffer.writeln();
    }
    buffer.writeln('Total reclaimed space: 0B');
    return BridgeCommandResult(
      exitCode: 0,
      stdout: buffer.toString(),
      stderr: '',
    );
  }

  // -- network domain (T6) ---------------------------------------------------

  /// Scripted `container network ls --format json` result.
  BridgeCommandResult networkListResult = _jsonOk('[]');

  /// Scripted inspect results keyed by network id; missing id → exitCode 1
  /// with a "not found"-style stderr (mirrors CLI behaviour).
  final Map<String, BridgeCommandResult> networkInspectResults =
      <String, BridgeCommandResult>{};
  final List<Map<String, Object?>> networkCreateRequests =
      <Map<String, Object?>>[];
  final Map<String, String> networkCreateFailures = <String, String>{};
  final Map<String, String> networkDeleteFailures = <String, String>{};
  final List<String> deletedNetworks = <String>[];
  final List<Map<String, Object?>> networkConnectRequests =
      <Map<String, Object?>>[];
  final List<Map<String, Object?>> networkDisconnectRequests =
      <Map<String, Object?>>[];
  final Map<String, String> networkConnectFailures = <String, String>{};
  final Map<String, String> networkDisconnectFailures = <String, String>{};
  final List<List<String>> networkPruneRequests = <List<String>>[];
  BridgeCommandResult? networkPruneResult;
  int _networkCounter = 0;

  @override
  Future<BridgeCommandResult> networkList() async {
    calls.add('networkList');
    return networkListResult;
  }

  @override
  Future<BridgeCommandResult> networkInspect(String id) async {
    calls.add('networkInspect:$id');
    final explicit = networkInspectResults[id];
    if (explicit != null) return explicit;
    try {
      final decoded = jsonDecode(networkListResult.stdout);
      if (decoded is List) {
        final matches = decoded
            .whereType<Map>()
            .where(
              (entry) =>
                  entry['Name'] == id || entry['Id'] == id || entry['id'] == id,
            )
            .toList(growable: false);
        if (matches.isNotEmpty) {
          return BridgeCommandResult(
            exitCode: 0,
            stdout: jsonEncode(matches),
            stderr: '',
          );
        }
      }
    } on FormatException {
      // Fall through to not-found when list fixture is non-JSON.
    }
    return BridgeCommandResult(
      exitCode: 1,
      stdout: '',
      stderr: 'Error: network "$id" not found',
    );
  }

  @override
  Future<BridgeCommandResult> networkCreate({
    required String name,
    String? driver,
    String? subnet,
    String? gateway,
    bool internal = false,
    Map<String, String> labels = const {},
  }) async {
    calls.add('networkCreate:$name');
    networkCreateRequests.add(<String, Object?>{
      'name': name,
      'driver': driver,
      'subnet': subnet,
      'gateway': gateway,
      'internal': internal,
      'labels': Map<String, String>.unmodifiable(labels),
    });
    final failure = networkCreateFailures[name];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    final list = _decodeFakeNetworks();
    if (list.any((entry) => entry['Name'] == name)) {
      return BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr:
            'Error response from daemon: network with name $name already exists',
      );
    }
    final nativeId = (++_networkCounter).toRadixString(16).padLeft(64, '0');
    final entry = <String, Object?>{
      'Name': name,
      'Id': nativeId,
      'Driver': driver ?? 'bridge',
      'Scope': 'local',
      'Internal': internal,
      'Labels': Map<String, String>.of(labels),
      'IPAM': <String, Object?>{
        'Config': <Object?>[
          if (subnet != null || gateway != null)
            <String, Object?>{'Subnet': ?subnet, 'Gateway': ?gateway},
        ],
      },
    };
    list.add(entry);
    networkListResult = _jsonOk(jsonEncode(list));
    return BridgeCommandResult(exitCode: 0, stdout: '$nativeId\n', stderr: '');
  }

  @override
  Future<BridgeCommandResult> networkDelete(String id) async {
    calls.add('networkDelete:$id');
    deletedNetworks.add(id);
    final failure = networkDeleteFailures[id];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    var removed = networkInspectResults.remove(id) != null;
    final list = _decodeFakeNetworks();
    final before = list.length;
    list.removeWhere(
      (entry) => entry['Name'] == id || entry['Id'] == id || entry['id'] == id,
    );
    if (list.length != before) {
      removed = true;
      networkListResult = _jsonOk(jsonEncode(list));
    }
    if (!removed) {
      return BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error: network "$id" not found',
      );
    }
    return BridgeCommandResult(exitCode: 0, stdout: '$id\n', stderr: '');
  }

  @override
  Future<BridgeCommandResult> networkConnect(
    String network,
    String container, {
    List<String> aliases = const [],
  }) async {
    calls.add('networkConnect:$network:$container');
    networkConnectRequests.add(<String, Object?>{
      'network': network,
      'container': container,
      'aliases': List<String>.unmodifiable(aliases),
    });
    final failure = networkConnectFailures['$network:$container'];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    return _ok;
  }

  @override
  Future<BridgeCommandResult> networkDisconnect(
    String network,
    String container, {
    bool force = false,
  }) async {
    calls.add('networkDisconnect:$network:$container force=$force');
    networkDisconnectRequests.add(<String, Object?>{
      'network': network,
      'container': container,
      'force': force,
    });
    final failure = networkDisconnectFailures['$network:$container'];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    return _ok;
  }

  @override
  Future<BridgeCommandResult> networkPrune({
    List<String> filters = const [],
  }) async {
    calls.add('networkPrune');
    networkPruneRequests.add(List<String>.unmodifiable(filters));
    final scripted = networkPruneResult;
    if (scripted != null) return scripted;
    final list = _decodeFakeNetworks();
    final removed = <String>[];
    final kept = <Map<String, Object?>>[];
    for (final entry in list) {
      final name = entry['Name'] as String? ?? '';
      if (const {'bridge', 'host', 'none'}.contains(name)) {
        kept.add(entry);
      } else {
        removed.add(name);
        networkInspectResults.remove(name);
      }
    }
    networkListResult = _jsonOk(jsonEncode(kept));
    final buffer = StringBuffer();
    if (removed.isNotEmpty) {
      buffer.writeln('Deleted Networks:');
      for (final name in removed) {
        buffer.writeln(name);
      }
    }
    return BridgeCommandResult(
      exitCode: 0,
      stdout: buffer.toString(),
      stderr: '',
    );
  }

  List<Map<String, Object?>> _decodeFakeNetworks() {
    try {
      final decoded = jsonDecode(networkListResult.stdout);
      if (decoded is List) {
        return decoded
            .whereType<Map>()
            .map((e) => Map<String, Object?>.of(e.cast<String, Object?>()))
            .toList();
      }
    } on FormatException {
      // Ignore non-JSON fixtures.
    }
    return <Map<String, Object?>>[];
  }

  // -- compose domain (T6) ---------------------------------------------------

  /// Scripted `docker compose --help` probe. Defaults to "installed"
  /// (exit 0, up/down listed); set to a failure to simulate a missing plugin.
  BridgeCommandResult composeHelpResult = _jsonOk(
    'OVERVIEW: Bring a set of services up and down from a compose file.\n'
    'SUBCOMMANDS:\n  up\n  down\n',
  );

  /// Scripted `docker compose version --format json` result.
  BridgeCommandResult composeVersionResult = _jsonOk('{"version":"v2.32.0"}');

  /// Scripted compose run results consumed one per [composeRun] call;
  /// repeats the last entry when exhausted.
  List<BridgeCommandResult> composeRunScript = <BridgeCommandResult>[_ok];

  @override
  Future<BridgeCommandResult> composeHelp() async {
    calls.add('composeHelp');
    return composeHelpResult;
  }

  @override
  Future<BridgeCommandResult> composeVersion() async {
    calls.add('composeVersion');
    return composeVersionResult;
  }

  final List<Duration?> composeRunTimeouts = <Duration?>[];

  @override
  Future<BridgeCommandResult> composeRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    calls.add('composeRun ${arguments.join(' ')}');
    composeRunTimeouts.add(timeout);
    if (composeRunScript.length > 1) return composeRunScript.removeAt(0);
    return composeRunScript.first;
  }

  BridgeExecResult composeCaptureResult = const BridgeExecResult(
    exitCode: 0,
    stdout: '',
    stderr: '',
  );
  final List<bool> composeCaptureKeepTails = <bool>[];

  @override
  Future<BridgeExecResult> composeCapture(
    List<String> arguments, {
    String? stdin,
    int? timeoutSeconds = 60,
    bool keepTail = false,
  }) async {
    calls.add('composeCapture ${arguments.join(' ')}');
    composeCaptureKeepTails.add(keepTail);
    return composeCaptureResult;
  }

  // -- image domain (T5) -----------------------------------------------------

  /// Current image set as ImageDescription maps (mutate between refreshes
  /// to simulate runtime-side changes).
  List<Map<String, Object?>> images = <Map<String, Object?>>[];

  /// Whether [imageList] throws ("connection invalid") before answering.
  bool imageListThrows = false;

  /// Scripted inspect payloads keyed by reference.
  final Map<String, Map<String, Object?>> imageInspectResponses =
      <String, Map<String, Object?>>{};

  /// Inspect failures keyed by reference (thrown as [BridgeCallException]).
  final Map<String, String> imageInspectFailures = <String, String>{};

  /// Delete failures keyed by reference (thrown as [BridgeCallException]).
  final Map<String, String> imageDeleteFailures = <String, String>{};

  /// Recorded deleted references, in order.
  final List<String> deletedImages = <String>[];

  final List<Map<String, Object?>> imageBuildRequests =
      <Map<String, Object?>>[];
  BridgeCommandResult imageBuildResult = _ok;
  final List<({String source, String target})> imageTagRequests = [];
  final Map<String, String> imageTagFailures = <String, String>{};
  final List<String> imagePushCalls = <String>[];
  BridgeCommandResult imagePushResult = _ok;
  final Map<String, BridgeCommandResult> imageInspectRawResults =
      <String, BridgeCommandResult>{};
  final Map<String, BridgeCommandResult> imageHistoryResults =
      <String, BridgeCommandResult>{};
  final List<Map<String, Object?>> imagePruneRequests =
      <Map<String, Object?>>[];
  BridgeCommandResult? imagePruneResult;

  /// Scripted pull result (ImageDescription map); [pullFailure] (when set)
  /// is thrown as [BridgeCallException] instead. When [pullHangs] is true
  /// the call only resolves after [imagePullCancel] (returns cancelled).
  Map<String, Object?> pullResult = <String, Object?>{
    'reference': 'docker.io/library/alpine:3.19',
    'digest': 'sha256:${'a' * 64}',
    'mediaType': 'application/vnd.oci.image.index.v1+json',
    'sizeBytes': 4096,
  };
  String? pullFailure;
  bool pullHangs = false;

  /// When set, [imagePull] waits for this completer before resolving with
  /// [pullResult]. Tests use it to emit progress events while the pull is
  /// still in flight (an immediate completion would cancel the service's
  /// event subscription before broadcast events are delivered).
  Completer<void>? pullBlocker;

  /// Recorded pulls as "pullId reference platform?" strings.
  final List<String> pullCalls = <String>[];

  /// Recorded cancel calls.
  final List<String> pullCancelCalls = <String>[];

  /// Gates for [pullHangs]: imagePull awaits, imagePullCancel completes.
  final Map<String, Completer<void>> _hangGates = <String, Completer<void>>{};

  /// Test-controlled broadcast of pull progress events.
  final StreamController<BridgeImagePullEvent> pullEventsController =
      StreamController<BridgeImagePullEvent>.broadcast();

  @override
  Future<List<Map<String, Object?>>> imageList() async {
    calls.add('imageList');
    if (imageListThrows) {
      throw const BridgeCallException('connection invalid');
    }
    return images;
  }

  @override
  Future<Map<String, Object?>> imageInspect(String reference) async {
    calls.add('imageInspect:$reference');
    final failure = imageInspectFailures[reference];
    if (failure != null) throw BridgeCallException(failure);
    final response = imageInspectResponses[reference];
    if (response == null) {
      throw BridgeCallException('image with reference $reference not found');
    }
    return response;
  }

  @override
  Future<BridgeCommandResult> imageInspectRaw(String reference) async {
    calls.add('imageInspectRaw:$reference');
    final explicit = imageInspectRawResults[reference];
    if (explicit != null) return explicit;
    final failure = imageInspectFailures[reference];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    final response = imageInspectResponses[reference];
    if (response == null) {
      return BridgeCommandResult(
        exitCode: 1,
        stdout: '',
        stderr: 'Error response from daemon: No such image: $reference',
      );
    }
    return BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode([response]),
      stderr: '',
    );
  }

  @override
  Future<BridgeCommandResult> imageHistory(String reference) async {
    calls.add('imageHistory:$reference');
    final explicit = imageHistoryResults[reference];
    if (explicit != null) return explicit;
    final failure = imageInspectFailures[reference];
    if (failure != null) {
      return BridgeCommandResult(exitCode: 1, stdout: '', stderr: failure);
    }
    return _ok;
  }

  @override
  Future<BridgeCommandResult> imageBuild({
    required String contextDir,
    String? dockerfile,
    String? tag,
    Map<String, String> buildArgs = const {},
    String? target,
    bool noCache = false,
    String? platform,
    Duration? timeout,
  }) async {
    calls.add('imageBuild:$contextDir${tag != null ? ':$tag' : ''}');
    imageBuildRequests.add(<String, Object?>{
      'contextDir': contextDir,
      'dockerfile': dockerfile,
      'tag': tag,
      'buildArgs': Map<String, String>.unmodifiable(buildArgs),
      'target': target,
      'noCache': noCache,
      'platform': platform,
      'timeout': timeout,
    });
    if (imageBuildResult.ok && tag != null) {
      images.add(<String, Object?>{
        'reference': tag,
        'digest': 'sha256:${'b' * 64}',
        'sizeBytes': 1024,
      });
    }
    return imageBuildResult;
  }

  @override
  Future<void> imageTag({
    required String source,
    required String target,
  }) async {
    calls.add('imageTag:$source:$target');
    imageTagRequests.add((source: source, target: target));
    final failure = imageTagFailures[source];
    if (failure != null) throw BridgeCallException(failure);
    final match = images
        .where((img) => img['reference'] == source || img['digest'] == source)
        .firstOrNull;
    if (match == null) {
      throw BridgeCallException('image with reference $source not found');
    }
    images.removeWhere((img) => img['reference'] == target);
    images.add(<String, Object?>{...match, 'reference': target});
  }

  @override
  Future<BridgeCommandResult> imagePush(
    String reference, {
    Duration? timeout,
  }) async {
    calls.add('imagePush:$reference');
    imagePushCalls.add(reference);
    return imagePushResult;
  }

  @override
  Future<BridgeCommandResult> imagePrune({
    bool all = false,
    List<String> filters = const [],
  }) async {
    calls.add('imagePrune all=$all');
    imagePruneRequests.add(<String, Object?>{
      'all': all,
      'filters': List<String>.unmodifiable(filters),
    });
    final scripted = imagePruneResult;
    if (scripted != null) return scripted;
    final removed = <String>[];
    final kept = <Map<String, Object?>>[];
    for (final img in images) {
      final ref = img['reference'] as String? ?? '';
      final lastSlash = ref.lastIndexOf('/');
      final lastColon = ref.lastIndexOf(':');
      final dangling =
          ref.startsWith('sha256:') ||
          ref.contains('@') ||
          lastColon <= lastSlash ||
          ref.endsWith(':<none>');
      if (all || dangling) {
        removed.add(img['digest'] as String? ?? ref);
      } else {
        kept.add(img);
      }
    }
    images = kept;
    final buffer = StringBuffer();
    if (removed.isNotEmpty) {
      buffer.writeln('Deleted Images:');
      for (final id in removed) {
        buffer.writeln('deleted: $id');
      }
      buffer.writeln();
    }
    buffer.writeln('Total reclaimed space: 0B');
    return BridgeCommandResult(
      exitCode: 0,
      stdout: buffer.toString(),
      stderr: '',
    );
  }

  @override
  Future<void> imageDelete(String reference) async {
    calls.add('imageDelete:$reference');
    final failure = imageDeleteFailures[reference];
    if (failure != null) throw BridgeCallException(failure);
    deletedImages.add(reference);
    images.removeWhere((image) => image['reference'] == reference);
  }

  @override
  Future<Map<String, Object?>> imagePull({
    required String pullId,
    required String reference,
    String? platform,
    Duration? timeout,
  }) async {
    calls.add('imagePull:$pullId:$reference:${platform ?? '-'}');
    pullCalls.add('$pullId $reference ${platform ?? '-'}');
    final failure = pullFailure;
    if (failure != null) throw BridgeCallException(failure);
    if (pullHangs) {
      // Resolve only when the test cancels this pull. Completer-based gate
      // (microtask-driven): a `Future.delayed` poll loop is unreliable
      // inside widget tests' fake-async zone.
      final gate = Completer<void>();
      _hangGates[pullId] = gate;
      await gate.future;
      _hangGates.remove(pullId);
      return <String, Object?>{'reference': reference, 'cancelled': true};
    }
    await pullBlocker?.future;
    final result = Map<String, Object?>.of(pullResult);
    result['reference'] = reference;
    images.add(Map<String, Object?>.of(result));
    return result;
  }

  @override
  Future<void> imagePullCancel(String pullId) async {
    calls.add('imagePullCancel:$pullId');
    pullCancelCalls.add(pullId);
    _hangGates[pullId]?.complete();
  }

  @override
  Stream<BridgeImagePullEvent> imagePullEvents() => pullEventsController.stream;

  static String? _snapshotId(Map<String, Object?> snapshot) {
    final config = snapshot['configuration'];
    if (config is Map) return config['id'] as String?;
    return snapshot['id'] as String?;
  }
}

/// Scriptable generic CLI process. Single-subscription controllers retain
/// lines emitted before listeners attach, matching the method-channel adapter.
class FakeBridgeCliProcess implements BridgeCliProcess {
  FakeBridgeCliProcess({this.autoFinishOnTerminate = true});

  final bool autoFinishOnTerminate;
  final StreamController<String> _stdout = StreamController<String>();
  final StreamController<String> _stderr = StreamController<String>();
  final Completer<int> _exit = Completer<int>();
  bool _finished = false;
  int terminateCalls = 0;

  @override
  Stream<String> get stdoutLines => _stdout.stream;

  @override
  Stream<String> get stderrLines => _stderr.stream;

  @override
  Future<int> get exitCode => _exit.future;

  void addStdoutLine(String line) {
    if (!_finished) _stdout.add(line);
  }

  void addStderrLine(String line) {
    if (!_finished) _stderr.add(line);
  }

  void finish(int exitCode) {
    if (_finished) return;
    _finished = true;
    _exit.complete(exitCode);
    unawaited(_stdout.close());
    unawaited(_stderr.close());
  }

  @override
  Future<void> terminate() async {
    terminateCalls += 1;
    if (autoFinishOnTerminate) finish(143);
  }
}
