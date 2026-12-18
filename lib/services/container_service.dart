library;

// Public named parameter `bridge` keeps its name; the initializing-formals
// lint cannot apply to private fields (same pattern as mcp_server.dart).
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../bridge/container_bridge.dart';
import 'container_logs_parser.dart';
import 'container_models.dart';
import 'errors.dart';
import 'image_models.dart';
import 'resource_events.dart';
import 'system_parser.dart';

class ContainerQuery {
  const ContainerQuery({this.includeStopped = true, this.label, this.state});

  /// When false, only running containers are returned (MCP `all: false`).
  final bool includeStopped;

  /// Exact `key=value` label match, e.g. `com.ghost233.compose.project=web`.
  final String? label;

  /// Optional exact lifecycle state filter.
  final ContainerState? state;
}

/// A transient Service-layer activity. Native [ContainerState] remains a
/// four-state runtime fact; these values describe an in-flight write and are
/// shared by every UI/MCP subscriber rather than being written into raw JSON.
enum ContainerActivity { creating, starting, stopping, restarting, deleting }

enum _ContainerWriteKind {
  create,
  start,
  stop,
  restart,
  delete,
  kill,
  exec,
  pause,
  unpause,
  rename,
  copyFrom,
  copyTo,
}

/// Exit code and bounded, separately captured output from a one-shot process.
class ContainerExecResult {
  const ContainerExecResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
    this.stdoutTruncated = false,
    this.stderrTruncated = false,
  });

  static const int maxOutputBytes = 64 * 1024;

  final int exitCode;
  final String stdout;
  final String stderr;
  final bool stdoutTruncated;
  final bool stderrTruncated;

  bool get truncated => stdoutTruncated || stderrTruncated;

  Map<String, Object?> toJson() => <String, Object?>{
    'exitCode': exitCode,
    'stdout': stdout,
    'stderr': stderr,
    'truncated': truncated,
  };
}

class ContainerService {
  ContainerService({
    required ContainerBridge bridge,
    Duration? foregroundInterval,
    Duration? backgroundInterval,
    ResourceChangeBus? events,
    Future<Set<String>> Function()? readProtectedContainerIds,
  }) : _bridge = bridge,
       foregroundInterval = foregroundInterval ?? const Duration(seconds: 2),
       backgroundInterval = backgroundInterval ?? const Duration(seconds: 10),
       _events = events,
       _readProtectedContainerIds = readProtectedContainerIds;

  static const String builtinRoleLabel = 'com.ghost233.resource.role';

  final ContainerBridge _bridge;
  final ResourceChangeBus? _events;
  final Future<Set<String>> Function()? _readProtectedContainerIds;

  /// Poll cadence while the container page is visible.
  final Duration foregroundInterval;

  /// Poll cadence while the app is in the background.
  final Duration backgroundInterval;

  final StreamController<List<ContainerSnapshotInfo>> _snapshots =
      StreamController<List<ContainerSnapshotInfo>>.broadcast();
  final StreamController<Map<String, ContainerActivity>> _activityChanges =
      StreamController<Map<String, ContainerActivity>>.broadcast();
  final StreamController<List<ContainerStatsSample>> _statsHistoryChanges =
      StreamController<List<ContainerStatsSample>>.broadcast();
  final Map<String, ContainerActivity> _activities =
      <String, ContainerActivity>{};
  final Map<String, List<_PendingContainerOperation<dynamic>>> _operations =
      <String, List<_PendingContainerOperation<dynamic>>>{};
  final Set<String> _workspaceReleases = {};
  final Map<String, _StatsHistoryRing> _statsHistories =
      <String, _StatsHistoryRing>{};

  Timer? _pollTimer;
  void Function(Object)? _pollOnError;
  Future<List<ContainerSnapshotInfo>>? _refreshFuture;
  bool _statsSampleInFlight = false;
  bool _disposed = false;
  bool _foreground = true;
  String? _statsTargetId;
  int _statsGeneration = 0;
  int? _lastCpuUsageUsec;
  DateTime? _lastStatsTimestamp;
  List<ContainerSnapshotInfo> _lastSnapshot = const [];
  final Map<String, ContainerSnapshotInfo> _pendingCreates =
      <String, ContainerSnapshotInfo>{};

  /// Broadcast stream of parsed snapshots, one event per successful refresh.
  Stream<List<ContainerSnapshotInfo>> get snapshots => _snapshots.stream;

  /// Latest runtime snapshots with pending-create overlays applied. Native
  /// four-state facts remain separate from transient activity metadata.
  List<ContainerSnapshotInfo> get currentContainers {
    final result = <ContainerSnapshotInfo>[..._lastSnapshot];
    for (final entry in _pendingCreates.entries) {
      if (!_lastSnapshot.any((container) => container.id == entry.key)) {
        result.add(entry.value);
      }
    }
    return List<ContainerSnapshotInfo>.unmodifiable(result);
  }

  /// Current transient writes keyed by container id.
  Map<String, ContainerActivity> get currentActivities =>
      Map<String, ContainerActivity>.unmodifiable(_activities);

  Stream<Map<String, ContainerActivity>> get activityChanges =>
      _activityChanges.stream;

  ContainerActivity? activityFor(String id) => _activities[id];

  /// Selects the single container sampled by foreground polling. Changing the
  /// target clears all retained history and notifies listeners immediately.
  void setStatsTarget(String? id) {
    if (_statsTargetId == id) return;
    _statsTargetId = id;
    _clearStatsHistory();
    if (id != null && _foreground && _pollTimer != null && !_disposed) {
      unawaited(_sampleStats(id));
    }
  }

  /// Clears the stats target only if it currently matches [id].
  void clearStatsTarget(String id) {
    if (_statsTargetId != id) return;
    setStatsTarget(null);
  }

  void _clearStatsHistory() {
    _statsGeneration += 1;
    _statsHistories.clear();
    _lastCpuUsageUsec = null;
    _lastStatsTimestamp = null;
    if (!_statsHistoryChanges.isClosed) {
      _statsHistoryChanges.add(const []);
    }
  }

  /// Read-only chronological samples for the current stats target.
  List<ContainerStatsSample> statsHistoryFor(String id) {
    if (_statsTargetId != id) return const [];
    return _statsHistories[id]?.snapshot() ?? const [];
  }

  /// Emits the current target's read-only history after each accepted sample,
  /// and an empty history when target or lifecycle changes clear it.
  Stream<List<ContainerStatsSample>> get statsHistoryChanges =>
      _statsHistoryChanges.stream;

  /// Starts adaptive polling; [foreground] selects the cadence. Calling
  /// again re-schedules — use it on app lifecycle transitions. A foreground
  /// transition clears stats history and suspends sampling while backgrounded.
  void startPolling({
    required bool foreground,
    void Function(Object)? onError,
  }) {
    if (_disposed) return;
    _pollOnError = onError;
    if (_foreground != foreground) {
      _foreground = foreground;
      _clearStatsHistory();
    }
    _pollTimer?.cancel();
    _pollTimer = null;
    final interval = foreground ? foregroundInterval : backgroundInterval;
    if (interval <= Duration.zero) return;
    _schedule(interval, foreground: foreground, onError: onError);
  }

  /// Switches between foreground and background polling cadences.
  /// If polling is currently active, reschedules using [backgroundInterval]
  /// (or pauses when [backgroundInterval] is zero/negative).
  void setBackgroundMode(bool background) {
    final foreground = !background;
    if (_foreground == foreground) return;
    if (_pollTimer != null) {
      startPolling(foreground: foreground, onError: _pollOnError);
    } else {
      _foreground = foreground;
      _clearStatsHistory();
    }
  }

  void stopPolling() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  void _schedule(
    Duration interval, {
    Duration? delay,
    required bool foreground,
    void Function(Object)? onError,
  }) {
    if (_disposed) return;
    late final Timer timer;
    timer = Timer(delay ?? interval, () async {
      if (_disposed || !identical(_pollTimer, timer)) return;
      final started = DateTime.now();
      final targetId = _statsTargetId;
      final futures = <Future<void>>[
        refresh().then(
          (_) {},
          onError: (Object error) {
            if (!_disposed && identical(_pollTimer, timer)) {
              onError?.call(error);
            }
          },
        ),
        if (foreground && targetId != null) _sampleStats(targetId),
      ];
      await Future.wait(futures);
      if (!_disposed && identical(_pollTimer, timer)) {
        final rawElapsed = DateTime.now().difference(started);
        final elapsed = rawElapsed.isNegative ? Duration.zero : rawElapsed;
        final nextDelay = elapsed >= interval
            ? Duration.zero
            : interval - elapsed;
        _schedule(
          interval,
          delay: nextDelay,
          foreground: foreground,
          onError: onError,
        );
      }
    });
    _pollTimer = timer;
  }

