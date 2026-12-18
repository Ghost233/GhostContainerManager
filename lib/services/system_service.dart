library;

// The public named parameters (bridge, ...) must keep
// their public names, so the initializing-formals lint cannot apply here.
// ignore_for_file: prefer_initializing_formals

import 'system_parser.dart';
import '../bridge/container_bridge.dart';
import 'errors.dart';

/// Readiness levels in check order.
enum ReadinessLevel { notInstalled, serviceNotRunning, ready }

/// Outcome of one readiness evaluation.
class ReadinessResult {
  const ReadinessResult({
    required this.level,
    this.cliVersion,
    this.apiServerVersion,
    this.installPath,
    this.detail,
  });

  final ReadinessLevel level;
  final RuntimeVersion? cliVersion;
  final RuntimeVersion? apiServerVersion;

  /// Located Docker CLI binary path (null when not installed).
  final String? installPath;

  /// Human-readable detail for the current level (e.g. required version,
  /// version-skew remediation).
  final String? detail;

  bool get ready => level == ReadinessLevel.ready;

  /// Compatibility field: the Docker CLI is present.
  bool get versionSupported => level != ReadinessLevel.notInstalled;

  Map<String, Object?> toJson() => <String, Object?>{
    'level': level.name,
    'ready': ready,
    if (cliVersion != null) 'cliVersion': cliVersion.toString(),
    if (apiServerVersion != null)
      'apiServerVersion': apiServerVersion.toString(),
    if (installPath != null) 'installPath': installPath,
    if (detail != null) 'detail': detail,
  };
}

/// Aggregated status returned by [SystemService.status] and the
/// `system_status` MCP tool.
class SystemStatusInfo {
  const SystemStatusInfo({required this.readiness, this.statusData});

  final ReadinessResult readiness;

  /// Parsed `system status` payload; present when the daemon answered.
  final SystemStatusData? statusData;

  Map<String, Object?> toJson() => <String, Object?>{
    ...readiness.toJson(),
    'versionSupported': readiness.versionSupported,
    if (statusData != null) ...<String, Object?>{
      'status': statusData!.status,
      if (statusData!.appRoot != null) 'appRoot': statusData!.appRoot,
      if (statusData!.installRoot != null)
        'installRoot': statusData!.installRoot,
      if (statusData!.resources != null)
        'resources': statusData!.resources!.toJson(),
    },
  };
}

/// Result of [SystemService.start] (mcp-tools.md §3.3 `system_start`
/// contract): final readiness plus the wire fields `status`,
/// connection timing and status.
class SystemStartResult {
  const SystemStartResult({
    required this.readiness,
    required this.status,
    required this.startupMs,
  });

  final ReadinessResult readiness;

  /// Daemon state after start (`running` — start only returns on a
  /// successful health-check poll).
  final String status;

  final int startupMs;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status,
    'startupMs': startupMs,
    ...readiness.toJson(),
  };
}

/// Result of [SystemService.stop] (§3.3 `system_stop` contract).
class SystemStopResult {
  const SystemStopResult({
    required this.status,
    required this.containersStopped,
  });

  /// Daemon state after stop (`stopped`).
  final String status;

  /// Running containers the stop takes down with the daemon (best-effort
  /// pre-stop count; 0 when the daemon was already unreachable).
  final int containersStopped;

  Map<String, Object?> toJson() => <String, Object?>{
    'status': status,
    'containersStopped': containersStopped,
  };
}

/// Aggregated Docker environment info: active context, Compose version, and
/// parsed `docker info` engine details.
class SystemInfo {
  const SystemInfo({this.context, this.composeVersion, required this.engine});

  final String? context;
  final String? composeVersion;
  final SystemEngineInfo engine;

  Map<String, Object?> toJson() => <String, Object?>{
    'context': ?context,
    'composeVersion': ?composeVersion,
    'engine': engine.toJson(),
  };
}

/// Result of `docker system prune --force`.
class SystemPruneResult {
  const SystemPruneResult({
    required this.deletedContainers,
    required this.deletedNetworks,
    required this.deletedImages,
    required this.deletedVolumes,
    required this.deletedBuildCache,
    required this.deletedItems,
    this.reclaimedBytes,
    required this.rawOutput,
  });

  final List<String> deletedContainers;
  final List<String> deletedNetworks;
  final List<String> deletedImages;
  final List<String> deletedVolumes;
  final List<String> deletedBuildCache;
  final List<String> deletedItems;
  final int? reclaimedBytes;
  final String rawOutput;

  Map<String, Object?> toJson() => <String, Object?>{
    'deletedContainers': deletedContainers,
    'deletedNetworks': deletedNetworks,
    'deletedImages': deletedImages,
    'deletedVolumes': deletedVolumes,
    'deletedBuildCache': deletedBuildCache,
    'deletedItems': deletedItems,
    'reclaimedBytes': ?reclaimedBytes,
    'rawOutput': rawOutput,
  };
}

/// Result of `docker builder prune --force`.
class BuilderPruneResult {
  const BuilderPruneResult({
    required this.deletedCaches,
    this.reclaimedBytes,
    required this.rawOutput,
  });

