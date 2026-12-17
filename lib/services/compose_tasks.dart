part of 'compose_service.dart';

typedef _ComposeTaskContainer = ({String id, String status, int exitCode});
typedef _ComposeTaskResult = ({
  String containerId,
  ContainerExecResult output,
  bool removed,
  String? resourceWarning,
});

/// In-memory lifecycle of a single attached Compose invocation.
class _ComposeTask {
  _ComposeTask(this.name, this.service, this.owner);

  final String name;
  final String service;
  final ComposeService owner;
  final DateTime createdAt = DateTime.now().toUtc();
  final ready = Completer<void>();
  final done = Completer<void>();
  String? project;
  String? containerId;
  _ComposeTaskResult? result;
  GcmException? failure;
  Future<Map<String, Object?>>? cancelling;

  Map<String, Object?> _view(String state) => {
    'taskId': name,
    'state': state,
    'containerId': ?containerId,
  };

  Map<String, Object?> _terminal(_ComposeTaskResult result) => {
    ..._view('exited'),
    ...result.output.toJson(),
    'removed': result.removed,
    'resourceWarning': ?result.resourceWarning,
  };

  /// Non-blocking summary snapshot of this task for [ComposeService.listTasks].
  Map<String, Object?> snapshot() {
    if (result case final terminal?) {
      return {
        'taskId': name,
        'service': service,
        'project': ?project,
        'state': 'exited',
        'containerId': ?containerId,
        'createdAt': createdAt.toIso8601String(),
        'completed': true,
        'exitCode': terminal.output.exitCode,
        'removed': terminal.removed,
        'resourceWarning': ?terminal.resourceWarning,
      };
    }
    if (failure case final error?) {
      return {
        'taskId': name,
        'service': service,
        'project': ?project,
        'state': 'failed',
        'containerId': ?containerId,
        'createdAt': createdAt.toIso8601String(),
        'completed': true,
        ...error.toWire(),
      };
    }
    return {
      'taskId': name,
      'service': service,
      'project': ?project,
      'state': containerId == null ? 'starting' : 'running',
      'containerId': ?containerId,
      'createdAt': createdAt.toIso8601String(),
      'completed': done.isCompleted,
    };
  }

  Future<Map<String, Object?>> status() async {
    if (result case final terminal?) return _terminal(terminal);
    if (failure case final error?) {
      return {..._view('failed'), ...error.toWire()};
    }
    final id = containerId;
    if (id == null) return _view('starting');
    final inspection = await owner._inspectTask(
      project!,
      service,
      name,
      id: id,
    );
    if (result case final terminal?) return _terminal(terminal);
    if (failure case final error?) {
      return {..._view('failed'), ...error.toWire()};
    }
    final state = switch (inspection.container?.status) {
      'running' || 'paused' || 'restarting' => inspection.container!.status,
      'exited' => 'finalizing',
      'created' => 'starting',
      _ => 'unverified',
    };
    return _view(state);
  }

  Future<Map<String, Object?>> wait() async {
    await done.future;
    if (failure case final error?) throw error;
    return _terminal(result!);
  }

  Future<Map<String, Object?>> cancel() =>
      cancelling ??= _cancel().whenComplete(() => cancelling = null);

  Future<Map<String, Object?>> _cancel() async {
    await ready.future;
    if (failure case final error?) throw error;
    final stopStatus = await owner._registry.withComposeProjectLock(project!, () async {
      if (result != null) return 'alreadyExited';
      final id = containerId!;
      final inspection = await owner._inspectTask(
        project!,
        service,
        name,
        id: id,
      );
      final status = inspection.container?.status;
      if (status == 'exited') return 'alreadyExited';
      if (status != 'running' && status != 'restarting' && status != 'paused') {
        throw const GcmException(
          GcmErrorCode.conflict,
          'Docker did not verify that the Compose task container can be stopped.',
          source: 'cli',
        );
      }
      final stop = await owner._bridge.cliRun(['container', 'stop', id]);
      if (stop.ok) return 'stopConfirmed';
      final after = await owner._inspectTask(project!, service, name, id: id);
      if (after.container?.status == 'exited') return 'exitConfirmed';
      throw GcmException(
        stop.timedOut ? GcmErrorCode.timeout : GcmErrorCode.internal,
        'Docker did not confirm stopping the Compose task (exit ${stop.exitCode}).',
        hint: stop.stderr.trim(),
        source: 'cli',
      );
    });
    return {...await wait(), 'stopStatus': stopStatus};
  }

  Future<void> run(
    ComposeProjectInput input,
    String path,
    List<String> arguments,
    String? stdin,
    bool rm,
  ) async {
    try {
      final launch = await owner._withManagedProject(input, path, (
        scope,
      ) async {
        project = scope.project;
        var captureFinished = false;
        // Handle capture errors immediately while discovery is still in progress.
        final capture =
            Future.sync(() => owner._captureTask(scope, arguments, stdin))
                .then<({BridgeExecResult? output, Object? error})>(
                  (output) {
                    captureFinished = true;
                    return (output: output, error: null);
                  },
                  onError: (Object error) {
                    captureFinished = true;
                    return (output: null, error: error);
                  },
                );
        // Keep the project lock through creation, then release it before waiting.
        while (true) {
          final finished = captureFinished;
          final inspection = await owner._inspectTask(
            scope.project,
            service,
            name,
            id: containerId,
          );
          final container = inspection.container;
          if (container != null &&
              !scope.containers.containsKey(container.id)) {
            containerId = container.id;
            if (const {
              'running',
              'paused',
              'restarting',
              'exited',
            }.contains(container.status)) {
              return (scope: scope, capture: capture, id: container.id);
            }
          }
          if (finished) {
            final captured = await capture;
            if (captured.error case final error?) throw error;
            final exit = await owner._verifyTaskExit(
              scope,
              service,
              name,
              captured.output!,
              containerId: containerId,
            );
            containerId = exit.id;
            return (scope: scope, capture: capture, id: exit.id);
          }
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
      });
      ready.complete();
      final (waitedCode, captured) = await (
        _waitForExit(launch.id),
        launch.capture,
      ).wait;
      if (captured.error case final error?) throw error;
      final output = captured.output!;
      await owner._registry.withComposeProjectLock(
        launch.scope.project,
        () async {
          final exit = await owner._verifyTaskExit(
            launch.scope,
            service,
            name,
            output,
            containerId: launch.id,
            waitedCode: waitedCode,
          );
          result = await owner._collectTask(
            launch.scope,
            exit,
            name,
            output,
            rm: rm,
          );
        },
      );
    } on GcmException catch (error) {
      failure = error;
    } catch (error) {
      failure = GcmException(
        GcmErrorCode.internal,
        'Could not verify Compose task $name.',
        cause: error,
        source: 'cli',
      );
    } finally {
      if (!ready.isCompleted) ready.complete();
      done.complete();
      owner._staticSnapshotCache = null;
      owner.onChanged?.call();
      owner._pruneCompletedTasks();
    }
  }

  Future<int> _waitForExit(String id) async {
    final process = owner._bridge.cliStart(['container', 'wait', id]);
    final (code, output, _) = await (
      process.exitCode,
      process.stdoutLines.take(2).toList(),
      process.stderrLines.drain<void>(),
    ).wait;
    final exitCode = output.length == 1
        ? int.tryParse(output.single.trim())
        : null;
    if (code == 0 && exitCode != null && exitCode >= 0) return exitCode;
    throw GcmException(
      GcmErrorCode.internal,
      'Docker wait did not verify exit for Compose task container $id.',
      source: 'cli',
    );
  }
}