  Future<List<ContainerSnapshotInfo>> refresh() {
    final inFlight = _refreshFuture;
    if (inFlight != null) return inFlight;
    final future = _doRefresh().whenComplete(() {
      _refreshFuture = null;
    });
    _refreshFuture = future;
    return future;
  }

  Future<List<ContainerSnapshotInfo>> _doRefresh() async {
    _lastSnapshot = await readRuntimeContainers();
    final snapshot = currentContainers;
    if (!_snapshots.isClosed) _snapshots.add(snapshot);
    return snapshot;
  }

  /// Reads Docker directly without cached snapshots or pending UI writes.
  Future<List<ContainerSnapshotInfo>> readRuntimeContainers({
    List<String> labels = const [],
  }) async {
    try {
      final rows = labels.isEmpty
          ? await _bridge.containerList()
          : await _bridge.containerListByLabels(labels);
      return rows.map(ContainerSnapshotInfo.fromMap).toList(growable: false);
    } on BridgeCallException catch (error) {
      throw mapContainerFailure(error, operation: 'list');
    }
  }

  /// Local image choices for the create form. This is read-only and never
  /// pulls; an absent reference must be resolved on the Images page first.
  Future<List<ImageInfo>> listLocalImages() async {
    try {
      final raw = await _bridge.imageList();
      return raw
          .map(ImageInfo.fromMap)
          .where((image) => image.reference.isNotEmpty)
          .toList(growable: false);
    } on BridgeCallException catch (error) {
      throw mapContainerFailure(error, operation: 'image list');
    }
  }

  /// Fresh list with [query] applied (Service-layer filtering).
  Future<List<ContainerSnapshotInfo>> listContainers(
    ContainerQuery query,
  ) async {
    return applyQuery(await refresh(), query);
  }

  /// Pure filter — exposed for tests.
  static List<ContainerSnapshotInfo> applyQuery(
    List<ContainerSnapshotInfo> containers,
    ContainerQuery query,
  ) {
    return containers
        .where((container) {
          if (!query.includeStopped &&
              container.state != ContainerState.running) {
            return false;
          }
          if (query.state != null && container.state != query.state) {
            return false;
          }
          final label = query.label;
          if (label != null) {
            final eq = label.indexOf('=');
            if (eq <= 0) return false;
            final key = label.substring(0, eq);
            final value = label.substring(eq + 1);
            if (container.labels[key] != value) return false;
          }
          return true;
        })
        .toList(growable: false);
  }

  /// A validated identifier for the actual daemon selected by Docker.
  Future<String?> readEngineId() => readDockerEngineId(_bridge);

  bool hasContainerOperation(String name, String id) =>
      [name, id].any((key) => _operations[key]?.isNotEmpty ?? false);

  /// Full inspect (configuration included) for one container.
  Future<ContainerSnapshotInfo> inspect(String id) async {
    final reference = _validReference(id);
    try {
      return ContainerSnapshotInfo.fromMap(
        await _bridge.containerInspect(reference),
      );
    } on BridgeCallException catch (e) {
      throw mapContainerFailure(e, operation: 'inspect', id: reference);
    }
  }

  /// Cleanup relies on an authoritative inventory when the CLI reports a
  /// missing object. The generic error mapping can also match missing contexts.
  Future<ContainerSnapshotInfo?> inspectForCleanup(
    String reference, {
    Future<List<ContainerSnapshotInfo>> Function()? readInventory,
  }) async {
    try {
      return await inspect(reference);
    } on GcmException catch (error) {
      if (error.code != GcmErrorCode.notFound) rethrow;
      if (readInventory != null) {
        // A previously read inventory cannot validate a later endpoint failure.
        final cause = error.cause;
        if (cause is! BridgeCallException ||
            !cause.message
                .split('\n')
                .any(
                  (line) =>
                      line.trim().endsWith('No such container: $reference') ||
                      line.trim().endsWith('No such object: $reference') ||
                      line.trim() == 'container "$reference" not found',
                )) {
          rethrow;
        }
      }
      final inventory = await (readInventory ?? readRuntimeContainers)();
      final live = inventory
          .where((row) => row.dockerId == reference || row.id == reference)
          .firstOrNull;
      if (live != null) return live;
      final ids = inventory.map((row) => row.dockerId).toSet();
      if (ids.contains(null) || ids.length != inventory.length) {
        throw const GcmException(
          GcmErrorCode.runtimeUnavailable,
          '容器清单不完整，无法核对原生身份。',
        );
      }
      return null;
    }
  }

  /// Single stats snapshot. Fails with [GcmErrorCode.conflict] when the
  /// container is not running (upstream behaviour) — callers that want
  /// zeros for stopped containers handle it at the adaptor.
  Future<ContainerStatsInfo> stats(String id) async {
    final reference = _validReference(id);
    try {
      return ContainerStatsInfo.fromMap(
        await _bridge.containerStats(reference),
      );
    } on BridgeCallException catch (e) {
      throw mapContainerFailure(e, operation: 'stats', id: reference);
    }
  }

  Future<void> _sampleStats(String id) async {
    if (!_foreground || _statsSampleInFlight || _disposed) return;
    _statsSampleInFlight = true;
    final generation = _statsGeneration;
    try {
      final ContainerStatsInfo snapshot;
      try {
        snapshot = await stats(id);
      } catch (_) {
        // A failed stats request produces no sample and no fabricated zeros.
        return;
      }
      if (_disposed ||
          !_foreground ||
          _statsTargetId != id ||
          _statsGeneration != generation) {
        return;
      }

      final timestamp = DateTime.now();
      final cpuUsageUsec = snapshot.cpuUsageUsec;
      final previousCpuUsageUsec = _lastCpuUsageUsec;
      final previousTimestamp = _lastStatsTimestamp;
      double? cpuPercent = snapshot.cpuPercent;
      if (cpuUsageUsec != null &&
          previousCpuUsageUsec != null &&
          previousTimestamp != null) {
        final elapsedMicroseconds = timestamp
            .difference(previousTimestamp)
            .inMicroseconds;
        final delta = cpuUsageUsec - previousCpuUsageUsec;
        if (elapsedMicroseconds > 0 && delta >= 0) {
          cpuPercent = delta * 100 / elapsedMicroseconds;
        }
      }
      _lastCpuUsageUsec = cpuUsageUsec;
      _lastStatsTimestamp = timestamp;

      final history = _statsHistories.putIfAbsent(id, _StatsHistoryRing.new);
      history.add(
        ContainerStatsSample(
          timestamp: timestamp,
          cpuPercent: cpuPercent,
          memoryBytes: snapshot.memoryUsageBytes,
          networkRxBytes: snapshot.networkRxBytes,
          networkTxBytes: snapshot.networkTxBytes,
          diskReadBytes: snapshot.blockReadBytes,
          diskWriteBytes: snapshot.blockWriteBytes,
        ),
      );
      if (!_statsHistoryChanges.isClosed) {
        _statsHistoryChanges.add(statsHistoryFor(id));
      }
    } finally {
      _statsSampleInFlight = false;
    }
  }

