/// Docker-compatible runtime adapter. All commands inherit the user's Docker
/// context, DOCKER_HOST, TLS settings and credential configuration.
library;

// Public injection names are part of the test seam.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'container_bridge.dart';

typedef DockerCommandRunner = Future<BridgeCommandResult> Function(
  List<String> arguments,
  Duration? timeout,
);

class DockerContainerBridge
    implements ContainerBridge, CompleteOutputContainerBridge {
  DockerContainerBridge({
    String? executable,
    DockerCommandRunner? runner,
    Future<Process> Function(List<String>)? processStarter,
  }) : _executable = executable,
       _runner = runner,
       _processStarter = processStarter;

  String? _executable;
  final DockerCommandRunner? _runner;
  final Future<Process> Function(List<String>)? _processStarter;
  final _pulls = <String, BridgeCliProcess>{};
  final _cancelled = <String>{};
  final _progress = StreamController<BridgeImagePullEvent>.broadcast();

  /// Default per-stream byte cap for [cliRunBounded] and [cliRun].
  static const int defaultMaxOutputBytes = 16 * 1024 * 1024;

  /// Default timeout for [imagePull] when callers do not pass one.
  static const Duration defaultImagePullTimeout = Duration(minutes: 30);

  /// Builds a deduplicated `PATH` value including standard macOS Docker CLI
  /// locations without emitting a leading colon when [existingPath] is empty.
  static String buildSearchPath(String? existingPath, {String? home}) {
    final seen = <String>{};
    final dirs = <String>[];
    void addDir(String dir) {
      if (dir.isEmpty || !seen.add(dir)) return;
      dirs.add(dir);
    }

    if (existingPath != null) {
      for (final part in existingPath.split(':')) {
        addDir(part);
      }
    }
    addDir('/usr/local/bin');
    addDir('/opt/homebrew/bin');
    final effectiveHome = home ?? Platform.environment['HOME'];
    if (effectiveHome != null &&
        effectiveHome.startsWith('/') &&
        !effectiveHome.contains(':') &&
        !effectiveHome.contains('\u0000')) {
      final normalizedHome = effectiveHome.length > 1
          ? effectiveHome.replaceFirst(RegExp(r'/+$'), '')
          : effectiveHome;
      addDir('$normalizedHome/.orbstack/bin');
    }
    addDir('/Applications/Docker.app/Contents/Resources/bin');
    return dirs.join(':');
  }

  @override
  Future<String?> locateBinary({String? customPath}) async {
    final trimmedCustom = customPath?.trim();
    if (trimmedCustom != null && trimmedCustom.isNotEmpty) {
      if (await File(trimmedCustom).exists()) {
        _executable = trimmedCustom;
        return trimmedCustom;
      }
      return null;
    }
    final searchPath = buildSearchPath(Platform.environment['PATH']);
    final seen = <String>{};
    for (final candidate in [
      ?_executable,
      for (final dir in searchPath.split(':'))
        if (dir.isNotEmpty) '$dir/docker',
    ]) {
      if (!seen.add(candidate)) continue;
      if (await File(candidate).exists()) {
        _executable = candidate;
        return candidate;
      }
    }
    return null;
  }

  @override
  Future<BridgeCommandResult> cliRun(
    List<String> arguments, {
    Duration? timeout,
  }) async {
    final limit = timeout ?? const Duration(seconds: 60);
    if (_runner != null) return _runner(arguments, limit);
    final process = _DockerProcess(() => _launch(arguments));
    final out = _BoundedByteBuffer(defaultMaxOutputBytes, keepTail: false);
    final err = _BoundedByteBuffer(defaultMaxOutputBytes, keepTail: false);
    final stdout = process.stdoutLines.listen(
      (line) => out.add(utf8.encode('$line\n')),
    );
    final stderr = process.stderrLines.listen(
      (line) => err.add(utf8.encode('$line\n')),
    );
    var timedOut = false;
    final timer = Timer(limit, () {
      timedOut = true;
      unawaited(process.terminate());
    });
    try {
      final code = await process.exitCode;
      return BridgeCommandResult(
        exitCode: code,
        stdout: out.decodeUtf8(),
        stderr: err.decodeUtf8(),
        timedOut: timedOut,
        outputMayBeIncomplete:
            process.outputMayBeIncomplete || out.truncated || err.truncated,
      );
    } finally {
      timer.cancel();
      await stdout.cancel();
      await stderr.cancel();
    }
  }

  /// Runs a one-shot CLI invocation with byte-bounded stream capture (avoiding
  /// [_ReplayLines]'s 5000-line overflow flag on large JSON or prune output).
  Future<BridgeCommandResult> cliRunBounded(
    List<String> arguments, {
    Duration? timeout,
    int maxBytes = defaultMaxOutputBytes,
    bool keepTail = false,
  }) async {
    final limit = timeout ?? const Duration(seconds: 60);
    if (_runner != null) return _runner(arguments, limit);
    final Process process;
    try {
      process = await _launch(arguments);
    } catch (error) {
      return BridgeCommandResult(exitCode: 127, stdout: '', stderr: '$error');
    }
    try {
      await process.stdin.close();
    } on Object {
      // Ignore stdin close failures on early-exiting processes.
    }
    final out = _BoundedByteBuffer(maxBytes, keepTail: keepTail);
    final err = _BoundedByteBuffer(maxBytes, keepTail: keepTail);
    final stdout = process.stdout.listen(out.add);
    final stderr = process.stderr.listen(err.add);
    final drained = Future.wait([
      stdout.asFuture<void>(),
      stderr.asFuture<void>(),
    ]);
    var timedOut = false;
    Timer? force;
    final timer = Timer(limit, () {
      timedOut = true;
      _killProcessTree(process);
      force = Timer(
        const Duration(seconds: 2),
        () => _killProcessTree(process, force: true),
      );
    });
    try {
      final code = await process.exitCode;
      try {
        await drained.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        // Grandchildren holding pipes open must not hang bounded capture.
      }
      return BridgeCommandResult(
        exitCode: code,
        stdout: out.decodeUtf8(),
        stderr: err.decodeUtf8(),
        timedOut: timedOut,
        outputMayBeIncomplete: out.truncated || err.truncated,
      );
    } finally {
      timer.cancel();
      force?.cancel();
      await stdout.cancel();
      await stderr.cancel();
    }
  }

  @override
  Future<BridgeCommandResult> cliRunForIdentity(List<String> arguments) async {
    const cap = 8 * 1024 * 1024;
    if (_runner != null) {
      final result = await _runner(arguments, const Duration(seconds: 60));
      return BridgeCommandResult(
        exitCode: result.exitCode,
        stdout: result.stdout,
        stderr: result.stderr,
        timedOut: result.timedOut,
        outputMayBeIncomplete:
            result.outputMayBeIncomplete ||
            utf8.encode(result.stdout).length > cap ||
            utf8.encode(result.stderr).length > cap,
      );
    }
    final process = await _launch(arguments);
    await process.stdin.close();
    final out = <int>[], err = <int>[];
    var truncated = false;
    void collect(List<int> target, List<int> bytes) {
      final remaining = cap - target.length;
      if (bytes.length > remaining) truncated = true;
      target.addAll(bytes.take(remaining));
    }

    final stdout = process.stdout.listen((bytes) => collect(out, bytes));
    final stderr = process.stderr.listen((bytes) => collect(err, bytes));
    final drained = Future.wait([
      stdout.asFuture<void>(),
      stderr.asFuture<void>(),
    ]);
    var timedOut = false;
    Timer? force;
    final timer = Timer(const Duration(seconds: 60), () {
      timedOut = true;
      _killProcessTree(process);
      force = Timer(
        const Duration(seconds: 2),
        () => _killProcessTree(process, force: true),
      );
    });
    try {
      final code = await process.exitCode;
      try {
        await drained.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        // Grandchildren holding pipes open must not hang identity capture.
      }
      return BridgeCommandResult(
        exitCode: code,
        stdout: utf8.decode(out, allowMalformed: true),
        stderr: utf8.decode(err, allowMalformed: true),
        timedOut: timedOut,
        outputMayBeIncomplete: truncated,
      );
    } finally {
      timer.cancel();
      force?.cancel();
      await stdout.cancel();
      await stderr.cancel();
    }
  }

  @override
  BridgeCliProcess cliStart(List<String> arguments) =>
      _DockerProcess(() => _launch(arguments));

  Future<Process> _launch(List<String> arguments) async {
    if (_processStarter != null) {
      return _processStarter(arguments);
    }
    final executable = _executable ?? await locateBinary();
    if (executable == null) {
      throw const BridgeCallException('Docker CLI not found');
    }
    return Process.start(
      executable,
      arguments,
      runInShell: false,
      environment: {'PATH': buildSearchPath(Platform.environment['PATH'])},
    );
  }

  Future<Object?> _json(List<String> args) async {
    final result = await cliRunBounded(args);
    if (!result.ok) throw BridgeCallException(result.combinedOutput.trim());
    return _decodeJson(result.stdout, args.take(2).join(' '));
  }

  static Object? _decodeJson(String stdout, String command) {
    try {
      return jsonDecode(stdout);
    } on FormatException {
      throw BridgeCallException('Invalid Docker JSON: $command');
    }
  }

  Future<void> _write(List<String> args, {Duration? timeout}) async {
    final result = await cliRunBounded(args, timeout: timeout);
    if (!result.ok) {
      if (result.timedOut) {
        throw BridgeCallException(
          'Docker ${args.take(2).join(' ')} timed out.',
        );
      }
      throw BridgeCallException(result.combinedOutput.trim());
    }
  }

  @override
  Future<BridgeCommandResult> systemVersion() =>
      cliRunBounded(['version', '--format', '{{json .}}']);
  @override
  Future<BridgeCommandResult> systemStatus() =>
      cliRunBounded(['info', '--format', '{{json .}}']);
  @override
  Future<BridgeCommandResult> systemDiskUsage({bool verbose = false}) =>
      cliRunBounded([
        'system',
        'df',
        if (verbose) '--verbose',
        '--format',
        'json',
      ]);
  @override
  Future<BridgeCommandResult> systemContextShow() =>
      cliRunBounded(['context', 'show']);
  @override
  Future<BridgeCommandResult> systemContexts() =>
      cliRunBounded(['context', 'ls', '--format', 'json']);
  @override
  Future<BridgeCommandResult> systemPrune({
    bool all = false,
    bool volumes = false,
    List<String> filters = const [],
  }) => cliRunBounded([
    'system',
    'prune',
    '--force',
    if (all) '--all',
    if (volumes) '--volumes',
    for (final filter in filters) ...['--filter', filter],
  ], timeout: const Duration(minutes: 10));
  @override
  Future<BridgeCommandResult> builderPrune({
    bool all = false,
    List<String> filters = const [],
  }) => cliRunBounded([
    'builder',
    'prune',
    '--force',
    if (all) '--all',
    for (final filter in filters) ...['--filter', filter],
  ], timeout: const Duration(minutes: 10));
  @override
  Future<BridgePingResult> ping() async {
    final result = await systemStatus();
    if (!result.ok) return BridgePingResult.failure(result.combinedOutput);
    try {
      final data = jsonDecode(result.stdout);
      if (data is! Map) {
        return const BridgePingResult.failure(
          'Invalid Docker info JSON: expected object',
        );
      }
      final serverErrors = data['ServerErrors'];
      if (serverErrors is List) {
        final messages = serverErrors
            .whereType<String>()
            .map((entry) => entry.trim())
            .where((entry) => entry.isNotEmpty)
            .toList(growable: false);
        if (messages.isNotEmpty) {
          return BridgePingResult.failure(messages.join('; '));
        }
      }
      return BridgePingResult.ok(
        apiServerVersion: data['ServerVersion'] as String?,
        appRoot: data['DockerRootDir'] as String?,
      );
    } on FormatException catch (error) {
      return BridgePingResult.failure(
        'Invalid Docker info JSON: ${error.message}',
      );
    }
  }

  @override
  Future<List<Map<String, Object?>>> containerList() =>
      containerListByLabels(const []);

  @override
  Future<List<Map<String, Object?>>> containerListByLabels(
    List<String> labels,
  ) async {
    final disappeared = <String>{};
    inventory:
    while (true) {
      final result = await cliRunForIdentity([
        'container',
        'ls',
        '--all',
        '--quiet',
        '--no-trunc',
        for (final label in labels) ...['--filter', 'label=$label'],
      ]);
      if (!result.ok) throw BridgeCallException(result.combinedOutput);
      const incomplete = BridgeCallException(
        'Incomplete Docker container inventory',
      );
      if (result.outputMayBeIncomplete) throw incomplete;
      final ids = result.stdout
          .split(RegExp(r'\s+'))
          .where((id) => id.isNotEmpty)
          .toList();
      final fullId = RegExp(r'^[0-9a-f]{64}$');
      if (!ids.every(fullId.hasMatch) ||
          ids.toSet().length != ids.length ||
          ids.any(disappeared.contains)) {
        throw incomplete;
      }
      final rows = <Map<String, Object?>>[];
      for (var i = 0; i < ids.length; i += 100) {
        final batch = ids.skip(i).take(100).toSet();
        final inspected = await cliRunForIdentity([
          'container',
          'inspect',
          ...batch,
        ]);
        if (inspected.outputMayBeIncomplete) throw incomplete;
        if (!inspected.ok) {
          if (disappeared.isEmpty &&
              !inspected.timedOut &&
              inspected.exitCode == 1) {
            final missing = _missingContainerIds(inspected.stderr, batch);
            if (missing.isNotEmpty) {
              // Discard the partial read and require a complete fresh snapshot.
              disappeared.addAll(missing);
              continue inventory;
            }
          }
          throw BridgeCallException(inspected.stderr.trim());
        }
        final values = _decodeJson(inspected.stdout, 'container inspect');
        if (values is! List ||
            values.length != batch.length ||
            values.any(
              (value) => value is! Map || !batch.remove(value['Id']),
            )) {
          throw incomplete;
        }
        rows.addAll(
          values.map(
            (value) =>
                normalizeContainer(Map<String, Object?>.from(value as Map)),
          ),
        );
      }
      return rows;
    }
  }

  static Set<String> _missingContainerIds(String stderr, Set<String> expected) {
    final missing = <String>{};
    final pattern = RegExp(
      r'^(?:Error(?: response from daemon)?: )?No such (?:container|object): ([0-9a-f]{64})$'
      r'|^container "([0-9a-f]{64})" not found$',
    );
    for (final line in const LineSplitter().convert(stderr.trim())) {
      final match = pattern.firstMatch(line.trim());
      final id = match?[1] ?? match?[2];
      if (id == null || !expected.contains(id) || !missing.add(id)) return {};
    }
    return missing;
  }

  @override
  Future<Map<String, Object?>> containerInspect(String id) async {
    final values = await _json(['container', 'inspect', '--', id]) as List;
    return normalizeContainer(Map<String, Object?>.from(values.single as Map));
  }

  static Map<String, Object?> normalizeContainer(Map<String, Object?> raw) {
    final config = (raw['Config'] as Map?) ?? {};
    final state = (raw['State'] as Map?) ?? {};
    final network = (raw['NetworkSettings'] as Map?) ?? {};
    final networks = (network['Networks'] as Map?) ?? {};
    final host = raw['HostConfig'] as Map? ?? {};
    final networkPorts = network['Ports'] as Map? ?? {};
    final ports = networkPorts.isEmpty
        ? host['PortBindings'] as Map? ?? {}
        : networkPorts;
    final command = [raw['Path'] ?? '', ...?raw['Args'] as List?];
    final status = state['Status'];
    return {
      'id': (raw['Name'] as String? ?? raw['Id'] as String? ?? '').replaceFirst(
        RegExp(r'^/'),
        '',
      ),
      'status': switch (status) {
        'running' || 'paused' || 'restarting' => 'running',
        'created' || 'exited' || 'dead' => 'stopped',
        _ => 'unknown',
      },
      'startedDate': state['StartedAt'],
      'configuration': {
        'docker': raw,
        'id': (raw['Name'] as String? ?? raw['Id'] as String? ?? '')
            .replaceFirst(RegExp(r'^/'), ''),
        'creationDate': raw['Created'],
        'image': {
          'reference': config['Image'],
          'descriptor': {'digest': raw['Image']},
        },
        'labels': config['Labels'] ?? {},
        'initProcess': {
          'executable': command.first,
          'arguments': command.skip(1).toList(),
          'environment': config['Env'] ?? [],
        },
        'mounts': [
          for (final m in (raw['Mounts'] as List? ?? []))
            {
              'type': {m['Type'] ?? 'bind': {}},
              'source': m['Type'] == 'volume'
                  ? m['Name']
                  : m['Type'] == 'tmpfs'
                  ? null
                  : m['Source'],
              'destination': m['Destination'],
              'options': [if (m['RW'] == false) 'ro'],
            },
        ],
        'publishedPorts': [
          for (final entry in ports.entries)
            for (final binding in entry.value as List? ?? [])
              {
                'hostAddress': binding['HostIp'],
                'hostPort': int.tryParse('${binding['HostPort']}') ?? 0,
                'containerPort':
                    int.tryParse(entry.key.toString().split('/').first) ?? 0,
                'proto': entry.key.toString().split('/').last,
              },
        ],
        'stopSignal': config['StopSignal'] ?? 'SIGTERM',
      },
      'networks': [
        for (final e in networks.entries)
          {
            'network': e.key,
            'hostname': config['Hostname'],
            'ipv4Address': e.value['IPAddress'],
            'ipv4Gateway': e.value['Gateway'],
          },
      ],
      'docker': raw,
    };
  }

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
  }) {
    for (final port in ports) {
      if (port.isEmpty || RegExp(r'[\s\u0000,]').hasMatch(port)) {
        throw BridgeCallException('Invalid port specification: "$port"');
      }
    }
    final mountArgs = <String>[];
    for (final m in mounts) {
      mountArgs
        ..add('--mount')
        ..add(_formatMountArg(m));
    }
    return _write([
      'container',
      'create',
      '--name',
      id,
      for (final e in env) ...['--env', e],
      for (final p in ports) ...['--publish', p],
      if (network != null) ...['--network', network],
      ...mountArgs,
      for (final e in labels.entries) ...['--label', '${e.key}=${e.value}'],
      '--',
      image,
      ...command,
    ]);
  }

  static String _formatMountArg(Map<String, Object?> mount) {
    final rawType = mount['type'];
    final type = rawType == null ? 'bind' : '$rawType';
    if (type != 'bind' && type != 'volume' && type != 'tmpfs') {
      throw BridgeCallException('Unsupported mount type: "$type"');
    }
    final target = mount['target'];
    if (target is! String || target.isEmpty || _hasUnsafeCsvChars(target)) {
      throw BridgeCallException('Invalid mount target: "$target"');
    }
    final readonly = mount['readonly'] == true;
    if (type == 'tmpfs') {
      return 'type=tmpfs,target=$target${readonly ? ',readonly' : ''}';
    }
    final source = mount['source'];
    if (source is! String || source.isEmpty || _hasUnsafeCsvChars(source)) {
      throw BridgeCallException('Invalid mount source: "$source"');
    }
    return 'type=$type,source=$source,target=$target'
        '${readonly ? ',readonly' : ''}';
  }

  static bool _hasUnsafeCsvChars(String value) =>
      value.contains(',') ||
      value.contains('"') ||
      value.contains('\n') ||
      value.contains('\r') ||
      value.contains('\u0000');
  @override
  Future<void> containerStart(String id) =>
      _write(['container', 'start', '--', id]);
  @override
  Future<bool> containerStop(String id, {int timeoutSeconds = 5}) async {
    final grace = (timeoutSeconds < 0 ? 0 : timeoutSeconds).clamp(0, 86400);
    final cliSeconds = grace + 30 < 60 ? 60 : grace + 30;
    await _write([
      'container',
      'stop',
      '--time',
      '$timeoutSeconds',
      '--',
      id,
    ], timeout: Duration(seconds: cliSeconds));
    return true;
  }

  @override
  Future<void> containerDelete(String id, {bool force = false}) =>
      _write(['container', 'rm', if (force) '--force', '--', id]);

  @override
  Future<void> containerPause(String id) =>
      _write(['container', 'pause', '--', id]);

  @override
  Future<void> containerUnpause(String id) =>
      _write(['container', 'unpause', '--', id]);

  @override
  Future<void> containerRename(String id, String newName) =>
      _write(['container', 'rename', '--', id, newName]);

  @override
  Future<void> containerCopyFrom(
    String id, {
    required String containerPath,
    required String hostPath,
    bool archive = false,
    bool followLink = false,
  }) => _write([
    'cp',
    if (archive) '--archive',
    if (followLink) '--follow-link',
    '--',
    '$id:$containerPath',
    hostPath,
  ], timeout: const Duration(minutes: 5));

  @override
  Future<void> containerCopyTo(
    String id, {
    required String hostPath,
    required String containerPath,
    bool archive = false,
    bool followLink = false,
  }) => _write([
    'cp',
    if (archive) '--archive',
    if (followLink) '--follow-link',
    '--',
    hostPath,
    '$id:$containerPath',
  ], timeout: const Duration(minutes: 5));

  @override
  Future<BridgeCommandResult> containerPrune({
    List<String> filters = const [],
  }) => cliRunBounded([
    'container',
    'prune',
    '--force',
    for (final filter in filters) ...['--filter', filter],
  ]);

  @override
  Future<BridgeCommandResult> containerTop(
    String id, {
    List<String> psArgs = const [],
  }) => cliRunBounded(['container', 'top', '--', id, ...psArgs]);

  @override
  Future<BridgeCommandResult> containerDiff(String id) =>
      cliRunBounded(['container', 'diff', '--', id]);
  @override
  Future<String> containerKill(String id, {String signal = 'KILL'}) async {
    await _write(['container', 'kill', '--signal', signal, '--', id]);
    return (await containerInspect(id))['status'] as String;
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
    final arguments = <String>[
      'container',
      'exec',
      for (final e in env) ...['--env', e],
      if (workdir != null) ...['--workdir', workdir],
      if (user != null) ...['--user', user],
      '--',
      id,
      ...command,
    ];
    return _runBoundedCommand(arguments, timeoutSeconds: timeoutSeconds);
  }

  Future<BridgeExecResult> _runBoundedCommand(
    List<String> arguments, {
    required int? timeoutSeconds,
    String? stdin,
    bool keepTail = false,
  }) async {
    const cap = 65536;
    if (_runner != null) {
      if (stdin != null) {
        throw BridgeCallException(
          'The injected command runner does not accept stdin.',
        );
      }
      final result = await _runner(
        arguments,
        timeoutSeconds == null ? null : Duration(seconds: timeoutSeconds),
      );
      final outBuf = _BoundedByteBuffer(cap, keepTail: keepTail)
        ..add(utf8.encode(result.stdout));
      final errBuf = _BoundedByteBuffer(cap, keepTail: keepTail)
        ..add(utf8.encode(result.stderr));
      return BridgeExecResult(
        exitCode: result.exitCode,
        stdout: outBuf.decodeUtf8(),
        stderr: errBuf.decodeUtf8(),
        stdoutTruncated: outBuf.truncated,
        stderrTruncated: errBuf.truncated,
        timedOut: result.timedOut,
      );
    }
    final Process process;
    try {
      process = await _launch(arguments);
    } catch (e) {
      throw BridgeCallException('$e');
    }
    final out = _BoundedByteBuffer(cap, keepTail: keepTail);
    final err = _BoundedByteBuffer(cap, keepTail: keepTail);
    var timedOut = false;
    var exited = false;
    final a = process.stdout.listen(out.add);
    final b = process.stderr.listen(err.add);
    final drained = Future.wait([a.asFuture<void>(), b.asFuture<void>()]);
    Timer? force;
    void terminate() {
      timedOut = true;
      _killProcessTree(process);
      force = Timer(
        const Duration(seconds: 2),
        () => _killProcessTree(process, force: true),
      );
    }

    final timer = timeoutSeconds == null
        ? null
        : Timer(Duration(seconds: timeoutSeconds), terminate);
    try {
      final input = _writeBoundedCommandInput(process, stdin);
      final (code, _) = await (process.exitCode, input).wait;
      exited = true;
      try {
        await drained.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        // Grandchildren holding pipes open must not hang bounded commands.
      }
      return BridgeExecResult(
        exitCode: code,
        stdout: out.decodeUtf8(),
        stderr: err.decodeUtf8(),
        stdoutTruncated: out.truncated,
        stderrTruncated: err.truncated,
        timedOut: timedOut,
      );
    } finally {
      timer?.cancel();
      force?.cancel();
      if (!exited) {
        _killProcessTree(process, force: true);
      }
      await a.cancel();
      await b.cancel();
    }
  }

  Future<void> _writeBoundedCommandInput(Process process, String? input) async {
    try {
      if (input != null) process.stdin.add(utf8.encode(input));
      await process.stdin.close();
    } on SocketException catch (error) {
      // A command can exit normally without consuming its entire input.
      if (error.osError?.errorCode != 32) rethrow;
    }
  }

  @override
  Future<BridgeExecResult> containerReadLogs(
    String id, {
    required int tail,
    String? since,
  }) => _runBoundedCommand(
    [
      'container',
      'logs',
      '--timestamps',
      '--tail',
      '$tail',
      if (since != null) ...['--since', since],
      '--',
      id,
    ],
    timeoutSeconds: 60,
    keepTail: true,
  );

  @override
  Stream<BridgeLogEvent> containerLogs(String id, {int? tail = 500}) =>
      streamLogs(id, tail: tail);

  Stream<BridgeLogEvent> streamLogs(String id, {int? tail = 500}) async* {
    final process = cliStart([
      'container',
      'logs',
      '--follow',
      '--timestamps',
      if (tail != null) ...['--tail', '$tail'],
      '--',
      id,
    ]);
    final events = StreamController<BridgeLogEvent>();
    final a = process.stdoutLines.listen(
      (s) => events.add(
        BridgeLogEvent.data(source: 'stdout', bytes: utf8.encode('$s\n')),
      ),
    );
    final b = process.stderrLines.listen(
      (s) => events.add(
        BridgeLogEvent.data(source: 'stderr', bytes: utf8.encode('$s\n')),
      ),
    );
    unawaited(
      process.exitCode.then((code) {
        if (code != 0) {
          events.add(BridgeLogEvent.error('docker logs exit $code'));
        }
        events.add(const BridgeLogEvent.eof());
        return events.close();
      }),
    );
    try {
      yield* events.stream;
    } finally {
      await process.terminate();
      await a.cancel();
      await b.cancel();
    }
  }

  @override
  Future<Map<String, Object?>> containerStats(String id) async {
    final raw = await _json([
      'container',
      'stats',
      '--no-stream',
      '--format',
      '{{json .}}',
      '--',
      id,
    ]) as Map;
    final mem = '${raw['MemUsage']}'.split('/');
    final net = '${raw['NetIO']}'.split('/');
    final block = '${raw['BlockIO']}'.split('/');
    return {
      'id': id,
      'memoryUsageBytes': parseSize(mem.first),
      'memoryLimitBytes': mem.length > 1 ? parseSize(mem[1]) : null,
      'networkRxBytes': parseSize(net.first),
      'networkTxBytes': net.length > 1 ? parseSize(net[1]) : null,
      'blockReadBytes': parseSize(block.first),
      'blockWriteBytes': block.length > 1 ? parseSize(block[1]) : null,
      'numProcesses': int.tryParse('${raw['PIDs']}'),
      'cpuPercent': double.tryParse('${raw['CPUPerc']}'.replaceAll('%', '')),
    };
  }

  static const Map<String, int> _sizePowers = <String, int>{
    'B': 0,
    'KB': 1,
    'KIB': 1,
    'MB': 2,
    'MIB': 2,
    'GB': 3,
    'GIB': 3,
    'TB': 4,
    'TIB': 4,
    'PB': 5,
    'PIB': 5,
  };

  static int? parseSize(String raw) {
    final m = RegExp(
      r'^\s*(\d+(?:\.\d+)?)\s*((?:[KMGTP]i?)?B)',
      caseSensitive: false,
    ).firstMatch(raw);
    if (m == null) return null;
    final value = double.tryParse(m[1]!);
    if (value == null || !value.isFinite) return null;
    final unit = m[2]!.toUpperCase();
    final power = _sizePowers[unit];
    if (power == null) return null;
    var factor = 1;
    for (var i = 0; i < power; i++) {
      factor *= unit.contains('I') ? 1024 : 1000;
    }
    final scaled = value * factor;
    if (!scaled.isFinite || scaled < 0 || scaled >= 9223372036854774784.0) {
      return null;
    }
    return scaled.round();
  }

  @override
  Future<BridgeCommandResult> volumeCreate({
    required String name,
    String? driver,
    Map<String, String> labels = const {},
    Map<String, String> opts = const {},
  }) => cliRunBounded([
    'volume',
    'create',
    if (driver != null) ...['--driver', driver],
    for (final entry in opts.entries) ...[
      '--opt',
      '${entry.key}=${entry.value}',
    ],
    for (final entry in labels.entries) ...[
      '--label',
      '${entry.key}=${entry.value}',
    ],
    '--',
    name,
  ]);

  @override
  Future<BridgeCommandResult> volumeInspect(String name) =>
      cliRunBounded(['volume', 'inspect', '--', name]);

  @override
  Future<BridgeCommandResult> volumeDelete(String name, {bool force = false}) =>
      cliRunBounded(['volume', 'rm', if (force) '--force', '--', name]);

  @override
  Future<BridgeCommandResult> volumePrune({
    bool all = false,
    List<String> filters = const [],
  }) => cliRunBounded([
    'volume',
    'prune',
    '--force',
    if (all) '--all',
    for (final filter in filters) ...['--filter', filter],
  ]);

  @override
  Future<BridgeCommandResult> networkList() async {
    final result = await cliRunBounded(['network', 'ls', '--quiet']);
    if (!result.ok || result.outputMayBeIncomplete) return result;
    final ids = result.stdout
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toList();
    if (ids.isEmpty) {
      return const BridgeCommandResult(exitCode: 0, stdout: '[]', stderr: '');
    }
    const batchSize = 100;
    if (ids.length <= batchSize) {
      return cliRunBounded(['network', 'inspect', '--', ...ids]);
    }
    final entries = <Object?>[];
    for (var i = 0; i < ids.length; i += batchSize) {
      final batch = ids.skip(i).take(batchSize).toList(growable: false);
      final inspected = await cliRunBounded([
        'network',
        'inspect',
        '--',
        ...batch,
      ]);
      if (!inspected.ok || inspected.outputMayBeIncomplete) return inspected;
      final decoded = _decodeJson(inspected.stdout, 'network inspect');
      if (decoded is! List) {
        throw const BridgeCallException('Invalid Docker JSON: network inspect');
      }
      entries.addAll(decoded);
    }
    return BridgeCommandResult(
      exitCode: 0,
      stdout: jsonEncode(entries),
      stderr: '',
    );
  }

  @override
  Future<BridgeCommandResult> networkInspect(String id) =>
      cliRunBounded(['network', 'inspect', '--', id]);

  @override
  Future<BridgeCommandResult> networkCreate({
    required String name,
    String? driver,
    String? subnet,
    String? gateway,
    bool internal = false,
    Map<String, String> labels = const {},
  }) => cliRunBounded([
    'network',
    'create',
    if (driver != null) ...['--driver', driver],
    if (subnet != null) ...['--subnet', subnet],
    if (gateway != null) ...['--gateway', gateway],
    if (internal) '--internal',
    for (final entry in labels.entries) ...[
      '--label',
      '${entry.key}=${entry.value}',
    ],
    '--',
    name,
  ]);

  @override
  Future<BridgeCommandResult> networkDelete(String id) =>
      cliRunBounded(['network', 'rm', '--', id]);

  @override
  Future<BridgeCommandResult> networkConnect(
    String network,
    String container, {
    List<String> aliases = const [],
  }) => cliRunBounded([
    'network',
    'connect',
    for (final alias in aliases) ...['--alias', alias],
    '--',
    network,
    container,
  ]);

  @override
  Future<BridgeCommandResult> networkDisconnect(
    String network,
    String container, {
    bool force = false,
  }) => cliRunBounded([
    'network',
    'disconnect',
    if (force) '--force',
    '--',
    network,
    container,
  ]);

  @override
  Future<BridgeCommandResult> networkPrune({List<String> filters = const []}) =>
      cliRunBounded([
        'network',
        'prune',
        '--force',
        for (final filter in filters) ...['--filter', filter],
      ]);

  @override
  Future<BridgeCommandResult> composeHelp() =>
      cliRunBounded(['compose', '--help']);

  @override
  Future<BridgeCommandResult> composeVersion() =>
      cliRunBounded(['compose', 'version', '--format', 'json']);
  @override
  Future<BridgeCommandResult> composeRun(
    List<String> arguments, {
    Duration? timeout,
  }) => cliRunBounded([
    'compose',
    ...arguments,
  ], timeout: timeout ?? const Duration(minutes: 10));

  @override
  Future<BridgeExecResult> composeCapture(
    List<String> arguments, {
    String? stdin,
    int? timeoutSeconds = 60,
    bool keepTail = false,
  }) => _runBoundedCommand(
    ['compose', ...arguments],
    timeoutSeconds: timeoutSeconds,
    stdin: stdin,
    keepTail: keepTail,
  );

  @override
  Future<List<Map<String, Object?>>> imageList() async {
    final result = await cliRunForIdentity([
      'image',
      'ls',
      '--all',
      '--quiet',
      '--no-trunc',
    ]);
    if (!result.ok) throw BridgeCallException(result.combinedOutput);
    const incomplete = BridgeCallException('Incomplete Docker image inventory');
    if (result.outputMayBeIncomplete) throw incomplete;
    final ids = result.stdout
        .split(RegExp(r'\s+'))
        .where((s) => s.isNotEmpty)
        .toSet()
        .toList();
    final fullId = RegExp(r'^sha256:[0-9a-f]{64}$');
    if (!ids.every(fullId.hasMatch)) throw incomplete;

    const format =
        '{"Id":{{json (index . "Id")}},'
        '"RepoTags":{{json (index . "RepoTags")}},'
        '"RepoDigests":{{json (index . "RepoDigests")}},'
        '"Size":{{json (index . "Size")}},'
        '"Created":{{json (index . "Created")}},'
        '"Labels":{{with (index . "Config")}}{{json (index . "Labels")}}'
        '{{else}}null{{end}}}';
    final rows = <Map<String, Object?>>[];
    const batchSize = 100;
    for (var i = 0; i < ids.length; i += batchSize) {
      final batch = ids.skip(i).take(batchSize).toList();
      final inspected = await cliRunForIdentity([
        'image',
        'inspect',
        '--format',
        format,
        ...batch,
      ]);
      if (inspected.outputMayBeIncomplete) throw incomplete;
      if (!inspected.ok) {
        throw BridgeCallException(
          'Docker image inspect failed (${inspected.exitCode}): '
          '${inspected.stderr.trim()}',
        );
      }

      final remaining = batch.toSet();
      final byId = <String, Map<String, Object?>>{};
      for (final line in const LineSplitter().convert(
        inspected.stdout.trim(),
      )) {
        final Object? raw;
        try {
          raw = jsonDecode(line);
        } on FormatException {
          throw incomplete;
        }
        if (raw is! Map<String, Object?> || !remaining.remove(raw['Id'])) {
          throw incomplete;
        }
        byId[raw['Id'] as String] = raw;
      }
      if (remaining.isNotEmpty) throw incomplete;

      for (final id in batch) {
        final raw = byId[id]!;
        final repoTags = raw['RepoTags'];
        final repoDigests = raw['RepoDigests'];
        final size = raw['Size'];
        final created = raw['Created'];
        final labels = raw['Labels'];
        if ((repoTags != null &&
                (repoTags is! List || repoTags.any((tag) => tag is! String))) ||
            (repoDigests != null &&
                (repoDigests is! List ||
                    repoDigests.any((digest) => digest is! String))) ||
            (size != null && size is! int) ||
            (created != null && created is! String) ||
            (labels != null && labels is! Map)) {
          throw incomplete;
        }
        final normalizedLabels = labels is Map
            ? <String, String>{
                for (final entry in labels.entries)
                  if (entry.key is String && entry.value is String)
                    entry.key as String: entry.value as String,
              }
            : const <String, String>{};
        final tags = (repoTags as List? ?? [])
            .whereType<String>()
            .where((tag) => tag != '<none>:<none>')
            .toList();
        for (final tag in tags.isEmpty ? [id] : tags) {
          rows.add({
            'reference': tag,
            'digest': id,
            'repoDigests': repoDigests,
            'sizeBytes': size,
            'createdAt': created,
            'labels': normalizedLabels,
          });
        }
      }
    }
    return rows;
  }

  @override
  Future<Map<String, Object?>> imageInspect(String reference) async {
    final raw =
        (await _json(['image', 'inspect', '--', reference]) as List).single
            as Map;
    final config = raw['Config'] as Map? ?? {};
    return {
      'reference': reference,
      'digest': raw['Id'],
      'sizeBytes': raw['Size'],
      'layers': (raw['RootFS']?['Layers'] as List? ?? []).length,
      'platforms': ['${raw['Os']}/${raw['Architecture']}'],
      'config': {
        'env': config['Env'] ?? [],
        'entrypoint': config['Entrypoint'] ?? [],
        'cmd': config['Cmd'] ?? [],
        'exposedPorts': (config['ExposedPorts'] as Map? ?? {}).keys.toList(),
        'labels': config['Labels'] ?? {},
      },
    };
  }

  @override
  Future<BridgeCommandResult> imageInspectRaw(String reference) =>
      cliRunBounded(['image', 'inspect', '--', reference]);

  @override
  Future<BridgeCommandResult> imageHistory(String reference) => cliRunBounded([
    'image',
    'history',
    '--no-trunc',
    '--format',
    '{{json .}}',
    '--',
    reference,
  ]);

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
  }) => cliRunBounded(
    [
      'build',
      if (dockerfile != null) ...['--file', dockerfile],
      if (tag != null) ...['--tag', tag],
      for (final entry in buildArgs.entries) ...[
        '--build-arg',
        '${entry.key}=${entry.value}',
      ],
      if (target != null) ...['--target', target],
      if (noCache) '--no-cache',
      if (platform != null) ...['--platform', platform],
      '--',
      contextDir,
    ],
    timeout: timeout ?? const Duration(minutes: 20),
    keepTail: true,
  );

  @override
  Future<void> imageTag({required String source, required String target}) =>
      _write(['image', 'tag', '--', source, target]);

  @override
  Future<BridgeCommandResult> imagePush(
    String reference, {
    Duration? timeout,
  }) => cliRunBounded(
    ['image', 'push', '--', reference],
    timeout: timeout ?? const Duration(minutes: 10),
    keepTail: true,
  );

  @override
  Future<BridgeCommandResult> imagePrune({
    bool all = false,
    List<String> filters = const [],
  }) => cliRunBounded([
    'image',
    'prune',
    '--force',
    if (all) '--all',
    for (final filter in filters) ...['--filter', filter],
  ]);

  @override
  Future<void> imageDelete(String reference) =>
      _write(['image', 'rm', '--no-prune', '--', reference]);
  @override
  Future<Map<String, Object?>> imagePull({
    required String pullId,
    required String reference,
    String? platform,
    Duration? timeout,
  }) async {
    const maxMessageBytes = 64 * 1024;
    final process = cliStart([
      'image',
      'pull',
      if (platform != null) ...['--platform', platform],
      '--',
      reference,
    ]);
    _pulls[pullId] = process;
    final messages = _BoundedByteBuffer(maxMessageBytes, keepTail: true);
    void progress(String line) {
      messages.add(utf8.encode('$line\n'));
      _progress.add(BridgeImagePullEvent(pullId: pullId, description: line));
    }

    var timedOut = false;
    final timer = Timer(timeout ?? defaultImagePullTimeout, () {
      timedOut = true;
      unawaited(process.terminate());
    });
    final a = process.stdoutLines.listen(progress),
        b = process.stderrLines.listen(progress);
    try {
      final code = await process.exitCode;
      if (_cancelled.remove(pullId)) {
        return {'reference': reference, 'cancelled': true};
      }
      if (timedOut) {
        throw const BridgeCallException('Docker image pull timed out.');
      }
      if (code != 0) throw BridgeCallException(messages.decodeUtf8());
      return await imageInspect(reference);
    } finally {
      timer.cancel();
      _pulls.remove(pullId);
      _cancelled.remove(pullId);
      await a.cancel();
      await b.cancel();
    }
  }

  @override
  Future<void> imagePullCancel(String pullId) async {
    final p = _pulls[pullId];
    if (p != null) {
      _cancelled.add(pullId);
      await p.terminate();
    }
  }

  @override
  Stream<BridgeImagePullEvent> imagePullEvents() => _progress.stream;
}