  final List<String> deletedCaches;
  final int? reclaimedBytes;
  final String rawOutput;

  Map<String, Object?> toJson() => <String, Object?>{
    'deletedCaches': deletedCaches,
    'reclaimedBytes': ?reclaimedBytes,
    'rawOutput': rawOutput,
  };
}

/// System-domain service: the single authority for runtime readiness,
/// inspection, and explicit system cleanup. All validation happens here;
/// the bridge stays thin (E02).
class SystemService {
  SystemService({
    required ContainerBridge bridge,
    this.onChanged,
    Future<void> Function({required bool all, required bool volumes})?
    guardPrune,
  }) : _bridge = bridge,
       _guardPrune = guardPrune;
  final ContainerBridge _bridge;
  final void Function()? onChanged;
  final Future<void> Function({required bool all, required bool volumes})?
  _guardPrune;
  static final RegExp _allFilterPattern = RegExp(
    r'^all=',
    caseSensitive: false,
  );
  Future<BridgeCommandResult>? _inFlightStatus;

  Future<BridgeCommandResult> _readStatusSingleFlight() {
    final inFlight = _inFlightStatus;
    if (inFlight != null) return inFlight;
    final future = _bridge.systemStatus().whenComplete(() {
      _inFlightStatus = null;
    });
    _inFlightStatus = future;
    return future;
  }

  Future<String?> getAppRoot() async => null;
  Future<void> setAppRoot(String? path) async => throw const GcmException(
    GcmErrorCode.invalidArgument,
    '数据目录由所选 Docker 引擎管理，请在引擎配置中修改。',
  );
  Future<ReadinessResult> checkReadiness({String? customBinaryPath}) async =>
      (await _checkReadinessWithStatus(customBinaryPath: customBinaryPath))
          .readiness;

  Future<({ReadinessResult readiness, BridgeCommandResult? info})>
  _checkReadinessWithStatus({String? customBinaryPath}) async {
    final path = await _bridge.locateBinary(customPath: customBinaryPath);
    if (path == null) {
      return (
        readiness: const ReadinessResult(
          level: ReadinessLevel.notInstalled,
          detail: '未找到 Docker CLI，请安装并配置 Docker 兼容端点。',
        ),
        info: null,
      );
    }
    final result = await _bridge.systemVersion();
    RuntimeVersions? versions;
    try {
      versions = parseSystemVersions(result.stdout);
    } on FormatException {
      /* Endpoint diagnostics below retain raw errors. */
    }
    final info = await _readStatusSingleFlight();
    final serverErrors = info.ok
        ? dockerInfoServerErrors(info.stdout)
        : const <String>[];
    final available = info.ok && serverErrors.isEmpty;
    final failureDetail = serverErrors.isNotEmpty
        ? serverErrors.join('; ')
        : info.combinedOutput.trim();
    return (
      readiness: ReadinessResult(
        level: available
            ? ReadinessLevel.ready
            : ReadinessLevel.serviceNotRunning,
        cliVersion: versions?.cli,
        apiServerVersion: versions?.apiServer,
        installPath: path,
        detail: available
            ? null
            : 'Docker 端点不可达：$failureDetail。请检查当前 context、DOCKER_HOST 和引擎状态。',
      ),
      info: info,
    );
  }

  Future<SystemStatusInfo> status({String? customBinaryPath}) async {
    final checked = await _checkReadinessWithStatus(
      customBinaryPath: customBinaryPath,
    );
    final result = checked.info;
    SystemStatusData? data;
    if (result != null && result.ok && checked.readiness.ready) {
      try {
        data = parseSystemStatus(result.stdout);
      } on FormatException catch (e) {
        throw GcmException(GcmErrorCode.internal, '无法解析 Docker info', cause: e);
      }
    }
    return SystemStatusInfo(readiness: checked.readiness, statusData: data);
  }

  Future<SystemStartResult> start() async {
    final readiness = await checkReadiness();
    if (!readiness.ready) {
      throw GcmException(
        GcmErrorCode.runtimeUnavailable,
        '请在外部启动所选引擎并配置 Docker 连接。',
        hint: readiness.detail,
      );
    }
    return SystemStartResult(
      readiness: readiness,
      status: 'running',
      startupMs: 0,
    );
  }

  Future<SystemStopResult> stop() async => throw const GcmException(
    GcmErrorCode.invalidArgument,
    'Docker 兼容接口没有通用的引擎停止命令，请通过引擎自身管理入口停止。',
  );