  /// Execute one non-TTY process in a running container. A non-zero process
  /// exit is returned as data; bridge/runtime failures remain structured
  /// exceptions. stdout and stderr are independently capped at 64 KiB.
  Future<ContainerExecResult> exec(
    String id, {
    required List<String> command,
    Map<String, String> env = const {},
    String? workdir,
    String? user,
    int timeoutSeconds = 60,
  }) {
    final containerId = _validReference(id);
    if (command.isEmpty || command.first.trim().isEmpty) {
      return Future<ContainerExecResult>.error(
        const GcmException(
          GcmErrorCode.invalidArgument,
          'Exec command must contain a non-empty executable.',
        ),
      );
    }
    if (timeoutSeconds < 1 || timeoutSeconds > 600) {
      return Future<ContainerExecResult>.error(
        const GcmException(
          GcmErrorCode.invalidArgument,
          'Exec timeout must be between 1 and 600 seconds.',
        ),
      );
    }
    if (user != null &&
        (user.trim().isEmpty ||
            user.contains('\u0000') ||
            user.contains('\r') ||
            user.contains('\n'))) {
      return Future<ContainerExecResult>.error(
        const GcmException(
          GcmErrorCode.invalidArgument,
          'Exec user must be non-empty and contain no control characters.',
        ),
      );
    }
    for (final entry in env.entries) {
      if (entry.key.isEmpty ||
          entry.key.contains('=') ||
          entry.key.contains('\u0000') ||
          entry.value.contains('\u0000')) {
        return Future<ContainerExecResult>.error(
          GcmException(
            GcmErrorCode.invalidArgument,
            'Invalid exec environment entry: "${entry.key}".',
          ),
        );
      }
    }
    final current = _containerOrNull(containerId);
    if (current != null && current.state != ContainerState.running) {
      return Future<ContainerExecResult>.error(
        GcmException(
          GcmErrorCode.conflict,
          'Container "$containerId" is not running; exec requires a running '
          'container.',
          hint: 'Start the container first.',
        ),
      );
    }
    final environment = env.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .toList(growable: false);
    return _enqueue<ContainerExecResult>(
      id: containerId,
      kind: _ContainerWriteKind.exec,
      activity: null,
      action: () async {
        final inspected = await inspect(containerId);
        if (inspected.state != ContainerState.running) {
          throw GcmException(
            GcmErrorCode.conflict,
            'Container "$containerId" is not running; exec requires a '
            'running container.',
            hint: 'Start the container first.',
          );
        }
        final result = await _bridge.containerExec(
          id: containerId,
          command: command,
          env: environment,
          workdir: workdir,
          user: user,
          timeoutSeconds: timeoutSeconds,
        );
        if (result.timedOut) {
          throw GcmException(
            GcmErrorCode.timeout,
            'Exec in container "$containerId" timed out after '
            '$timeoutSeconds seconds.',
            hint: 'The process may still be running inside the container.',
            source: 'cli',
          );
        }
        final stdout = _boundedOutput(result.stdout);
        final stderr = _boundedOutput(result.stderr);
        return ContainerExecResult(
          exitCode: result.exitCode,
          stdout: stdout.value,
          stderr: stderr.value,
          stdoutTruncated: result.stdoutTruncated || stdout.truncated,
          stderrTruncated: result.stderrTruncated || stderr.truncated,
        );
      },
    );
  }

  /// Create a container from a local image and optionally start it.
  Future<String> create({
    String? id,
    required String image,
    List<String> command = const [],
    List<String> env = const [],
    List<String> ports = const [],
    String? network,
    List<Map<String, Object?>> mounts = const [],
    Map<String, String> labels = const {},
    bool start = false,
  }) {
    final containerId = id == null ? _generatedContainerId() : _validName(id);
    final reference = image.trim();
    if (reference.isEmpty) {
      return Future<String>.error(
        const GcmException(GcmErrorCode.invalidArgument, 'Image is required.'),
      );
    }
    try {
      validateImageReference(image);
    } on GcmException catch (error) {
      return Future<String>.error(error);
    }
    for (final variable in env) {
      final equals = variable.indexOf('=');
      if (equals <= 0) {
        return Future<String>.error(
          GcmException(
            GcmErrorCode.invalidArgument,
            'Environment entries must use KEY=VALUE: "$variable".',
          ),
        );
      }
      final key = variable.substring(0, equals);
      final value = variable.substring(equals + 1);
      final trimmedKey = key.trim();
      if (trimmedKey.isEmpty ||
          trimmedKey.startsWith('-') ||
          _hasControlChars(key) ||
          _hasNulOrNewline(value)) {
        return Future<String>.error(
          GcmException(
            GcmErrorCode.invalidArgument,
            'Invalid environment entry "$key".',
          ),
        );
      }
    }
    final normalizedPorts = <String>[];
    try {
      for (final port in ports) {
        normalizedPorts.add(_validPort(port));
      }
    } on GcmException catch (error) {
      return Future<String>.error(error);
    }
    final normalizedNetwork = network?.trim();
    if (network != null && normalizedNetwork!.isEmpty) {
      return Future<String>.error(
        const GcmException(
          GcmErrorCode.invalidArgument,
          'Network must not be blank.',
        ),
      );
    }
    if (network != null &&
        (normalizedNetwork!.startsWith('-') ||
            RegExp(r'\s').hasMatch(normalizedNetwork) ||
            _hasControlChars(network))) {
      return Future<String>.error(
        GcmException(
          GcmErrorCode.invalidArgument,
          'Invalid network "$network".',
        ),
      );
    }
    final normalizedMounts = <Map<String, Object?>>[];
    for (final mount in mounts) {
      final rawType = mount['type'];
      final type = rawType == null ? 'bind' : '$rawType'.trim();
      if (type != 'bind' && type != 'volume' && type != 'tmpfs') {
        return Future<String>.error(
          GcmException(
            GcmErrorCode.invalidArgument,
            'Unsupported mount type "$type". Use bind, volume, or tmpfs.',
          ),
        );
      }
      final source = mount['source'];
      final target = mount['target'];
      final readonly = mount['readonly'] ?? false;
      if (target is! String || !target.startsWith('/') || readonly is! bool) {
        return Future<String>.error(
          const GcmException(
            GcmErrorCode.invalidArgument,
            'Each mount needs an absolute target; readonly must be a boolean.',
          ),
        );
      }
      if (type == 'tmpfs') {
        if (_hasUnsafeMountChars(target)) {
          return Future<String>.error(
            const GcmException(
              GcmErrorCode.invalidArgument,
              'Mount target must not contain commas, quotes, or newlines.',
            ),
          );
        }
        normalizedMounts.add(<String, Object?>{
          'type': 'tmpfs',
          'target': target,
          'readonly': readonly,
        });
        continue;
      }
      if (source is! String || source.trim().isEmpty) {
        return Future<String>.error(
          const GcmException(
            GcmErrorCode.invalidArgument,
            'Each mount needs a source and an absolute target; readonly '
            'must be a boolean.',
          ),
        );
      }
      final trimmedSource = source.trim();
      if (_hasUnsafeMountChars(trimmedSource) || _hasUnsafeMountChars(target)) {
        return Future<String>.error(
          const GcmException(
            GcmErrorCode.invalidArgument,
            'Mount source and target must not contain commas, quotes, or newlines.',
          ),
        );
      }
      normalizedMounts.add(<String, Object?>{
        if (rawType != null) 'type': type,
        'source': trimmedSource,
        'target': target,
        'readonly': readonly,
      });
    }
    final normalizedLabels = <String, String>{};
    for (final entry in labels.entries) {
      final key = entry.key.trim();
      if (key.isEmpty) {
        return Future<String>.error(
          const GcmException(
            GcmErrorCode.invalidArgument,
            'Label keys must not be blank.',
          ),
        );
      }
      if (key.startsWith('-') ||
          key.contains('=') ||
          _hasControlChars(entry.key) ||
          _hasNulOrNewline(entry.value)) {
        return Future<String>.error(
          GcmException(
            GcmErrorCode.invalidArgument,
            'Invalid label entry "${entry.key}".',
          ),
        );
      }
      normalizedLabels[key] = entry.value;
    }

    var created = false;
    return _enqueue<String>(
      id: containerId,
      kind: _ContainerWriteKind.create,
      activity: ContainerActivity.creating,
      image: reference,
      action: () async {
        final previous = _containerOrNull(containerId);
        if (previous == null) {
          _pendingCreates[containerId] = ContainerSnapshotInfo.fromMap(
            <String, Object?>{
              'status': ContainerState.stopped.wireName,
              'configuration': <String, Object?>{
                'id': containerId,
                'image': <String, Object?>{'reference': reference},
                'labels': normalizedLabels,
                'mounts': normalizedMounts,
              },
              'networks': normalizedNetwork == null
                  ? const <Object?>[]
                  : <Object?>[
                      <String, Object?>{'network': normalizedNetwork},
                    ],
              'ports': const <Object?>[],
            },
          );
          if (!_snapshots.isClosed) _snapshots.add(currentContainers);
        }
        try {
          await _bridge.containerCreate(
            id: containerId,
            image: reference,
            command: List<String>.unmodifiable(command),
            env: List<String>.unmodifiable(env),
            ports: List<String>.unmodifiable(normalizedPorts),
            network: normalizedNetwork,
            mounts: List<Map<String, Object?>>.unmodifiable(normalizedMounts),
            labels: Map<String, String>.unmodifiable(normalizedLabels),
          );
          created = true;
          _pendingCreates.remove(containerId);
          await refresh();
          if (start) {
            _setActivity(containerId, ContainerActivity.starting);
            await _bridge.containerStart(containerId);
            await refresh();
          }
          _events?.emitOne(ResourceDomain.containers);
          return containerId;
        } catch (error) {
          if (!created && previous == null) {
            _pendingCreates.remove(containerId);
            if (!_snapshots.isClosed) _snapshots.add(currentContainers);
          }
          if (created) {
            final mapped = switch (error) {
              GcmException failure => failure,
              BridgeCallException failure => mapContainerFailure(
                failure,
                operation: 'create',
                id: containerId,
                image: reference,
              ),
              _ => GcmException(
                GcmErrorCode.internal,
                'Container "$containerId" was created, but follow-up failed: '
                '$error',
                cause: error,
              ),
            };
            throw _CreatedContainerFailure(containerId, mapped);
          }
          rethrow;
        }
      },
    );
  }