void _killProcessTree(Process process, {bool force = false}) {
  final pid = process.pid;
  if (pid > 0) {
    try {
      Process.runSync('pkill', [
        force ? '-KILL' : '-TERM',
        '-P',
        '$pid',
      ], runInShell: false);
    } on Object {
      // Best-effort descendant cleanup.
    }
  }
  try {
    process.kill(force ? ProcessSignal.sigkill : ProcessSignal.sigterm);
  } on Object {
    // Process may have already exited.
  }
}

class _BoundedByteBuffer {
  _BoundedByteBuffer(this.cap, {required this.keepTail});

  final int cap;
  final bool keepTail;
  final BytesBuilder _head = BytesBuilder(copy: false);
  final ListQueue<Uint8List> _tailChunks = ListQueue<Uint8List>();
  int _tailLength = 0;
  bool truncated = false;

  void add(List<int> bytes) {
    if (bytes.isEmpty) return;
    if (!keepTail) {
      if (_head.length <= cap) {
        final take = cap + 1 - _head.length;
        if (bytes.length <= take) {
          _head.add(bytes);
        } else {
          _head.add(bytes.sublist(0, take));
        }
        if (_head.length > cap) {
          truncated = true;
        }
      } else {
        truncated = true;
      }
      return;
    }
    if (cap <= 0) {
      truncated = true;
      return;
    }
    if (bytes.length >= cap) {
      if (_tailLength > 0 || bytes.length > cap) {
        truncated = true;
      }
      _tailChunks.clear();
      _tailChunks.add(
        Uint8List.fromList(
          bytes.length == cap ? bytes : bytes.sublist(bytes.length - cap),
        ),
      );
      _tailLength = cap;
      return;
    }
    _tailChunks.addLast(Uint8List.fromList(bytes));
    _tailLength += bytes.length;
    while (_tailLength > cap) {
      truncated = true;
      final excess = _tailLength - cap;
      final first = _tailChunks.first;
      if (first.length <= excess) {
        _tailChunks.removeFirst();
        _tailLength -= first.length;
      } else {
        _tailChunks.removeFirst();
        _tailChunks.addFirst(Uint8List.sublistView(first, excess));
        _tailLength -= excess;
      }
    }
  }