  /// Reads Docker disk usage (`docker system df [--verbose] --format json`).
  Future<SystemDiskUsage> diskUsage({bool verbose = false}) async {
    final result = await _bridge.systemDiskUsage(verbose: verbose);
    if (!result.ok || result.outputMayBeIncomplete) {
      throw mapBridgeFailure(
        result.combinedOutput,
        operation: 'system df',
        timedOut: result.timedOut,
        source: 'cli',
      );
    }
    try {
      return parseSystemDiskUsage(result.stdout, verbose: verbose);
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        '无法解析 Docker system df 输出。',
        source: 'cli',
        cause: error,
      );
    }
  }

  /// Reads active Docker context, Compose version, and parsed engine info.
  Future<SystemInfo> info() async {
    Future<BridgeCommandResult?> optional(
      Future<BridgeCommandResult> Function() call,
    ) async {
      try {
        return await call();
      } on Object {
        return null;
      }
    }

    final (statusResult, contextResult, composeResult) = await (
      _readStatusSingleFlight(),
      optional(_bridge.systemContextShow),
      optional(_bridge.composeVersion),
    ).wait;
    if (!statusResult.ok || statusResult.outputMayBeIncomplete) {
      throw mapBridgeFailure(
        statusResult.combinedOutput,
        operation: 'system info',
        timedOut: statusResult.timedOut,
        source: 'cli',
      );
    }
    final serverErrors = dockerInfoServerErrors(statusResult.stdout);
    if (serverErrors.isNotEmpty) {
      throw mapBridgeFailure(
        serverErrors.join('; '),
        operation: 'system info',
        source: 'cli',
      );
    }
    final SystemEngineInfo engine;
    try {
      engine = parseSystemEngineInfo(statusResult.stdout);
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        '无法解析 Docker info。',
        source: 'cli',
        cause: error,
      );
    }
    String? context;
    if (contextResult != null &&
        contextResult.ok &&
        !contextResult.outputMayBeIncomplete) {
      final trimmed = contextResult.stdout.trim();
      if (trimmed.isNotEmpty && !trimmed.contains(RegExp(r'[\r\n]'))) {
        context = trimmed;
      }
    }
    String? composeVersion;
    if (composeResult != null &&
        composeResult.ok &&
        !composeResult.outputMayBeIncomplete) {
      composeVersion = parseComposeVersion(composeResult.stdout);
    }
    return SystemInfo(
      context: context,
      composeVersion: composeVersion,
      engine: engine,
    );
  }

  /// Lists configured Docker contexts (read-only: `docker context ls --format json`).
  Future<List<DockerContextInfo>> listContexts() async {
    final result = await _bridge.systemContexts();
    if (!result.ok || result.outputMayBeIncomplete) {
      throw mapBridgeFailure(
        result.combinedOutput,
        operation: 'context ls',
        timedOut: result.timedOut,
        source: 'cli',
      );
    }
    try {
      return parseDockerContexts(result.stdout);
    } on FormatException catch (error) {
      throw GcmException(
        GcmErrorCode.internal,
        '无法解析 Docker context 列表。',
        source: 'cli',
        cause: error,
      );
    }
  }

  /// Explicitly prunes unused Docker data (`docker system prune --force`).
  ///
  /// Both [all] and [volumes] default strictly to `false`.
  Future<SystemPruneResult> pruneSystem({
    bool all = false,
    bool volumes = false,
    List<String> filters = const <String>[],
    Future<void> Function({required bool all, required bool volumes})?
    guardPrune,
  }) async {
    final normalizedFilters = validateDockerFilters(filters);
    if ((!all || volumes) &&
        normalizedFilters.any(_allFilterPattern.hasMatch)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Filter "all=" is not allowed in pruneSystem.',
        hint: 'Pass the explicit "all" flag instead.',
      );
    }
    final guard = guardPrune ?? _guardPrune;
    if (guard != null) {
      await guard(all: all, volumes: volumes);
    }
    final result = await _bridge.systemPrune(
      all: all,
      volumes: volumes,
      filters: normalizedFilters,
    );
    if (!result.ok) {
      throw mapBridgeFailure(
        result.combinedOutput,
        operation: 'system prune',
        timedOut: result.timedOut,
        source: 'cli',
      );
    }
    onChanged?.call();
    final summary = parseDockerPruneOutput(result.stdout);
    return SystemPruneResult(
      deletedContainers: summary.sections['containers'] ?? const <String>[],
      deletedNetworks: summary.sections['networks'] ?? const <String>[],
      deletedImages: summary.sections['images'] ?? const <String>[],
      deletedVolumes: summary.sections['volumes'] ?? const <String>[],
      deletedBuildCache:
          summary.sections['build cache objects'] ?? const <String>[],
      deletedItems: summary.deletedItems,
      reclaimedBytes: summary.reclaimedBytes,
      rawOutput: summary.rawOutput,
    );
  }

  /// Explicitly prunes Docker build cache (`docker builder prune --force`).
  Future<BuilderPruneResult> builderPrune({
    bool all = false,
    List<String> filters = const <String>[],
  }) async {
    final normalizedFilters = validateDockerFilters(filters);
    final result = await _bridge.builderPrune(
      all: all,
      filters: normalizedFilters,
    );
    if (!result.ok) {
      throw mapBridgeFailure(
        result.combinedOutput,
        operation: 'builder prune',
        timedOut: result.timedOut,
        source: 'cli',
      );
    }
    onChanged?.call();
    final summary = parseDockerPruneOutput(result.stdout);
    return BuilderPruneResult(
      deletedCaches: summary.deletedItems,
      reclaimedBytes: summary.reclaimedBytes,
      rawOutput: summary.rawOutput,
    );
  }
}
