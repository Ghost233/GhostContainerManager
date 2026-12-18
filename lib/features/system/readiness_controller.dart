/// UI-side state holder for runtime readiness and system actions.
///
/// Wraps [SystemService] (the single authority, see docs/spec/onboarding.md)
/// and exposes ChangeNotifier state for the onboarding flow, the runtime
/// page and the degraded-shell banner. All validation/parsing stays in the
/// Service layer; this controller only sequences calls and carries
/// presentation state (busy flags, last error).
library;

// ignore_for_file: prefer_initializing_formals

import 'package:flutter/foundation.dart';

import '../../bridge/container_bridge.dart';
import '../../services/errors.dart';
import '../../services/system_parser.dart';
import '../../services/system_service.dart';

/// Which long-running action, if any, is in flight.
enum SystemAction { none, checking, starting, stopping, installingKernel }

class ReadinessController extends ChangeNotifier {
  ReadinessController({
    required SystemService systemService,
    required ContainerBridge bridge,
  }) : _systemService = systemService,
       _bridge = bridge;

  final SystemService _systemService;
  final ContainerBridge _bridge;

  /// Latest readiness evaluation; null before the first check completes.
  ReadinessResult? readiness;

  /// Latest daemon status payload (running flag, resources); may lag
  /// [readiness] by one refresh and is null when the daemon never answered.
  SystemStatusData? statusData;

  /// Saved directory for the next start, or null for the runtime default.
  String? savedAppRoot;
  bool appRootLoaded = false;

  SystemAction action = SystemAction.none;

  /// Last action/check failure, cleared on the next attempt.
  GcmException? lastError;

  bool _disposed = false;

  bool get busy => action != SystemAction.none;

  /// Full re-check: readiness state machine + daemon status in a single
  /// `docker info` invocation.
  Future<void> refresh() => _run(SystemAction.checking, () async {
    final path = await _bridge.locateBinary();
    final ReadinessResult nextReadiness;
    final SystemStatusData? nextStatusData;
    if (path == null) {
      nextReadiness = const ReadinessResult(
        level: ReadinessLevel.notInstalled,
        detail: '未找到 Docker CLI，请安装并配置 Docker 兼容端点。',
      );
      nextStatusData = null;
    } else {
      final versionResult = await _bridge.systemVersion();
      RuntimeVersions? versions;
      try {
        versions = parseSystemVersions(versionResult.stdout);
      } on FormatException {
        /* Endpoint diagnostics below retain raw errors. */
      }
      final info = await _bridge.systemStatus();
      final serverErrors = info.ok
          ? dockerInfoServerErrors(info.stdout)
          : const <String>[];
      final available = info.ok && serverErrors.isEmpty;
      final failureDetail = serverErrors.isNotEmpty
          ? serverErrors.join('; ')
          : info.combinedOutput.trim();
      if (available) {
        try {
          nextStatusData = parseSystemStatus(info.stdout);
        } on FormatException catch (e) {
          statusData = null;
          throw GcmException(
            GcmErrorCode.internal,
            '无法解析 Docker info',
            cause: e,
          );
        }
      } else {
        nextStatusData = null;
      }
      nextReadiness = ReadinessResult(
        level: available
            ? ReadinessLevel.ready
            : ReadinessLevel.serviceNotRunning,
        cliVersion: versions?.cli,
        apiServerVersion: versions?.apiServer,
        installPath: path,
        detail: available
            ? null
            : 'Docker 端点不可达：$failureDetail。请检查当前 context、DOCKER_HOST 和引擎状态。',
      );
    }
    final nextAppRoot = await _systemService.getAppRoot();
    readiness = nextReadiness;
    statusData = nextStatusData;
    savedAppRoot = nextAppRoot;
    appRootLoaded = true;
  });

  Future<void> setAppRoot(String? path) =>
      _run(SystemAction.checking, () async {
        await _systemService.setAppRoot(path);
        savedAppRoot = await _systemService.getAppRoot();
        appRootLoaded = true;
      });

  Future<void> startRuntime() => _run(SystemAction.starting, () async {
    final result = await _systemService.start();
    readiness = result.readiness;
    await _refreshStatusOnly();
  });

  Future<void> stopRuntime() => _run(SystemAction.stopping, () async {
    await _systemService.stop();
    await _refreshStatusOnly();
    readiness = await _systemService.checkReadiness();
  });

  Future<void> _refreshStatusOnly() async {
    final info = await _systemService.status();
    statusData = info.statusData;
  }

  Future<void> _run(SystemAction a, Future<void> Function() body) async {
    if (busy || _disposed) return;
    action = a;
    lastError = null;
    notifyListeners();
    try {
      await body();
    } on GcmException catch (e) {
      lastError = e;
    } catch (e) {
      // Non-service exceptions (e.g. bridge channel drops mid-flight) must
      // still surface as an actionable error instead of dying silently.
      lastError = GcmException(GcmErrorCode.internal, '未预期的错误', cause: e);
    } finally {
      action = SystemAction.none;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