  Future<void> start(String id, {String? dockerId}) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.start,
      activity: ContainerActivity.starting,
      parameters: dockerId,
      action: () async {
        await _bridge.containerStart(reference);
        _updateActionState(containerId, dockerId, ContainerState.running);
        _events?.emitOne(ResourceDomain.containers);
      },
    );
  }

  Future<bool> stop(String id, {int timeoutSeconds = 5, String? dockerId}) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    final timeout = _validTimeout(timeoutSeconds);
    return _enqueue<bool>(
      id: containerId,
      kind: _ContainerWriteKind.stop,
      activity: ContainerActivity.stopping,
      parameters: dockerId == null ? timeout : (dockerId, timeout),
      action: () async {
        final stoppedGracefully = await _bridge.containerStop(
          reference,
          timeoutSeconds: timeout,
        );
        _updateActionState(containerId, dockerId, ContainerState.stopped);
        _events?.emitOne(ResourceDomain.containers);
        return stoppedGracefully;
      },
    );
  }

  /// Composite stop (five-second grace, then native SIGKILL) followed by
  /// start. It is intentionally not atomic and runs under one resource lock.
  Future<void> restart(String id, {int timeoutSeconds = 5, String? dockerId}) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    final timeout = _validTimeout(timeoutSeconds);
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.restart,
      activity: ContainerActivity.restarting,
      parameters: dockerId == null ? timeout : (dockerId, timeout),
      action: () async {
        await _bridge.containerStop(reference, timeoutSeconds: timeout);
        _updateActionState(containerId, dockerId, ContainerState.stopped);
        await _bridge.containerStart(reference);
        _updateActionState(containerId, dockerId, ContainerState.running);
        _events?.emitOne(ResourceDomain.containers);
      },
    );
  }

  Future<void> delete(String id, {bool force = false, String? dockerId}) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.delete,
      activity: ContainerActivity.deleting,
      parameters: dockerId == null ? force : (dockerId, force),
      action: () async {
        ContainerSnapshotInfo? current = _containerOrNull(containerId);
        if (current == null ||
            (dockerId != null && current.dockerId != dockerId)) {
          try {
            current = await inspect(reference);
          } on GcmException catch (error) {
            if (error.code == GcmErrorCode.notFound) {
              if (dockerId == null ||
                  _containerOrNull(containerId)?.dockerId == dockerId) {
                _removeContainer(containerId);
              }
              return;
            }
            rethrow;
          }
        }
        if (current.labels[builtinRoleLabel]?.isNotEmpty == true) {
          throw GcmException(
            GcmErrorCode.conflict,
            'Container "$containerId" is marked as a built-in/protected resource.',
          );
        }
        if (current.state == ContainerState.stopping) {
          throw _stoppingConflict(containerId);
        }
        if (current.state == ContainerState.running && !force) {
          throw GcmException(
            GcmErrorCode.conflict,
            'Container "$containerId" is running.',
            hint: 'Stop it first, or explicitly request force deletion.',
          );
        }
        try {
          await _bridge.containerDelete(reference, force: force);
        } on BridgeCallException catch (error) {
          final mapped = mapContainerFailure(
            error,
            operation: 'delete',
            id: containerId,
          );
          if (mapped.code != GcmErrorCode.notFound) throw mapped;
        }
        if (dockerId == null ||
            _containerOrNull(containerId)?.dockerId == dockerId) {
          _removeContainer(containerId);
        }
        _events?.emitOne(ResourceDomain.containers);
      },
    );
  }

  void _updateActionState(String id, String? dockerId, ContainerState state) {
    if (dockerId == null || _containerOrNull(id)?.dockerId == dockerId) {
      _upsertContainer(id, state);
    }
  }

  /// Pauses all processes inside a running container (`docker container pause`).
  Future<void> pause(String id, {String? dockerId}) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.pause,
      activity: null,
      parameters: dockerId,
      action: () async {
        await _bridge.containerPause(reference);
        if (dockerId == null ||
            _containerOrNull(containerId)?.dockerId == dockerId) {
          _updatePausedState(containerId, paused: true);
        }
        _events?.emitOne(ResourceDomain.containers);
      },
    );
  }

  /// Resumes a paused container (`docker container unpause`).
  Future<void> unpause(String id, {String? dockerId}) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.unpause,
      activity: null,
      parameters: dockerId,
      action: () async {
        await _bridge.containerUnpause(reference);
        if (dockerId == null ||
            _containerOrNull(containerId)?.dockerId == dockerId) {
          _updatePausedState(containerId, paused: false);
        }
        _events?.emitOne(ResourceDomain.containers);
      },
    );
  }

  /// Renames a container (`docker container rename`).
  Future<void> rename(String id, String newName, {String? dockerId}) {
    final containerId = _validReference(id);
    final targetName = _validName(newName);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    if (targetName == containerId) {
      return Future<void>.error(
        const GcmException(
          GcmErrorCode.invalidArgument,
          'New container name must differ from the current name.',
        ),
      );
    }
    if (_workspaceReleases.contains(targetName)) {
      return Future<void>.error(
        const GcmException(GcmErrorCode.conflict, '目标容器名正在释放。'),
      );
    }
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.rename,
      activity: null,
      parameters: (dockerId, targetName),
      action: () async {
        await _bridge.containerRename(reference, targetName);
        if (dockerId == null ||
            _containerOrNull(containerId)?.dockerId == dockerId) {
          _renameCachedContainer(containerId, targetName);
        }
        _events?.emitOne(ResourceDomain.containers);
      },
    );
  }

  /// Copies files/folders from a container to an absolute local [hostPath].
  Future<void> copyFromContainer(
    String id, {
    required String containerPath,
    required String hostPath,
    bool archive = false,
    bool followLink = false,
    String? dockerId,
  }) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    final src = _validCopyPath(containerPath, label: 'containerPath');
    final dst = _validCopyPath(
      hostPath,
      label: 'hostPath',
      requireAbsolute: true,
      rejectColon: true,
    );
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.copyFrom,
      activity: null,
      parameters: (reference, src, dst, archive, followLink),
      action: () => _bridge.containerCopyFrom(
        reference,
        containerPath: src,
        hostPath: dst,
        archive: archive,
        followLink: followLink,
      ),
    );
  }

  /// Copies files/folders from an absolute local [hostPath] into a container.
  Future<void> copyToContainer(
    String id, {
    required String hostPath,
    required String containerPath,
    bool archive = false,
    bool followLink = false,
    String? dockerId,
  }) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    final src = _validCopyPath(
      hostPath,
      label: 'hostPath',
      requireAbsolute: true,
      rejectColon: true,
    );
    final dst = _validCopyPath(containerPath, label: 'containerPath');
    return _enqueue<void>(
      id: containerId,
      kind: _ContainerWriteKind.copyTo,
      activity: null,
      parameters: (reference, src, dst, archive, followLink),
      action: () async {
        await _bridge.containerCopyTo(
          reference,
          hostPath: src,
          containerPath: dst,
          archive: archive,
          followLink: followLink,
        );
        _events?.emitOne(ResourceDomain.containers);
      },
    );
  }

  /// Validates that pruning stopped containers will not remove any built-in or
  /// protected container (or run concurrently with an active workspace release).
  ///
  /// Returns the names and full Docker IDs of unprotected stopped containers
  /// that would be removed, so `system_prune` can evaluate cascading network
  /// and volume usage as if those containers were already gone.
  Future<Set<String>> ensurePruneStoppedAllowed({
    String? labelFilter,
    Future<Set<String>> Function()? readProtectedContainerIds,
  }) async => (await _preparePruneStopped(
    labelFilter: labelFilter,
    readProtectedContainerIds: readProtectedContainerIds,
  )).candidateIds;

  Future<({List<String> filters, Set<String> candidateIds})>
  _preparePruneStopped({
    String? labelFilter,
    Future<Set<String>> Function()? readProtectedContainerIds,
  }) async {
    if (_disposed) throw _disposedError('*');
    if (_workspaceReleases.isNotEmpty) {
      throw const GcmException(
        GcmErrorCode.conflict,
        'A workspace release is in progress; refusing blind container prune.',
      );
    }
    final filters = <String>[];
    String? trimmedLabel;
    if (labelFilter != null) {
      final trimmed = labelFilter.trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith('-') ||
          trimmed.contains('\u0000') ||
          trimmed.contains('\r') ||
          trimmed.contains('\n')) {
        throw GcmException(
          GcmErrorCode.invalidArgument,
          'Invalid labelFilter "$labelFilter".',
        );
      }
      trimmedLabel = trimmed;
      filters.add('label=$trimmed');
    }
    final candidates =
        (await readRuntimeContainers(
              labels: trimmedLabel == null
                  ? const <String>[]
                  : <String>[trimmedLabel],
            ))
            .where((container) {
              if (container.state != ContainerState.stopped) return false;
              if (trimmedLabel == null) return true;
              final eq = trimmedLabel.indexOf('=');
              if (eq < 0) return container.labels.containsKey(trimmedLabel);
              return container.labels[trimmedLabel.substring(0, eq)] ==
                  trimmedLabel.substring(eq + 1);
            })
            .toList(growable: false);
    final builtinBlocked = candidates
        .where((c) => c.labels[builtinRoleLabel]?.isNotEmpty == true)
        .map((c) => c.id)
        .toList(growable: false);
    if (builtinBlocked.isNotEmpty) {
      throw GcmException(
        GcmErrorCode.conflict,
        'Built-in or protected stopped containers exist (${builtinBlocked.length}); refusing blind container prune.',
        hint: 'Delete specific unprotected containers instead.',
      );
    }
    final reader = readProtectedContainerIds ?? _readProtectedContainerIds;
    if (reader != null) {
      final protectedIds = await reader();
      final protectedBlocked = <String>[];
      for (final container in candidates) {
        final listed =
            protectedIds.contains(container.id) ||
            (container.dockerId != null &&
                protectedIds.contains(container.dockerId));
        final managedUnfiltered =
            trimmedLabel == null &&
            (container.labels['com.docker.compose.project']?.isNotEmpty ==
                    true ||
                container.labels['io.kubernetes.pod.uid']?.isNotEmpty == true);
        if (listed || managedUnfiltered) {
          protectedBlocked.add(container.id);
        }
      }
      if (protectedBlocked.isNotEmpty) {
        throw GcmException(
          GcmErrorCode.conflict,
          'Protected stopped containers exist (${protectedBlocked.length}); refusing blind container prune.',
          hint: 'Release or delete specific unprotected containers instead.',
        );
      }
    }
    return (
      filters: filters,
      candidateIds: <String>{
        for (final container in candidates) ...<String>[
          container.id,
          ?container.dockerId,
        ],
      },
    );
  }

  /// Explicitly destructive removal of stopped containers
  /// (`docker container prune --force`).
  Future<ContainerPruneResult> pruneStopped({
    String? labelFilter,
    Future<Set<String>> Function()? readProtectedContainerIds,
  }) async {
    final (:filters, candidateIds: _) = await _preparePruneStopped(
      labelFilter: labelFilter,
      readProtectedContainerIds: readProtectedContainerIds,
    );
    final BridgeCommandResult result;
    try {
      result = await _bridge.containerPrune(filters: filters);
    } on BridgeCallException catch (error) {
      throw mapContainerFailure(error, operation: 'prune');
    }
    _ensureCommandOk(result, operation: 'prune');
    final summary = parseDockerPruneOutput(result.stdout);
    final deleted = summary.deletedItems.toSet();
    if (deleted.isNotEmpty) {
      final next = _lastSnapshot
          .where(
            (item) =>
                !deleted.contains(item.id) &&
                (item.dockerId == null || !deleted.contains(item.dockerId)),
          )
          .toList();
      if (next.length != _lastSnapshot.length) {
        _lastSnapshot = next;
        if (!_snapshots.isClosed) _snapshots.add(currentContainers);
      }
    }
    _events?.emitOne(ResourceDomain.containers);
    return ContainerPruneResult(
      deletedIds: summary.deletedItems,
      reclaimedBytes: summary.reclaimedBytes,
      rawOutput: summary.rawOutput,
    );
  }

  /// Lists running processes inside a container (`docker container top`).
  Future<ContainerTopResult> top(
    String id, {
    List<String> psArgs = const [],
  }) async {
    final containerId = _validReference(id);
    for (final arg in psArgs) {
      if (arg.isEmpty || arg.contains('\u0000')) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'psArgs entries must be non-empty and contain no NUL bytes.',
        );
      }
    }
    final BridgeCommandResult result;
    try {
      result = await _bridge.containerTop(containerId, psArgs: psArgs);
    } on BridgeCallException catch (error) {
      throw mapContainerFailure(error, operation: 'top', id: containerId);
    }
    _ensureCommandOk(result, operation: 'top', id: containerId);
    return parseContainerTop(result.stdout);
  }

  /// Lists filesystem changes in a container (`docker container diff`).
  Future<List<ContainerDiffEntry>> diff(String id) async {
    final containerId = _validReference(id);
    final BridgeCommandResult result;
    try {
      result = await _bridge.containerDiff(containerId);
    } on BridgeCallException catch (error) {
      throw mapContainerFailure(error, operation: 'diff', id: containerId);
    }
    _ensureCommandOk(result, operation: 'diff', id: containerId);
    return parseContainerDiff(result.stdout);
  }

  static void _ensureCommandOk(
    BridgeCommandResult result, {
    required String operation,
    String? id,
  }) {
    if (result.ok) return;
    final message = result.timedOut
        ? 'timed out'
        : result.stderr.trim().isNotEmpty
        ? result.stderr.trim()
        : result.stdout.trim();
    throw mapContainerFailure(
      BridgeCallException(
        message.isEmpty ? 'exit ${result.exitCode}' : message,
      ),
      operation: operation,
      id: id,
    );
  }

  static String _validCopyPath(
    String raw, {
    required String label,
    bool requireAbsolute = false,
    bool rejectColon = false,
  }) {
    final value = raw.trim();
    if (value.isEmpty ||
        value.startsWith('-') ||
        value.contains('\u0000') ||
        value.contains('\r') ||
        value.contains('\n')) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        '$label must be a non-empty path without leading dashes or control characters.',
      );
    }
    if (rejectColon && value.contains(':')) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        '$label must not contain ":".',
      );
    }
    if (requireAbsolute && !value.startsWith('/')) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        '$label must be an absolute local path.',
      );
    }
    return value;
  }

  static ContainerTopResult parseContainerTop(String stdout) {
    final trimmed = stdout.trim();
    if (trimmed.isEmpty) {
      return const ContainerTopResult(titles: [], processes: []);
    }
    if (trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is Map && decoded['Titles'] is List) {
          final titles = (decoded['Titles']! as List)
              .map((e) => '$e')
              .toList(growable: false);
          final processes = (decoded['Processes'] as List? ?? const [])
              .whereType<List>()
              .map((row) => row.map((e) => '$e').toList(growable: false))
              .toList(growable: false);
          return ContainerTopResult(titles: titles, processes: processes);
        }
      } on FormatException {
        // Fall through to plain-text table parsing.
      }
    }
    final lines = const LineSplitter()
        .convert(stdout)
        .map((line) => line.trim())
        .where((line) => line.isNotEmpty)
        .toList(growable: false);
    if (lines.isEmpty) {
      return const ContainerTopResult(titles: [], processes: []);
    }
    final titles = List<String>.unmodifiable(
      lines.first.split(RegExp(r'\s+')).where((s) => s.isNotEmpty),
    );
    final processes = lines
        .skip(1)
        .map(
          (line) =>
              List<String>.unmodifiable(_splitTopRow(line, titles.length)),
        )
        .toList(growable: false);
    return ContainerTopResult(titles: titles, processes: processes);
  }

  static List<String> _splitTopRow(String line, int columnCount) {
    if (columnCount <= 1) return [line];
    final result = <String>[];
    var index = 0;
    bool isWs(int unit) => unit == 32 || unit == 9;
    while (result.length < columnCount - 1 && index < line.length) {
      while (index < line.length && isWs(line.codeUnitAt(index))) {
        index++;
      }
      if (index >= line.length) break;
      final start = index;
      while (index < line.length && !isWs(line.codeUnitAt(index))) {
        index++;
      }
      result.add(line.substring(start, index));
    }
    while (index < line.length && isWs(line.codeUnitAt(index))) {
      index++;
    }
    if (index < line.length) result.add(line.substring(index));
    return result;
  }

  static List<ContainerDiffEntry> parseContainerDiff(String stdout) {
    final trimmed = stdout.trim();
    if (trimmed.isEmpty) return const <ContainerDiffEntry>[];
    if (trimmed.startsWith('[')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List) {
          return decoded
              .whereType<Map>()
              .map((entry) {
                final path = entry['Path'] as String? ?? '';
                final kind = switch (entry['Kind']) {
                  0 => ContainerDiffKind.modified,
                  1 => ContainerDiffKind.added,
                  2 => ContainerDiffKind.deleted,
                  _ => ContainerDiffKind.modified,
                };
                return ContainerDiffEntry(kind: kind, path: path);
              })
              .where((entry) => entry.path.isNotEmpty)
              .toList(growable: false);
        }
      } on FormatException {
        // Fall through to plain-text parsing.
      }
    }
    final pattern = RegExp(r'^([CAD])\s+(.+)$');
    final entries = <ContainerDiffEntry>[];
    for (final line in const LineSplitter().convert(stdout)) {
      if (line.trim().isEmpty) continue;
      final match = pattern.firstMatch(line);
      if (match == null) continue;
      final kind = switch (match.group(1)) {
        'A' => ContainerDiffKind.added,
        'D' => ContainerDiffKind.deleted,
        _ => ContainerDiffKind.modified,
      };
      entries.add(ContainerDiffEntry(kind: kind, path: match.group(2)!));
    }
    return List<ContainerDiffEntry>.unmodifiable(entries);
  }

  /// Rechecks and changes one exact Docker identity while holding its write lock.
  Future<({String? reason, ContainerSnapshotInfo? current})>
  changeWorkspaceContainerPower(
    String id, {
    required String name,
    required bool running,
    required Future<String?> Function() recheck,
    required Future<bool> Function() verifyEngine,
    required int stopTimeoutSeconds,
  }) async {
    final keys = {name, id};
    if (!_lockWorkspaceContainer(keys)) {
      return (reason: 'operationPending', current: null);
    }
    try {
      final reason = await recheck();
      if (reason != null) return (reason: reason, current: null);
      if (running) {
        await _bridge.containerStart(id);
      } else if (!await _bridge.containerStop(
        id,
        timeoutSeconds: stopTimeoutSeconds,
      )) {
        return (reason: 'exitUnverified', current: null);
      }
      final current = await inspectForCleanup(id);
      if (!await verifyEngine() ||
          current?.dockerId != id ||
          current?.id != name) {
        return (reason: 'readbackUnavailable', current: null);
      }
      _updateActionState(name, id, current!.state);
      _events?.emitOne(ResourceDomain.containers);
      return (reason: null, current: current);
    } on BridgeCallException catch (error) {
      throw mapContainerFailure(
        error,
        operation: running ? 'start' : 'stop',
        id: id,
      );
    } finally {
      _workspaceReleases.removeAll(keys);
    }
  }

  bool _lockWorkspaceContainer(Set<String> keys) {
    if (keys.any(
      (key) =>
          _workspaceReleases.contains(key) ||
          (_operations[key]?.isNotEmpty ?? false),
    )) {
      return false;
    }
    _workspaceReleases.addAll(keys);
    return true;
  }

  /// Removes the exact Docker identity without force or volume removal.
  Future<String?> deleteStoppedDockerContainer(
    String id, {
    required String name,
    required Future<String?> Function() recheck,
    required Future<void> Function() beforeDelete,
    Future<String?> Function()? beforeStop,
    Future<bool> Function()? drain,
    Future<bool> Function()? verifyEngine,
    int stopTimeoutSeconds = 10,
  }) {
    final workspaceRelease = verifyEngine != null;
    final keys = {name, id};
    if (workspaceRelease && !_lockWorkspaceContainer(keys)) {
      return Future.value('operationPending');
    }
    final operation = _enqueue<String?>(
      id: name,
      kind: _ContainerWriteKind.delete,
      activity: ContainerActivity.deleting,
      parameters: id,
      workspaceRelease: workspaceRelease,
      action: () async {
        if (beforeStop != null) {
          final reason = await beforeStop();
          if (reason != null) return reason;
          await beforeDelete();
          if (drain != null && !await drain()) return 'drainUnverified';
          final changed = await beforeStop();
          if (changed != null) return changed;
          try {
            if (!await _bridge.containerStop(
              id,
              timeoutSeconds: stopTimeoutSeconds,
            )) {
              return 'exitUnverified';
            }
          } on BridgeCallException {
            return 'submissionUnverified';
          }
        }
        final reason = await recheck();
        if (reason != null) return reason;
        if (beforeStop == null) await beforeDelete();
        final changed = await recheck();
        if (changed != null) return changed;
        var acknowledged = false;
        try {
          await _bridge.containerDelete(id);
          acknowledged = true;
        } on BridgeCallException catch (error) {
          final mapped = mapContainerFailure(
            error,
            operation: 'delete',
            id: id,
          );
          if (mapped.code == GcmErrorCode.permissionDenied) {
            return 'permissionDenied';
          }
        }
        try {
          final current = await inspectForCleanup(id);
          if (verifyEngine != null && !await verifyEngine()) {
            return 'readbackUnavailable';
          }
          if (current != null) {
            if (current.dockerId != id) return 'readbackUnavailable';
            return acknowledged ? 'stillPresent' : 'submissionUnverified';
          }
        } on Object {
          return 'readbackUnavailable';
        }
        if (_containerOrNull(name)?.dockerId == id) _removeContainer(name);
        _events?.emitOne(ResourceDomain.containers);
        return acknowledged ? null : 'missing';
      },
    );
    return workspaceRelease
        ? operation.whenComplete(() => _workspaceReleases.removeAll(keys))
        : operation;
  }

  Future<String> kill(String id, {String signal = 'KILL', String? dockerId}) {
    final containerId = _validReference(id);
    final reference = dockerId == null
        ? containerId
        : _validReference(dockerId);
    final normalizedSignal = _validSignal(signal);
    return _enqueue<String>(
      id: containerId,
      kind: _ContainerWriteKind.kill,
      activity: null,
      parameters: dockerId == null
          ? normalizedSignal
          : (dockerId, normalizedSignal),
      action: () async {
        final status = await _bridge.containerKill(
          reference,
          signal: normalizedSignal,
        );
        _updateActionState(
          containerId,
          dockerId,
          ContainerState.fromWire(status),
        );
        _events?.emitOne(ResourceDomain.containers);
        return status;
      },
    );
  }

  Future<T> _enqueue<T>({
    required String id,
    required _ContainerWriteKind kind,
    required ContainerActivity? activity,
    required Future<T> Function() action,
    Object? parameters,
    String? image,
    bool workspaceRelease = false,
  }) {
    if (_disposed) return Future<T>.error(_disposedError(id));
    if (!workspaceRelease && _workspaceReleases.contains(id)) {
      return Future<T>.error(
        const GcmException(GcmErrorCode.conflict, '容器正在释放。'),
      );
    }

    final queue = _operations.putIfAbsent(
      id,
      () => <_PendingContainerOperation<dynamic>>[],
    );
    for (final pending in queue) {
      if (kind == _ContainerWriteKind.create &&
          pending.kind == _ContainerWriteKind.create) {
        return Future<T>.error(
          GcmException(
            GcmErrorCode.conflict,
            'A create for container "$id" is already in progress.',
            hint: 'Wait for the existing create to finish before retrying.',
          ),
        );
      }
    }
    if (queue.isNotEmpty) {
      final last = queue.last;
      if (last.kind == kind &&
          kind != _ContainerWriteKind.exec &&
          kind != _ContainerWriteKind.copyFrom &&
          kind != _ContainerWriteKind.copyTo &&
          kind != _ContainerWriteKind.rename &&
          last.parameters == parameters) {
        return last.future as Future<T>;
      }
    }
    if (kind == _ContainerWriteKind.delete &&
        queue.any(
          (pending) =>
              pending.kind == _ContainerWriteKind.stop ||
              pending.kind == _ContainerWriteKind.restart,
        )) {
      return Future<T>.error(_stoppingConflict(id));
    }

    final pending = _PendingContainerOperation<T>(
      kind,
      parameters,
      image: image,
    );
    final previous = queue.isEmpty ? null : queue.last;
    queue.add(pending);
    if (previous == null) {
      unawaited(_execute(id, pending, activity, action));
    } else {
      unawaited(
        _runAfter(previous.future, () {
          unawaited(_execute(id, pending, activity, action));
        }),
      );
    }
    return pending.future;
  }

  Future<void> _runAfter(
    Future<dynamic> previous,
    void Function() callback,
  ) async {
    try {
      await previous;
    } catch (_) {
      // A queued operation still runs after its predecessor fails.
    }
    callback();
  }

  Future<void> _execute<T>(
    String id,
    _PendingContainerOperation<T> pending,
    ContainerActivity? activity,
    Future<T> Function() action,
  ) async {
    _setActivity(id, activity);
    try {
      if (_disposed) throw _disposedError(id);
      final result = await action();
      if (!pending.completer.isCompleted) pending.completer.complete(result);
    } on GcmException catch (error, stackTrace) {
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(error, stackTrace);
      }
    } on BridgeCallException catch (error, stackTrace) {
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(
          mapContainerFailure(
            error,
            operation: pending.kind.name,
            id: id,
            image: pending.image,
          ),
          stackTrace,
        );
      }
    } catch (error, stackTrace) {
      if (!pending.completer.isCompleted) {
        pending.completer.completeError(error, stackTrace);
      }
    } finally {
      final queue = _operations[id];
      queue?.remove(pending);
      if (queue == null || queue.isEmpty) _operations.remove(id);
      _setActivity(id, null);
    }
  }

  void _setActivity(String id, ContainerActivity? activity) {
    if (activity == null) {
      _activities.remove(id);
    } else {
      _activities[id] = activity;
    }
    if (!_activityChanges.isClosed) _activityChanges.add(currentActivities);
  }

  ContainerSnapshotInfo? _containerOrNull(String id) {
    for (final container in currentContainers) {
      if (container.id == id) return container;
    }
    return null;
  }

  void _upsertContainer(String id, ContainerState state, {String? image}) {
    final existing = _containerOrNull(id);
    final updated = existing == null
        ? ContainerSnapshotInfo.fromMap(<String, Object?>{
            'status': state.wireName,
            'configuration': <String, Object?>{
              'id': id,
              'image': <String, Object?>{'reference': ?image},
              'labels': <String, Object?>{},
            },
            'networks': const <Object?>[],
            'ports': const <Object?>[],
          })
        : _copyWithState(existing, state);
    final next = _lastSnapshot.where((item) => item.id != id).toList();
    next.add(updated);
    _lastSnapshot = next;
    if (!_snapshots.isClosed) _snapshots.add(currentContainers);
  }

  static ContainerSnapshotInfo _copyWithState(
    ContainerSnapshotInfo container,
    ContainerState state,
  ) {
    return ContainerSnapshotInfo(
      id: container.id,
      image: container.image,
      state: state,
      labels: container.labels,
      networks: container.networks,
      createdAt: container.createdAt,
      startedAt: state == ContainerState.stopped ? null : container.startedAt,
      initCommand: container.initCommand,
      initArguments: container.initArguments,
      environment: container.environment,
      publishedPorts: container.publishedPorts,
      stopSignal: container.stopSignal,
      rawConfiguration: container.rawConfiguration,
    );
  }

  void _updatePausedState(String id, {required bool paused}) {
    final existing = _containerOrNull(id);
    if (existing == null) return;
    final config = Map<String, Object?>.of(existing.rawConfiguration);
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
    final updated = ContainerSnapshotInfo(
      id: existing.id,
      image: existing.image,
      state: ContainerState.running,
      labels: existing.labels,
      networks: existing.networks,
      createdAt: existing.createdAt,
      startedAt: existing.startedAt,
      initCommand: existing.initCommand,
      initArguments: existing.initArguments,
      environment: existing.environment,
      publishedPorts: existing.publishedPorts,
      stopSignal: existing.stopSignal,
      rawConfiguration: config,
    );
    final next = _lastSnapshot.where((item) => item.id != id).toList()
      ..add(updated);
    _lastSnapshot = next;
    if (!_snapshots.isClosed) _snapshots.add(currentContainers);
  }

  void _renameCachedContainer(String oldId, String newId) {
    if (_statsTargetId == oldId) {
      _statsTargetId = newId;
      final history = _statsHistories.remove(oldId);
      if (history != null) _statsHistories[newId] = history;
    }
    final existing = _containerOrNull(oldId);
    if (existing == null) return;
    final config = Map<String, Object?>.of(existing.rawConfiguration);
    config['id'] = newId;
    if (config['docker'] is Map) {
      final docker = Map<String, Object?>.of(
        (config['docker']! as Map).cast<String, Object?>(),
      );
      docker['Name'] = '/$newId';
      config['docker'] = docker;
    }
    final updated = ContainerSnapshotInfo(
      id: newId,
      image: existing.image,
      state: existing.state,
      labels: existing.labels,
      networks: existing.networks,
      createdAt: existing.createdAt,
      startedAt: existing.startedAt,
      initCommand: existing.initCommand,
      initArguments: existing.initArguments,
      environment: existing.environment,
      publishedPorts: existing.publishedPorts,
      stopSignal: existing.stopSignal,
      rawConfiguration: config,
    );
    final next = _lastSnapshot.where((item) => item.id != oldId).toList()
      ..add(updated);
    _lastSnapshot = next;
    if (!_snapshots.isClosed) _snapshots.add(currentContainers);
  }

  void _removeContainer(String id) {
    final next = _lastSnapshot.where((item) => item.id != id).toList();
    if (next.length == _lastSnapshot.length) return;
    _lastSnapshot = next;
    if (!_snapshots.isClosed) _snapshots.add(currentContainers);
  }

  static String _validReference(String id) {
    final value = id.trim();
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]*$').hasMatch(value)) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Container reference must start with an alphanumeric '
        'character, and contain only letters, numbers, dot, underscore, or '
        'dash.',
      );
    }
    return value;
  }

  static String _validName(String name) {
    final value = _validReference(name);
    if (value.length > 63) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Container name must be at most 63 characters.',
      );
    }
    return value;
  }

  static String _validPort(String raw) {
    final value = raw.trim();
    final ipv6Match = RegExp(
      r'^\[([^\]]+)\]:(\d{1,5}):(\d{1,5})(?:/(tcp|udp))?$',
      caseSensitive: false,
    ).firstMatch(value);
    if (ipv6Match != null) {
      final hostIp = ipv6Match.group(1)!;
      final parsedIp = InternetAddress.tryParse(hostIp);
      final host = int.tryParse(ipv6Match.group(2)!);
      final container = int.tryParse(ipv6Match.group(3)!);
      if (parsedIp?.type == InternetAddressType.IPv6 &&
          host != null &&
          container != null &&
          host >= 1 &&
          host <= 65535 &&
          container >= 1 &&
          container <= 65535) {
        final protocol = ipv6Match.group(4)?.toLowerCase();
        return '[$hostIp]:$host:$container'
            '${protocol == null ? '' : '/$protocol'}';
      }
    }
    final ipv4Match = RegExp(
      r'^(\d{1,3}(?:\.\d{1,3}){3}):(\d{1,5}):(\d{1,5})(?:/(tcp|udp))?$',
      caseSensitive: false,
    ).firstMatch(value);
    if (ipv4Match != null) {
      final hostIp = ipv4Match.group(1)!;
      final parsedIp = InternetAddress.tryParse(hostIp);
      final host = int.tryParse(ipv4Match.group(2)!);
      final container = int.tryParse(ipv4Match.group(3)!);
      if (parsedIp?.type == InternetAddressType.IPv4 &&
          host != null &&
          container != null &&
          host >= 1 &&
          host <= 65535 &&
          container >= 1 &&
          container <= 65535) {
        final protocol = ipv4Match.group(4)?.toLowerCase();
        return '$hostIp:$host:$container'
            '${protocol == null ? '' : '/$protocol'}';
      }
    }
    final match = RegExp(
      r'^(\d{1,5}):(\d{1,5})(?:/(tcp|udp))?$',
      caseSensitive: false,
    ).firstMatch(value);
    final host = int.tryParse(match?.group(1) ?? '');
    final container = int.tryParse(match?.group(2) ?? '');
    if (match == null ||
        host == null ||
        container == null ||
        host < 1 ||
        host > 65535 ||
        container < 1 ||
        container > 65535) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Invalid published port "$raw". Use [hostIp:]host:container[/tcp|udp] '
        'with ports between 1 and 65535.',
      );
    }
    final protocol = match.group(3)?.toLowerCase();
    return '$host:$container${protocol == null ? '' : '/$protocol'}';
  }

  static const _allowedSignals = <String>{
    'HUP',
    'INT',
    'QUIT',
    'ILL',
    'TRAP',
    'ABRT',
    'EMT',
    'FPE',
    'KILL',
    'BUS',
    'SEGV',
    'SYS',
    'PIPE',
    'ALRM',
    'TERM',
    'URG',
    'STOP',
    'TSTP',
    'CONT',
    'CHLD',
    'TTIN',
    'TTOU',
    'IO',
    'XCPU',
    'XFSZ',
    'VTALRM',
    'PROF',
    'WINCH',
    'INFO',
    'USR1',
    'USR2',
  };

  static String _validSignal(String raw) {
    var value = raw.trim().toUpperCase();
    if (value.startsWith('SIG')) value = value.substring(3);
    if (!_allowedSignals.contains(value)) {
      throw GcmException(
        GcmErrorCode.invalidArgument,
        'Unsupported signal "$raw". Use a Unix signal name such as KILL, '
        'TERM, or HUP.',
      );
    }
    return value;
  }

  static final RegExp _controlChars = RegExp(r'[\x00-\x1f\x7f]');

  static bool _hasControlChars(String value) => _controlChars.hasMatch(value);

  static bool _hasNulOrNewline(String value) =>
      value.contains('\u0000') || value.contains('\r') || value.contains('\n');

  static bool _hasUnsafeMountChars(String value) =>
      value.contains(',') || value.contains('"') || _hasNulOrNewline(value);

  static ({String value, bool truncated}) _boundedOutput(
    String value, {
    bool keepTail = false,
  }) {
    final bytes = utf8.encode(value);
    if (bytes.length <= ContainerExecResult.maxOutputBytes) {
      return (value: value, truncated: false);
    }
    if (keepTail) {
      var start = bytes.length - ContainerExecResult.maxOutputBytes;
      // Do not split a multi-byte UTF-8 code point at the byte budget.
      while (start < bytes.length && (bytes[start] & 0xc0) == 0x80) {
        start++;
      }
      return (value: utf8.decode(bytes.sublist(start)), truncated: true);
    }
    var end = ContainerExecResult.maxOutputBytes;
    // Do not split a multi-byte UTF-8 code point at the byte budget.
    while (end > 0 && (bytes[end] & 0xc0) == 0x80) {
      end--;
    }
    return (value: utf8.decode(bytes.sublist(0, end)), truncated: true);
  }

  static int _validTimeout(int seconds) {
    if (seconds < 0 || seconds > 0x7fffffff) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Stop timeout must be between 0 and 2147483647 seconds.',
      );
    }
    return seconds;
  }

  static String _generatedContainerId() =>
      'container-${DateTime.now().microsecondsSinceEpoch}';

  static GcmException _stoppingConflict(String id) => GcmException(
    GcmErrorCode.conflict,
    'Container "$id" is stopping.',
    hint: '请等待容器停止完成后再删除；stopping 状态下 force 也不能跳过。',
  );

  /// Capture a bounded log snapshot. Docker interprets the optional cursor.
  Future<({String stdout, String stderr, bool truncated})> readLogs(
    String id, {
    required int tail,
    String? since,
  }) async {
    final reference = _validReference(id);
    try {
      final result = await _bridge.containerReadLogs(
        reference,
        tail: tail,
        since: since,
      );
      if (result.timedOut) {
        throw const BridgeCallException('Docker logs timed out.');
      }
      if (result.exitCode != 0) {
        throw BridgeCallException(result.stderr.trim());
      }
      final stdout = _boundedOutput(
        result.stdout,
        keepTail: result.stdoutTruncated || result.stdout.contains('\uFFFD'),
      );
      final stderr = _boundedOutput(
        result.stderr,
        keepTail: result.stderrTruncated || result.stderr.contains('\uFFFD'),
      );
      return (
        stdout: stdout.value,
        stderr: stderr.value,
        truncated: result.truncated || stdout.truncated || stderr.truncated,
      );
    } on BridgeCallException catch (e) {
      throw mapContainerFailure(e, operation: 'logs', id: reference);
    }
  }

  /// Decoded log stream for [id] (stdio + boot sources, UTF-8 safe).
  Stream<ContainerLogEvent> logs(String id, {int? tail = 500}) {
    final validId = _validReference(id);
    return decodeContainerLogs(_bridge.containerLogs(validId, tail: tail));
  }

  static GcmException _disposedError(String id) => GcmException(
    GcmErrorCode.internal,
    'Container service was disposed before the operation for "$id" completed.',
    hint: 'Retry with a live ContainerService.',
  );

  Future<void> dispose() async {
    if (_disposed) return;
    stopPolling();
    _disposed = true;
    for (final entry in _operations.entries) {
      for (final pending in entry.value) {
        if (!pending.completer.isCompleted) {
          pending.completer.completeError(_disposedError(entry.key));
        }
      }
    }
    await _snapshots.close();
    await _activityChanges.close();
    await _statsHistoryChanges.close();
  }
}