  String decodeUtf8() {
    if (!keepTail) {
      final bytes = _head.toBytes();
      var end = bytes.length;
      if (end > cap) {
        end = cap;
        while (end > 0 && (bytes[end] & 0xc0) == 0x80) {
          end--;
        }
      }
      return utf8.decode(
        end == bytes.length ? bytes : Uint8List.sublistView(bytes, 0, end),
        allowMalformed: true,
      );
    }
    final builder = BytesBuilder(copy: false);
    for (final chunk in _tailChunks) {
      builder.add(chunk);
    }
    final bytes = builder.toBytes();
    var start = 0;
    if (truncated) {
      while (start < bytes.length && (bytes[start] & 0xc0) == 0x80) {
        start++;
      }
    }
    return utf8.decode(
      start == 0 ? bytes : Uint8List.sublistView(bytes, start),
      allowMalformed: true,
    );
  }
}

class _DockerProcess implements BridgeCliProcess {
  _DockerProcess(Future<Process> Function() launch) {
    _exit = _run(launch);
  }
  final _stdout = _ReplayLines(), _stderr = _ReplayLines();
  bool get outputMayBeIncomplete => _stdout.overflowed || _stderr.overflowed;
  Process? _process;
  bool _terminated = false;
  late final Future<int> _exit;

  Future<int> _run(Future<Process> Function() launch) async {
    StreamSubscription<String>? out;
    StreamSubscription<String>? err;
    Timer? lateForce;
    try {
      final p = await launch();
      _process = p;
      try {
        await p.stdin.close();
      } on Object {
        // Ignore stdin close failures on early-exiting processes.
      }
      if (_terminated) {
        _killProcessTree(p);
        lateForce = Timer(
          const Duration(seconds: 2),
          () => _killProcessTree(p, force: true),
        );
      }
      out = p.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(_stdout.add);
      err = p.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .listen(_stderr.add);
      final drained = Future.wait([out.asFuture<void>(), err.asFuture<void>()]);
      final code = await p.exitCode;
      try {
        await drained.timeout(const Duration(seconds: 2));
      } on TimeoutException {
        // Grandchildren holding pipes open must not hang exitCode.
      }
      return code;
    } catch (e) {
      _stderr.add('$e');
      return 127;
    } finally {
      lateForce?.cancel();
      _process = null;
      await out?.cancel();
      await err?.cancel();
      _stdout.close();
      _stderr.close();
    }
  }

  @override
  Stream<String> get stdoutLines => _stdout.stream;
  @override
  Stream<String> get stderrLines => _stderr.stream;
  @override
  Future<int> get exitCode => _exit;
  @override
  Future<void> terminate() async {
    _terminated = true;
    final p = _process;
    if (p == null) {
      await _exit;
      return;
    }
    _killProcessTree(p);
    final timer = Timer(
      const Duration(seconds: 2),
      () => _killProcessTree(p, force: true),
    );
    try {
      await _exit;
    } finally {
      timer.cancel();
    }
  }
}

class _ReplayLines {
  static const int _capacity = 5000;
  final ListQueue<String> _lines = ListQueue<String>();
  bool overflowed = false;
  final _events = StreamController<String>.broadcast(sync: true);
  bool _done = false;
  Stream<String> get stream => Stream<String>.multi((sink) {
    for (final line in _lines) {
      sink.addSync(line);
    }
    if (_done) {
      sink.closeSync();
      return;
    }
    final sub = _events.stream.listen(sink.addSync, onDone: sink.closeSync);
    sink.onCancel = sub.cancel;
  });
  void add(String line) {
    if (_lines.length >= _capacity) {
      overflowed = true;
      _lines.removeFirst();
    }
    _lines.addLast(line);
    _events.add(line);
  }

  void close() {
    _done = true;
    unawaited(_events.close());
  }
}