/// Fixed-size chronological ring: newest 450 samples (15 minutes at 2s).
class _StatsHistoryRing {
  static const int _capacity = 450;

  final List<ContainerStatsSample?> _samples =
      List<ContainerStatsSample?>.filled(_capacity, null);
  int _start = 0;
  int _length = 0;

  void add(ContainerStatsSample sample) {
    if (_length < _capacity) {
      _samples[(_start + _length) % _capacity] = sample;
      _length += 1;
      return;
    }
    _samples[_start] = sample;
    _start = (_start + 1) % _capacity;
  }

  List<ContainerStatsSample> snapshot() {
    return List<ContainerStatsSample>.unmodifiable(
      List<ContainerStatsSample>.generate(
        _length,
        (index) => _samples[(_start + index) % _capacity]!,
        growable: false,
      ),
    );
  }
}

class _PendingContainerOperation<T> {
  _PendingContainerOperation(this.kind, this.parameters, {this.image});

  final _ContainerWriteKind kind;
  final Object? parameters;
  final String? image;
  final Completer<T> completer = Completer<T>();

  Future<T> get future => completer.future;
}

/// The create succeeded, so callers must receive the resource id even when a
/// subsequent refresh or optional start fails.
class _CreatedContainerFailure extends GcmException {
  _CreatedContainerFailure(String id, GcmException error)
    : _id = id,
      super(
        error.code,
        error.message,
        hint: error.hint,
        source: error.source,
        cause: error.cause,
      );

  final String _id;

  @override
  Map<String, Object?> toWire() {
    final wire = super.toWire();
    (wire['error']! as Map<String, Object?>)['details'] = <String, Object?>{
      'id': _id,
      'created': true,
    };
    return wire;
  }
}

/// Feature-fingerprint classification of raw bridge error text (same
/// approach as `mapBridgeFailure` in system_parser.dart).
GcmException mapContainerFailure(
  BridgeCallException error, {
  required String operation,
  String? id,
  String? image,
}) {
  final message = error.message;
  final lower = message.toLowerCase();

  if ((lower.contains('connection') && lower.contains('invalid')) ||
      lower.contains('cannot connect') ||
      lower.contains('connection refused')) {
    return GcmException(
      GcmErrorCode.runtimeUnavailable,
      'The container runtime is not reachable.',
      hint: 'Check Docker context, DOCKER_HOST and engine status.',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('failed to decode')) {
    return GcmException(
      GcmErrorCode.versionMismatch,
      'The runtime answered in an unexpected wire format during $operation.',
      hint: 'Check Docker CLI and endpoint compatibility.',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('permission denied')) {
    return GcmException(
      GcmErrorCode.permissionDenied,
      'Permission denied during $operation.',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('timed out') ||
      lower.contains('timeout') ||
      lower.contains('deadline exceeded')) {
    return GcmException(
      GcmErrorCode.timeout,
      'Container $operation timed out: $message',
      hint:
          'Check the runtime state before retrying; the operation may '
          'still be in progress.',
      source: 'cli',
      cause: error,
    );
  }
  final invalidSignal =
      lower.contains('signal') &&
      (lower.contains('invalid') ||
          lower.contains('unknown') ||
          lower.contains('unsupported') ||
          lower.contains('not valid'));
  if (invalidSignal ||
      lower.contains('network') ||
      RegExp(r'\bports?\b').hasMatch(lower) ||
      lower.contains('published')) {
    return GcmException(
      GcmErrorCode.invalidArgument,
      'Invalid container $operation argument: $message',
      hint: 'Correct the port, signal, or network value and retry.',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('not found') ||
      lower.contains('does not exist') ||
      lower.contains('no such')) {
    if (operation == 'create' &&
        image != null &&
        (lower.contains('image') || lower.contains('reference'))) {
      return GcmException(
        GcmErrorCode.notFound,
        'Image "$image" was not found locally.',
        hint: '先在镜像页拉取或调用 image_pull',
        source: 'cli',
        cause: error,
      );
    }
    return GcmException(
      GcmErrorCode.notFound,
      'Container "${id ?? ''}" was not found.',
      hint: 'Refresh the list; it may have been deleted externally.',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('not running')) {
    return GcmException(
      GcmErrorCode.conflict,
      'Container "${id ?? ''}" is not running; this operation requires a '
      'running container.',
      hint: 'Start the container first.',
      source: 'cli',
      cause: error,
    );
  }
  if (lower.contains('already exists') ||
      lower.contains('already in use') ||
      lower.contains('already paused') ||
      lower.contains('is not paused') ||
      lower.contains('is paused') ||
      lower.contains('is running') ||
      lower.contains('is stopping') ||
      lower.contains('invalid state') ||
      lower.contains('state conflict')) {
    return GcmException(
      GcmErrorCode.conflict,
      'Container $operation conflicts with the current state of '
      '"${id ?? ''}": $message',
      hint: lower.contains('stopping')
          ? 'Wait for the container to stop before deleting it.'
          : 'Refresh the container state and retry with compatible options.',
      source: 'cli',
      cause: error,
    );
  }
  return GcmException(
    GcmErrorCode.internal,
    'Container $operation failed: $message',
    source: 'cli',
    cause: error,
  );
}
