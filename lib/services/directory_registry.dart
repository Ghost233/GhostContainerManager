import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'compose_project_input.dart';
import 'errors.dart';
import 'kubernetes_joint_test.dart';
import 'kubernetes_test_run.dart';

part 'directory_cleanup_policy.dart';
part 'retained_cleanup_record.dart';

// macOS flock locks open file descriptions, unlike process-scoped fcntl locks.
// Isolates can therefore contend safely even inside the same process.
final class _MacFileLock {
  static final _libc = DynamicLibrary.open('/usr/lib/libSystem.B.dylib');
  static final _malloc = _libc
      .lookupFunction<
        Pointer<Uint8> Function(IntPtr),
        Pointer<Uint8> Function(int)
      >('malloc');
  static final _free = _libc
      .lookupFunction<
        Void Function(Pointer<Void>),
        void Function(Pointer<Void>)
      >('free');
  static final _open = _libc
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Int32),
        int Function(Pointer<Uint8>, int)
      >('open');
  static final _flock = _libc
      .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
        'flock',
      );
  static final _close = _libc
      .lookupFunction<Int32 Function(Int32), int Function(int)>('close');
  static final _errno = _libc
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        '__error',
      );

  static int tryAcquire(String path, {bool onlyIfIdle = false}) {
    if (!Platform.isMacOS) {
      throw UnsupportedError('Directory registry locking requires macOS');
    }
    final bytes = utf8.encode(path);
    if (bytes.contains(0)) throw ArgumentError.value(path, 'path');
    final name = _malloc(bytes.length + 1);
    if (name == nullptr) throw StateError('Cannot allocate lock path');
    try {
      name.asTypedList(bytes.length + 1)
        ..setAll(0, bytes)
        ..[bytes.length] = 0;
      // O_RDWR | O_CLOEXEC. The lock file is created by Dart before this call;
      // open's variadic O_CREAT mode argument has a different arm64 ABI.
      final fd = _open(name, 0x01000002);
      if (fd < 0) _throwError('Cannot open lock file', path);
      while (_flock(fd, 6) != 0) {
        final error = _errno().value;
        if (error == 4) continue; // EINTR
        _close(fd);
        if (error == 35) {
          if (onlyIfIdle) throw _composeBusy();
          return -1;
        }
        throw FileSystemException(
          'Cannot acquire lock',
          path,
          OSError('', error),
        );
      }
      return fd;
    } finally {
      _free(name.cast());
    }
  }

  static void release(int fd, String path) {
    // close releases the flock even if an explicit unlock would fail.
    if (_close(fd) != 0) _throwError('Cannot close lock file', path);
  }

  static Never _throwError(String message, String path) {
    throw FileSystemException(message, path, OSError('', _errno().value));
  }
}

GcmException _composeBusy() =>
    const GcmException(GcmErrorCode.conflict, 'Compose 项目仍有操作在执行。');

/// The last durably completed step; [completed] includes the final refresh.
enum CreationPhase { prepared, created, registered, started, completed }

/// The step that failed, without persisting error messages or runtime secrets.
enum CreationFailureStage { create, register, start, refresh }

/// Only recovery identity is stored; runtime configuration and secrets are not.
class CreationIntent {
  const CreationIntent({
    required this.operationId,
    required this.directory,
    required this.businessName,
    required this.runtimeName,
    required this.phase,
    this.containerId,
    this.shouldStart,
    this.failureStage,
  });

  final String operationId;
  final String directory;
  final String businessName;
  final String runtimeName;
  final CreationPhase phase;
  final String? containerId;

  /// Null means an old record whose start requirement is unknown.
  final bool? shouldStart;
  final CreationFailureStage? failureStage;

  Map<String, Object?> toJson() => {
    'operationId': operationId,
    'directory': directory,
    'businessName': businessName,
    'runtimeName': runtimeName,
    'phase': phase.name,
    if (containerId != null) 'containerId': containerId,
    if (shouldStart != null) 'shouldStart': shouldStart,
    if (failureStage != null) 'failureStage': failureStage!.name,
  };

  static CreationIntent fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.keys.any(
          (key) => !const {
            'operationId',
            'directory',
            'businessName',
            'runtimeName',
            'phase',
            'containerId',
            'shouldStart',
            'failureStage',
          }.contains(key),
        ) ||
        value['operationId'] is! String ||
        value['directory'] is! String ||
        value['businessName'] is! String ||
        value['runtimeName'] is! String ||
        value['phase'] is! String ||
        (value.containsKey('containerId') && value['containerId'] is! String) ||
        (value.containsKey('shouldStart') && value['shouldStart'] is! bool) ||
        (value.containsKey('failureStage') &&
            value['failureStage'] is! String)) {
      throw const FormatException('Invalid creation intent');
    }
    final phase = CreationPhase.values.where((p) => p.name == value['phase']);
    final id = value['containerId'] as String?;
    final start = value['shouldStart'] as bool?;
    final failureName = value['failureStage'];
    final failures = CreationFailureStage.values.where(
      (s) => s.name == failureName,
    );
    if (phase.length != 1 ||
        (failureName != null && failures.length != 1) ||
        (phase.isNotEmpty &&
            phase.single == CreationPhase.started &&
            start != true) ||
        (phase.isNotEmpty &&
            phase.single == CreationPhase.completed &&
            start == null) ||
        (phase.isNotEmpty &&
            failureName != null &&
            !_failureAllowed(phase.single, start, failures.single)) ||
        !_operationPattern.hasMatch(value['operationId'] as String) ||
        !(value['directory'] as String).startsWith('/') ||
        (value['businessName'] as String).isEmpty ||
        (value['runtimeName'] as String).isEmpty ||
        (phase.single == CreationPhase.prepared ? id != null : !_validId(id))) {
      throw const FormatException('Invalid creation intent');
    }
    return CreationIntent(
      operationId: value['operationId'] as String,
      directory: value['directory'] as String,
      businessName: value['businessName'] as String,
      runtimeName: value['runtimeName'] as String,
      phase: phase.single,
      containerId: id,
      shouldStart: start,
      failureStage: failureName == null ? null : failures.single,
    );
  }
}

bool _failureAllowed(
  CreationPhase phase,
  bool? start,
  CreationFailureStage failure,
) => switch (failure) {
  CreationFailureStage.create => phase == CreationPhase.prepared,
  CreationFailureStage.register => phase == CreationPhase.created,
  CreationFailureStage.start =>
    phase == CreationPhase.registered && start == true,
  CreationFailureStage.refresh =>
    (phase == CreationPhase.registered && start == false) ||
        (phase == CreationPhase.started && start == true),
};

final _operationPattern = RegExp(r'^[a-zA-Z0-9_-]{1,128}$');
final _containerPattern = RegExp(r'^[0-9a-f]{64}$');
bool _validId(String? id) => id != null && _containerPattern.hasMatch(id);

String? _resourceContainerId(String resource) {
  const prefix = 'container:';
  if (!resource.toLowerCase().startsWith(prefix)) return null;
  final id = resource.substring(prefix.length).toLowerCase();
  return _validId(id) ? id : null;
}

/// An explicitly retained Compose one-off and its cleanup requirements.
class RetainedContainer {
  const RetainedContainer({
    required this.id,
    required this.name,
    this.purpose = 'Compose one-off task',
    this.collectedExit,
    this.keep = false,
    this.dependsOn = const [],
  });

  final String id;
  final String name;
  final String purpose;
  final String? collectedExit;
  final bool keep;
  final List<String> dependsOn;

  Map<String, Object?> toJson() => {
    'name': name,
    'purpose': purpose,
    'collectedExit': ?collectedExit,
    'keep': keep,
    'dependsOn': dependsOn,
  };

  static RetainedContainer fromJson(String id, Object? data) {
    if (!_validId(id) ||
        data is! Map<String, dynamic> ||
        data['name'] is! String ||
        !_taskNamePattern.hasMatch(data['name'] as String) ||
        data['purpose'] is! String ||
        (data['collectedExit'] != null && data['collectedExit'] is! String) ||
        data['keep'] is! bool ||
        data['dependsOn'] is! List ||
        (data['dependsOn'] as List).any((id) => id is! String)) {
      throw const FormatException('Invalid retained container');
    }
    return RetainedContainer(
      id: id,
      name: data['name'] as String,
      purpose: data['purpose'] as String,
      collectedExit: data['collectedExit'] as String?,
      keep: data['keep'] as bool,
      dependsOn: List.unmodifiable((data['dependsOn'] as List).cast<String>()),
    );
  }
}

final _taskNamePattern = RegExp(r'^gcm-task-[0-9a-f]{32}$');
const composeTaskLabel = 'io.ghostcontainermanager.compose.task';

class KubernetesServiceOwnership {
  const KubernetesServiceOwnership({
    required this.targetId,
    required this.namespaceUid,
    required this.kind,
    required this.name,
    required this.uid,
    required this.files,
  });
  final String targetId, namespaceUid, kind, name, uid;
  final List<String> files;

  static const Set<String> supportedKinds = {
    'Deployment',
    'Service',
    'ConfigMap',
    'Secret',
    'PersistentVolumeClaim',
    'Ingress',
    'StatefulSet',
    'DaemonSet',
    'CronJob',
    'HorizontalPodAutoscaler',
  };

  Map<String, Object> toJson() => {
    'targetId': targetId,
    'namespaceUid': namespaceUid,
    'kind': kind,
    'name': name,
    'uid': uid,
    'files': files,
  };
  factory KubernetesServiceOwnership.fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.length != 6 ||
        [
          'targetId',
          'namespaceUid',
          'kind',
          'name',
          'uid',
        ].any((k) => value[k] is! String || (value[k] as String).isEmpty) ||
        !supportedKinds.contains(value['kind']) ||
        value['files'] is! List ||
        (value['files'] as List).isEmpty ||
        (value['files'] as List).any(
          (v) => v is! String || !v.startsWith('/'),
        )) {
      throw const FormatException('Invalid Kubernetes service ownership');
    }
    return KubernetesServiceOwnership(
      targetId: value['targetId'] as String,
      namespaceUid: value['namespaceUid'] as String,
      kind: value['kind'] as String,
      name: value['name'] as String,
      uid: value['uid'] as String,
      files: List<String>.unmodifiable(value['files'] as List),
    );
  }
}

class _RegistryData {
  _RegistryData(
    this.entries,
    this.intents,
    this.retained,
    this.kubernetes,
    this.testRuns,
    this.jointTests,
    this.publicNamespaces,
    this.directoryIdentities,
    this.cleanupPolicies,
    this.retainedCleanup, {
    Map<String, ComposeProjectInput>? composeSources,
    List<KubernetesServiceOwnership>? kubernetesServices,
    Map<String, Map<String, String>>? kubernetesNamespaceNames,
    this.imageHistoryRevision = 0,
  }) : composeSources = composeSources ?? {},
       kubernetesServices = kubernetesServices ?? [],
       kubernetesNamespaceNames = kubernetesNamespaceNames ?? {};
  final Map<String, List<String>> entries;
  final Map<String, CreationIntent> intents;
  final Map<String, RetainedContainer> retained;
  final Map<String, Map<String, String>> kubernetes;
  final Map<String, KubernetesTestRun> testRuns;
  final Map<String, JointTestGroup> jointTests;
  final Map<String, Map<String, String>> publicNamespaces;

  final Map<String, String> directoryIdentities;
  final Map<String, _StoredCleanupPolicy> cleanupPolicies;
  final Map<String, RetainedCleanupRecord> retainedCleanup;
  final Map<String, ComposeProjectInput> composeSources;
  final List<KubernetesServiceOwnership> kubernetesServices;
  final Map<String, Map<String, String>> kubernetesNamespaceNames;
  int imageHistoryRevision;

  _RegistryData clone() => _RegistryData(
    {for (final e in entries.entries) e.key: List<String>.from(e.value)},
    Map<String, CreationIntent>.from(intents),
    Map<String, RetainedContainer>.from(retained),
    {
      for (final e in kubernetes.entries)
        e.key: Map<String, String>.from(e.value),
    },
    Map<String, KubernetesTestRun>.from(testRuns),
    Map<String, JointTestGroup>.from(jointTests),
    {
      for (final e in publicNamespaces.entries)
        e.key: Map<String, String>.from(e.value),
    },
    Map<String, String>.from(directoryIdentities),
    {for (final e in cleanupPolicies.entries) e.key: e.value.clone()},
    Map<String, RetainedCleanupRecord>.from(retainedCleanup),
    composeSources: Map<String, ComposeProjectInput>.from(composeSources),
    kubernetesServices: List<KubernetesServiceOwnership>.from(
      kubernetesServices,
    ),
    kubernetesNamespaceNames: {
      for (final e in kubernetesNamespaceNames.entries)
        e.key: Map<String, String>.from(e.value),
    },
    imageHistoryRevision: imageHistoryRevision,
  );

  int get _version {
    if (publicNamespaces.isNotEmpty) return 6;
    if (jointTests.isNotEmpty) return 5;
    if (testRuns.isNotEmpty) return 4;
    if (kubernetes.isNotEmpty) return 3;
    return retained.isEmpty ? 1 : 2;
  }

  Map<String, Object> toJson() {
    final version = _version;
    return {
      'version': version,
      'entries': entries,
      'intents': intents.map((key, value) => MapEntry(key, value.toJson())),
      if (kubernetesServices.isNotEmpty)
        'kubernetesServices': kubernetesServices
            .map((v) => v.toJson())
            .toList(),
      if (kubernetesNamespaceNames.isNotEmpty)
        'kubernetesNamespaceNames': kubernetesNamespaceNames,
      if (version >= 2)
        'retained': retained.map((key, value) => MapEntry(key, value.toJson())),
      if (version >= 3) 'kubernetes': kubernetes,
      if (version >= 4)
        'kubernetesTestRuns': testRuns.map(
          (id, run) => MapEntry(id, run.toJson()),
        ),
      if (version >= 5)
        'kubernetesJointTests': jointTests.map(
          (name, group) => MapEntry(name, group.toJson()),
        ),
      if (version >= 6) 'kubernetesPublicNamespaces': publicNamespaces,
      if (directoryIdentities.isNotEmpty)
        'directoryIdentities': directoryIdentities,
      if (imageHistoryRevision != 0)
        'imageHistoryRevision': imageHistoryRevision,
      if (composeSources.isNotEmpty)
        'composeSources': composeSources.map(
          (id, source) => MapEntry(id, {
            'project': source.projectName,
            'files': source.files,
            'envFiles': source.envFiles,
          }),
        ),
      if (cleanupPolicies.isNotEmpty)
        'cleanupPolicies': cleanupPolicies.map(
          (path, policy) => MapEntry(path, policy.toJson()),
        ),
      if (retainedCleanup.isNotEmpty)
        'retainedCleanup': retainedCleanup.map(
          (key, record) => MapEntry(key, {
            ...record.toJson(),
            'directoryIdentity': ?record.directoryIdentity,
            'engineId': ?record.engineId,
            'workspaceVolumes': ?record.workspaceVolumes,
            'volumeTarget': ?record.volumeTarget,
          }),
        ),
    };
  }
}

// jsonDecode validates syntax first but discards repeated keys. Compare decoded
// key tokens within each object, keeping arrays and objects on an explicit stack.
void _rejectDuplicateKeys(String source) {
  final scopes = <Set<String>?>[];
  var i = 0;
  while (i < source.length) {
    final char = source.codeUnitAt(i);
    if (char == 0x22) {
      final start = i++;
      while (source.codeUnitAt(i) != 0x22) {
        if (source.codeUnitAt(i) == 0x5c) i++;
        i++;
      }
      i++;
      var next = i;
      while (next < source.length &&
          const [0x20, 0x09, 0x0a, 0x0d].contains(source.codeUnitAt(next))) {
        next++;
      }
      if (next < source.length && source.codeUnitAt(next) == 0x3a) {
        final key = jsonDecode(source.substring(start, i)) as String;
        if (!scopes.last!.add(key)) {
          throw const FormatException('Duplicate registry object key');
        }
      }
    } else {
      if (char == 0x7b) {
        scopes.add(<String>{});
      } else if (char == 0x5b) {
        scopes.add(null);
      } else if (char == 0x7d || char == 0x5d) {
        scopes.removeLast();
      }
      i++;
    }
  }
}

/// Shared management entry for explicit directory resource registrations.
/// [storage] is an application-owned file, not a file in the managed directory.
class DirectoryRegistry {
  DirectoryRegistry(this.storage);

  final File storage;
  static final Map<String, Future<void>> _locks = {};

  _RegistryData? _cachedData;
  DateTime? _cachedModified;
  int? _cachedSize;

  Future<String> canonicalPath(String path) async {
    if (!path.startsWith('/') || path.contains('\x00')) {
      throw ArgumentError.value(path, 'path');
    }
    final directory = Directory(path);
    if (!await directory.exists()) {
      throw ArgumentError.value(path, 'path', 'Must be an existing directory');
    }
    return directory.resolveSymbolicLinks();
  }

  /// Resolves [path] via [canonicalPath] when it exists, or resolves symbolic
  /// links of the nearest existing ancestor directory when it has been removed.
  Future<String> resolveExistingOrMissingPath(String path) async {
    if (!path.startsWith('/') || path.contains('\x00')) {
      throw ArgumentError.value(path, 'path');
    }
    try {
      return await canonicalPath(path);
    } on ArgumentError {
      // Fall through to ancestor resolution for missing directories.
    } on FileSystemException {
      // Fall through to ancestor resolution when resolution fails.
    }
    final normalized = Uri.file(
      path,
      windows: false,
    ).normalizePath().toFilePath();
    final stripped = normalized.replaceFirst(RegExp(r'/+$'), '');
    var current = stripped.isEmpty ? '/' : stripped;
    final trailing = <String>[];
    while (current != '/') {
      final entity = Directory(current);
      if (await entity.exists()) {
        try {
          final resolved = await entity.resolveSymbolicLinks();
          final base = resolved == '/' ? '' : resolved;
          return trailing.isEmpty
              ? resolved
              : '$base/${trailing.reversed.join('/')}';
        } on FileSystemException {
          break;
        }
      }
      final slash = current.lastIndexOf('/');
      trailing.add(current.substring(slash + 1));
      current = slash == 0 ? '/' : current.substring(0, slash);
    }
    return trailing.isEmpty ? '/' : '/${trailing.reversed.join('/')}';
  }

  static final _identityPattern = RegExp(r'^\d+:\d+:-?\d+\.\d{9}$');

  /// Evidence of a directory lifetime, independent of mutable directory times.
  Future<String?> directoryIdentity(String canonical) async {
    try {
      if (await canonicalPath(canonical) != canonical) {
        return null;
      }
      final result = await Process.run('/usr/bin/stat', [
        '-f',
        '%d:%i:%.9FB',
        canonical,
      ]);
      final raw = (result.stdout as String).trim();
      return result.exitCode == 0 && _identityPattern.hasMatch(raw)
          ? raw
          : null;
    } on ArgumentError {
      return null;
    } on FileSystemException {
      return null;
    } on ProcessException {
      return null;
    }
  }

  static String _resourceKey(String path, String resource) {
    final id = _resourceContainerId(resource);
    return jsonEncode([
      'resource',
      path,
      id == null ? resource : 'container:$id',
    ]);
  }

  static String _namespaceKey(String targetId, String uid) =>
      jsonEncode(['namespace', targetId, uid]);
  static String _intentKey(String id) => jsonEncode(['intent', id]);

  static bool _matchesIdentity(
    _RegistryData data,
    String key,
    String? current,
  ) => current != null && data.directoryIdentities[key] == current;

  void _clearCache() {
    _cachedData = null;
    _cachedModified = null;
    _cachedSize = null;
  }

  Future<_RegistryData> _read({bool bypassCache = false}) async {
    FileStat? stat;
    try {
      stat = storage.statSync();
    } on FileSystemException {
      stat = null;
    }
    if (!bypassCache &&
        _lockDepth == 0 &&
        stat != null &&
        stat.type != FileSystemEntityType.notFound &&
        _cachedData != null &&
        _cachedModified == stat.modified &&
        _cachedSize == stat.size) {
      return _cachedData!.clone();
    }
    // Only a genuinely absent file is an empty registry; unreadable files fail.
    String contents;
    try {
      contents = await storage.readAsString();
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 2 &&
          await FileSystemEntity.type(storage.path, followLinks: false) ==
              FileSystemEntityType.notFound) {
        _clearCache();
        return _RegistryData({}, {}, {}, {}, {}, {}, {}, {}, {}, {});
      }
      _clearCache();
      rethrow;
    }
    try {
      final data = jsonDecode(contents);
      _rejectDuplicateKeys(contents);
      if (data is! Map<String, dynamic>) {
        throw const FormatException('Invalid registry');
      }
      final Map<String, dynamic> rawEntries;
      final Map<String, dynamic> rawIntents;
      final Map<String, dynamic> rawRetained;
      var kubernetes = <String, Map<String, String>>{};
      var testRuns = <String, KubernetesTestRun>{};
      var jointTests = <String, JointTestGroup>{};
      var publicNamespaces = <String, Map<String, String>>{};
      final directoryIdentities = <String, String>{};
      final cleanupPolicies = <String, _StoredCleanupPolicy>{};
      final retainedCleanup = <String, RetainedCleanupRecord>{};
      final composeSources = <String, ComposeProjectInput>{};
      final kubernetesServices = <KubernetesServiceOwnership>[];
      final kubernetesNamespaceNames = <String, Map<String, String>>{};
      var imageHistoryRevision = 0;
      if (data.containsKey('version')) {
        if (data.containsKey('kubernetesNamespaceNames')) {
          final raw = data.remove('kubernetesNamespaceNames');
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid Kubernetes namespace names');
          }
          kubernetesNamespaceNames.addAll(
            raw.map((targetId, namespaces) {
              if (targetId.isEmpty || namespaces is! Map<String, dynamic>) {
                throw const FormatException(
                  'Invalid Kubernetes namespace names',
                );
              }
              return MapEntry(
                targetId,
                namespaces.map((uid, name) {
                  if (uid.isEmpty || name is! String || name.isEmpty) {
                    throw const FormatException(
                      'Invalid Kubernetes namespace name',
                    );
                  }
                  return MapEntry(uid, name);
                }),
              );
            }),
          );
        }
        if (data.containsKey('kubernetesServices')) {
          final raw = data.remove('kubernetesServices');
          if (raw is! List) {
            throw const FormatException(
              'Invalid Kubernetes service ownerships',
            );
          }
          kubernetesServices.addAll(
            raw.map(KubernetesServiceOwnership.fromJson),
          );
        }
        if (data.containsKey('composeSources')) {
          final raw = data.remove('composeSources');
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid Compose source records');
          }
          for (final entry in raw.entries) {
            final value = entry.value;
            if (!_validId(entry.key) ||
                value is! Map<String, dynamic> ||
                value['project'] is! String ||
                value['files'] is! List ||
                (value['files'] as List).any((item) => item is! String) ||
                value['envFiles'] is! List ||
                (value['envFiles'] as List).any((item) => item is! String)) {
              throw const FormatException('Invalid Compose source');
            }
            composeSources[entry.key] = ComposeProjectInput(
              projectName: value['project'] as String,
              files: List<String>.from(value['files'] as List),
              envFiles: List<String>.from(value['envFiles'] as List),
            );
          }
        }
        if (data.containsKey('imageHistoryRevision')) {
          final revision = data.remove('imageHistoryRevision');
          if (revision is! int || revision < 0) {
            throw const FormatException('Invalid image history revision');
          }
          imageHistoryRevision = revision;
        }
        if (data.containsKey('retainedCleanup')) {
          final raw = data.remove('retainedCleanup');
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid retained cleanup records');
          }
          for (final entry in raw.entries) {
            final record = RetainedCleanupRecord.fromJson(entry.value);
            if (entry.key != '${record.planId}:${record.id}') {
              throw const FormatException(
                'Invalid retained cleanup record key',
              );
            }
            retainedCleanup[entry.key] = record;
          }
        }
        if (data.containsKey('cleanupPolicies')) {
          final raw = data.remove('cleanupPolicies');
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid directory cleanup policies');
          }
          for (final entry in raw.entries) {
            cleanupPolicies[entry.key] = _StoredCleanupPolicy.fromJson(
              entry.key,
              entry.value,
            );
          }
        }
        if (data.containsKey('directoryIdentities')) {
          final raw = data.remove('directoryIdentities');
          if (raw is! Map<String, dynamic> ||
              raw.values.any(
                (value) =>
                    value is! String || !_identityPattern.hasMatch(value),
              )) {
            throw const FormatException('Invalid directory identities');
          }
          directoryIdentities.addAll(raw.cast<String, String>());
        }
        final version = data['version'];
        if (version is! int ||
            (version < 1 || version > 6) ||
            data.length != version + 2 ||
            (version >= 2 && data['retained'] is! Map<String, dynamic>) ||
            data['entries'] is! Map<String, dynamic> ||
            data['intents'] is! Map<String, dynamic>) {
          throw const FormatException('Invalid registry version');
        }
        rawEntries = data['entries'] as Map<String, dynamic>;
        rawIntents = data['intents'] as Map<String, dynamic>;
        rawRetained = version >= 2
            ? data['retained'] as Map<String, dynamic>
            : {};
        if (version >= 3) {
          final raw = data['kubernetes'];
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid Kubernetes registry');
          }
          kubernetes = raw.map((targetId, namespaces) {
            if (targetId.isEmpty || namespaces is! Map<String, dynamic>) {
              throw const FormatException('Invalid Kubernetes target identity');
            }
            return MapEntry(
              targetId,
              namespaces.map((uid, path) {
                if (uid.isEmpty || path is! String || !path.startsWith('/')) {
                  throw const FormatException(
                    'Invalid Kubernetes namespace owner',
                  );
                }
                return MapEntry(uid, path);
              }),
            );
          });
        }
        if (version >= 4) {
          final raw = data['kubernetesTestRuns'];
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid Kubernetes test runs');
          }
          testRuns = raw.map((id, value) {
            final run = KubernetesTestRun.fromJson(id, value);
            if (kubernetes[run.targetId]?[run.namespaceUid] != run.workspace) {
              throw const FormatException(
                'Missing Kubernetes test namespace ownership',
              );
            }
            return MapEntry(id, run);
          });
        }
        if (version >= 5) {
          final raw = data['kubernetesJointTests'];
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid Kubernetes joint tests');
          }
          jointTests = raw.map(
            (name, group) =>
                MapEntry(name, JointTestGroup.fromJson(name, group)),
          );
        }
        if (version >= 6) {
          final raw = data['kubernetesPublicNamespaces'];
          if (raw is! Map<String, dynamic>) {
            throw const FormatException('Invalid Kubernetes public registry');
          }
          publicNamespaces = raw.map((targetId, namespaces) {
            if (targetId.isEmpty || namespaces is! Map<String, dynamic>) {
              throw const FormatException('Invalid Kubernetes target identity');
            }
            return MapEntry(
              targetId,
              namespaces.map((uid, name) {
                if (uid.isEmpty ||
                    name is! String ||
                    name.isEmpty ||
                    kubernetes[targetId]?.containsKey(uid) == true) {
                  throw const FormatException(
                    'Invalid Kubernetes public namespace',
                  );
                }
                return MapEntry(uid, name);
              }),
            );
          });
        }
      } else {
        rawEntries = data;
        rawIntents = {};
        rawRetained = {};
      }
      final entries = rawEntries.map((key, value) {
        if (!key.startsWith('/') ||
            value is! List ||
            value.any((item) => item is! String)) {
          throw const FormatException('Invalid registry entry');
        }
        return MapEntry(key, value.cast<String>().toList());
      });
      final intents = rawIntents.map((key, value) {
        final intent = CreationIntent.fromJson(value);
        if (key != intent.operationId) {
          throw const FormatException('Invalid intent key');
        }
        return MapEntry(key, intent);
      });
      final owners = <String, String>{};
      for (final entry in entries.entries) {
        for (final resource in entry.value) {
          final id = _resourceContainerId(resource);
          if (id != null) {
            final previous = owners[id];
            if (previous != null && previous != entry.key) {
              throw const FormatException('Conflicting container ownership');
            }
            owners[id] = entry.key;
          }
        }
      }
      for (final intent in intents.values) {
        if (intent.phase.index >= CreationPhase.registered.index &&
            owners[intent.containerId] != intent.directory) {
          throw const FormatException('Missing registered container');
        }
      }
      final intentIds = {
        for (final intent in intents.values) intent.containerId,
      };
      final retained = rawRetained.map((id, value) {
        if (!owners.containsKey(id) || intentIds.contains(id)) {
          throw const FormatException('Invalid retained container ownership');
        }
        return MapEntry(id, RetainedContainer.fromJson(id, value));
      });
      final parsed = _RegistryData(
        entries,
        intents,
        retained,
        kubernetes,
        testRuns,
        jointTests,
        publicNamespaces,
        directoryIdentities,
        cleanupPolicies,
        retainedCleanup,
        composeSources: composeSources,
        kubernetesServices: kubernetesServices,
        kubernetesNamespaceNames: kubernetesNamespaceNames,
        imageHistoryRevision: imageHistoryRevision,
      );
      if (stat != null && stat.type != FileSystemEntityType.notFound) {
        _cachedData = parsed.clone();
        _cachedModified = stat.modified;
        _cachedSize = stat.size;
      }
      return parsed;
    } on Object {
      _clearCache();
      rethrow;
    }
  }

  int _lockDepth = 0;
  final Set<String> _activeReclaims = <String>{};

  Future<String> _lockKey(String suffix) async =>
      '${await storage.parent.resolveSymbolicLinks()}/${storage.uri.pathSegments.last}$suffix';

  /// Non-blocking probe for in-process or cross-process/isolate lock ownership.
  /// Safe to call while holding `.lock` because it never waits on the target.
  Future<bool> _isLockBusy(String suffix) async {
    if (!await storage.parent.exists()) return false;
    final key = await _lockKey(suffix);
    if (_locks.containsKey(key)) return true;
    if (!Platform.isMacOS) return false;
    if (await FileSystemEntity.type(key, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    try {
      final fd = _MacFileLock.tryAcquire(key);
      if (fd < 0) return true;
      _MacFileLock.release(fd, key);
      return false;
    } on FileSystemException catch (error) {
      if (error.osError?.errorCode == 2) return false;
      rethrow;
    }
  }

  Future<T> _locked<T>(
    String suffix,
    Future<T> Function() action, {
    bool onlyIfIdle = false,
  }) async {
    await storage.parent.create(recursive: true);
    final key = await _lockKey(suffix);
    if (onlyIfIdle && _locks.containsKey(key)) throw _composeBusy();
    final previous = _locks[key] ?? Future<void>.value();
    final done = Completer<void>();
    _locks[key] = done.future;
    try {
      await previous;
      // Create without truncating; flock's open file description is separate.
      final file = await File(key).open(mode: FileMode.append);
      await file.close();
      // Non-blocking flock + async backoff avoids spawning an Isolate per lock
      // while remaining safe across isolates and processes.
      int fd;
      var delayMs = 10;
      while (true) {
        fd = _MacFileLock.tryAcquire(key, onlyIfIdle: onlyIfIdle);
        if (fd >= 0) break;
        await Future<void>.delayed(Duration(milliseconds: delayMs));
        if (delayMs < 50) {
          delayMs = min(50, delayMs + 10);
        }
      }
      _lockDepth++;
      try {
        return await action();
      } finally {
        _lockDepth--;
        _MacFileLock.release(fd, key);
      }
    } finally {
      done.complete();
      if (identical(_locks[key], done.future)) _locks.remove(key);
    }
  }

  // Flush before atomic replacement protects process-restart recovery from
  // partial JSON. This does not promise survival of OS crash or power loss:
  // the containing directory and its creation are not synchronously flushed.
  Future<void> _write(_RegistryData data) async {
    final temp = await storage.parent.createTemp('.directory-registry-');
    try {
      final file = File('${temp.path}/registry');
      await file.writeAsString(jsonEncode(data.toJson()), flush: true);
      await file.rename(storage.path);
      final stat = storage.statSync();
      if (stat.type != FileSystemEntityType.notFound) {
        _cachedData = data.clone();
        _cachedModified = stat.modified;
        _cachedSize = stat.size;
      }
    } finally {
      await temp.delete(recursive: true);
    }
  }

  Future<List<String>> query(String path) async {
    final identity = await canonicalPath(path);
    final data = await _read();
    final current = await directoryIdentity(identity);
    return List.unmodifiable(_activeResources(data, identity, current));
  }

  Iterable<String> _activeResources(
    _RegistryData data,
    String path,
    String? current,
  ) => (data.entries[path] ?? const <String>[]).where(
    (resource) => _matchesIdentity(data, _resourceKey(path, resource), current),
  );

  /// Historical records keep their original path even after replacement.
  Future<String> cleanupDirectoryStatus(String path, String? current) async {
    final data = await _read();
    final recorded = _directoryRegistrationKeys(
      data,
      path,
    ).map((key) => data.directoryIdentities[key]);
    if (current != null &&
        recorded.any((stamp) => stamp != null && stamp != current)) {
      return 'identityChanged';
    }
    if (current == null || recorded.any((stamp) => stamp == null)) {
      return 'identityUnverified';
    }
    return 'available';
  }

  static Iterable<String> _directoryRegistrationKeys(
    _RegistryData data,
    String path,
  ) => [
    if (data.directoryIdentities.containsKey(_imageHistoryKey(path)))
      _imageHistoryKey(path),
    for (final resource in data.entries[path] ?? const <String>[])
      _resourceKey(path, resource),
    for (final entry in data.kubernetes.entries)
      for (final namespace in entry.value.entries)
        if (namespace.value == path) _namespaceKey(entry.key, namespace.key),
    for (final intent in data.intents.values)
      if (intent.directory == path) _intentKey(intent.operationId),
  ];

  /// Protection applies to the recorded lifetime of each individual container.
  Future<Map<String, String>> containerRegistrationProtections(
    String path,
    String? current, {
    required bool missing,
  }) async {
    final data = await _read();
    return {
      for (final resource in data.entries[path] ?? const <String>[])
        ?_resourceContainerId(resource): ?_registrationProtection(
          data.directoryIdentities[_resourceKey(path, resource)],
          current,
          missing,
        ),
    };
  }

  Future<String?> kubernetesRegistrationProtection(
    String targetId,
    String uid,
    String? current, {
    required bool missing,
  }) async => _registrationProtection(
    (await _read()).directoryIdentities[_namespaceKey(targetId, uid)],
    current,
    missing,
  );

  static String? _registrationProtection(
    String? registered,
    String? current,
    bool missing,
  ) {
    if (missing) return 'directoryMissing';
    if (registered == null || current == null) {
      return 'directoryIdentityUnverified';
    }
    return registered == current ? null : 'directoryIdentityChanged';
  }

  Future<Set<String>> currentContainerIds(String path) async {
    final data = await _read();
    return _activeResources(
      data,
      path,
      await directoryIdentity(path),
    ).map(_resourceContainerId).whereType<String>().toSet();
  }

  Future<List<String>> registeredDirectories() async {
    return _registeredPaths(await _read()).toList()..sort();
  }

  Future<
    ({
      List<String> paths,
      List<CreationIntent> intents,
      List<RetainedCleanupRecord> cleanup,
      List<KubernetesTestRun> tests,
    })
  >
  startupInventoryRecords() async {
    final data = await _read();
    return (
      paths: _registeredPaths(data).toList()..sort(),
      intents: _pendingIntents(data).toList(),
      cleanup: data.retainedCleanup.values
          .where((row) => row.outcome.status.needsReadback)
          .toList(),
      tests: data.testRuns.values
          .where(
            (run) =>
                !run.rejected &&
                (!run.finished ||
                    (run.cleanup?.needsReadback ?? false) ||
                    run.retryPodCleanup.values.any(
                      (state) => state.needsReadback,
                    )),
          )
          .toList(),
    );
  }

  static Set<String> _registeredPaths(_RegistryData data) => {
    ...data.entries.keys,
    for (final key in data.directoryIdentities.keys)
      if (key.startsWith(_imageHistoryKeyPrefix))
        key.substring(_imageHistoryKeyPrefix.length),
    for (final namespaces in data.kubernetes.values) ...namespaces.values,
    for (final intent in data.intents.values) intent.directory,
  };

  Future<Map<String, List<String>>> kubernetesNamespaceRegistrations(
    String canonicalDirectory,
  ) async => {
    for (final target in (await _read()).kubernetes.entries)
      target.key: [
        for (final namespace in target.value.entries)
          if (namespace.value == canonicalDirectory) namespace.key,
      ],
  };

  /// Returns whether any workspace or public Kubernetes namespace is recorded.
  Future<bool> hasRegisteredKubernetesNamespaces() async {
    final data = await _read();
    return data.kubernetes.values.any((ns) => ns.isNotEmpty) ||
        data.publicNamespaces.values.any((ns) => ns.isNotEmpty);
  }

  /// Recorded ownership, including historical paths, indexed by full Docker ID.
  Future<Map<String, String>> containerOwners() async => {
    for (final entry in (await _read()).entries.entries)
      for (final resource in entry.value)
        ?_resourceContainerId(resource): entry.key,
  };

  /// Serializes managed writes to the native project on this endpoint.
  Future<T> withComposeProjectLock<T>(
    String projectName,
    action, {
    bool onlyIfIdle = false,
  }) =>
      _locked(_composeLockSuffix(projectName), action, onlyIfIdle: onlyIfIdle);

  static String _composeLockSuffix(String projectName) =>
      '.compose-${sha256.convert(utf8.encode(projectName))}.lock';

  Future<bool> composeProjectBusy(String projectName) async =>
      await storage.parent.exists() &&
      _locks.containsKey(await _lockKey(_composeLockSuffix(projectName)));

  /// Serializes workspace operations across creation and subsequent writes.
  Future<T> withKubernetesNamespaceLock<T>(
    String targetId,
    String namespace,
    Future<T> Function() action, {
    bool onlyIfIdle = false,
  }) {
    return _locked(
      _kubernetesLockSuffix(targetId, namespace),
      action,
      onlyIfIdle: onlyIfIdle,
    );
  }

  static String _kubernetesLockSuffix(String targetId, String namespace) {
    final key = sha256.convert(utf8.encode(jsonEncode([targetId, namespace])));
    return '.kubernetes-$key.lock';
  }

  Future<bool> kubernetesNamespaceBusy(
    String targetId,
    String namespace,
  ) async =>
      await storage.parent.exists() &&
      _locks.containsKey(
        await _lockKey(_kubernetesLockSuffix(targetId, namespace)),
      );

  Future<String?> kubernetesNamespaceOwner(String targetId, String uid) async {
    final data = await _read();
    final workspace = data.kubernetes[targetId]?[uid];
    if (workspace == null ||
        !_matchesIdentity(
          data,
          _namespaceKey(targetId, uid),
          await directoryIdentity(workspace),
        )) {
      return null;
    }
    return workspace;
  }

  Future<({String? workspace, String? publicName})>
  kubernetesNamespaceOwnership(String targetId, String uid) async {
    final data = await _read();
    return (
      workspace: data.kubernetes[targetId]?[uid],
      publicName: data.publicNamespaces[targetId]?[uid],
    );
  }

  Future<void> registerKubernetesPublicNamespace(
    String targetId,
    String uid,
    String name, {
    required Future<void> Function() verify,
  }) async {
    if (targetId.isEmpty || uid.isEmpty || name.isEmpty) {
      throw const GcmException(GcmErrorCode.conflict, 'Kubernetes 归属身份已变更。');
    }
    final alreadyRegistered = await _locked('.lock', () async {
      final data = await _read();
      if (data.kubernetes[targetId]?.containsKey(uid) == true) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '该 Kubernetes 命名空间已归属工作区。',
        );
      }
      final existing = data.publicNamespaces[targetId]?[uid];
      if (existing != null && existing != name) {
        throw const GcmException(
          GcmErrorCode.conflict,
          'Kubernetes 公共区命名空间身份已变更。',
        );
      }
      return existing == name;
    });
    await verify();
    if (alreadyRegistered) return;
    await _locked('.lock', () async {
      final data = await _read();
      if (data.kubernetes[targetId]?.containsKey(uid) == true) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '该 Kubernetes 命名空间已归属工作区。',
        );
      }
      final namespaces = data.publicNamespaces.putIfAbsent(targetId, () => {});
      final existing = namespaces[uid];
      if (existing != null && existing != name) {
        throw const GcmException(
          GcmErrorCode.conflict,
          'Kubernetes 公共区命名空间身份已变更。',
        );
      }
      if (existing == name) return;
      namespaces[uid] = name;
      _reclassifyPublicNamespaceMembers(
        data,
        targetId,
        uid,
        name,
        from: JointTestOwnership.unassociated,
        to: JointTestOwnership.public,
      );
      await _write(data);
    });
  }

  Future<void> unregisterKubernetesPublicNamespace(
    String targetId,
    String uid,
    String name,
  ) => _locked('.lock', () async {
    final data = await _read();
    final namespaces = data.publicNamespaces[targetId];
    if (namespaces == null || namespaces[uid] != name) {
      throw const GcmException(GcmErrorCode.conflict, '公共区登记与提供的命名空间身份不符。');
    }
    namespaces.remove(uid);
    if (namespaces.isEmpty) data.publicNamespaces.remove(targetId);
    _reclassifyPublicNamespaceMembers(
      data,
      targetId,
      uid,
      name,
      from: JointTestOwnership.public,
      to: JointTestOwnership.unassociated,
    );
    await _write(data);
  });

  static void _reclassifyPublicNamespaceMembers(
    _RegistryData data,
    String targetId,
    String uid,
    String namespace, {
    required JointTestOwnership from,
    required JointTestOwnership to,
  }) {
    for (final entry in data.jointTests.entries) {
      final group = entry.value;
      if (group.targetId != targetId) continue;
      bool matches(JointTestMember member) =>
          member.ownership == from &&
          member.namespace == namespace &&
          member.namespaceUid == uid;
      if (!group.members.any(matches)) continue;
      data.jointTests[entry.key] = JointTestGroup(group.name, targetId, [
        for (final member in group.members)
          matches(member) ? member.withOwnership(to) : member,
      ]);
    }
  }

  Future<List<String>> kubernetesJointTestGroups() async =>
      (await _read()).jointTests.keys.toList()..sort();

  Future<JointTestGroup?> kubernetesJointTestGroup(String name) async =>
      (await _read()).jointTests[name];

  Future<JointTestGroup> bindKubernetesJointTestMember(
    String name,
    String targetId,
    JointTestMember member,
  ) => _locked('.lock', () async {
    final data = await _read();
    final existing = data.jointTests[name];
    final group = existing == null
        ? JointTestGroup(name, targetId, [member])
        : existing.bind(targetId, member);
    if (!identical(group, existing)) {
      data.jointTests[name] = group;
      await _write(data);
    }
    return group;
  });

  Future<bool> removeJointTestMember({
    required String group,
    required String directory,
  }) => _locked('.lock', () async {
    final data = await _read();
    final existing = data.jointTests[group];
    if (existing == null) return false;
    final remaining = existing.members
        .where((member) => member.directory != directory)
        .toList(growable: false);
    if (remaining.length == existing.members.length) return false;
    if (remaining.isEmpty) {
      data.jointTests.remove(group);
    } else {
      data.jointTests[group] = JointTestGroup(
        existing.name,
        existing.targetId,
        remaining,
      );
    }
    await _write(data);
    return true;
  });

  Future<bool> deleteJointTestGroup(String group) => _locked('.lock', () async {
    final data = await _read();
    if (data.jointTests.remove(group) == null) return false;
    await _write(data);
    return true;
  });

  static bool _removeJointTestMembers(
    _RegistryData data,
    bool Function(JointTestGroup group, JointTestMember member) predicate,
  ) {
    var changed = false;
    for (final key in data.jointTests.keys.toList(growable: false)) {
      final group = data.jointTests[key]!;
      final remaining = group.members
          .where((member) => !predicate(group, member))
          .toList(growable: false);
      if (remaining.length == group.members.length) continue;
      changed = true;
      if (remaining.isEmpty) {
        data.jointTests.remove(key);
      } else {
        data.jointTests[key] = JointTestGroup(
          group.name,
          group.targetId,
          remaining,
        );
      }
    }
    return changed;
  }

  Future<bool> unregisterStaleKubernetesNamespace(
    String directory, {
    String? targetId,
    String? namespaceUid,
  }) async {
    final target = await resolveExistingOrMissingPath(directory);
    return _locked('.lock', () async {
      final data = await _read();
      final removedNamespaces = <(String, String)>{};
      for (final entry in data.kubernetes.entries) {
        if (targetId != null && entry.key != targetId) continue;
        for (final ns in entry.value.entries) {
          if (ns.value == target &&
              (namespaceUid == null || ns.key == namespaceUid)) {
            removedNamespaces.add((entry.key, ns.key));
          }
        }
      }
      if (removedNamespaces.isEmpty) return false;
      final runIds = <String>[];
      for (final entry in data.testRuns.entries) {
        final run = entry.value;
        if (!removedNamespaces.contains((run.targetId, run.namespaceUid))) {
          continue;
        }
        if (run.isActive) {
          throw const GcmException(
            GcmErrorCode.conflict,
            '该 Kubernetes 命名空间仍有活跃的测试轮次，请先完成、取消或放弃后再注销。',
          );
        }
        runIds.add(entry.key);
      }
      final emptyTargets = <String>[];
      for (final (nsTargetId, uid) in removedNamespaces) {
        final namespaces = data.kubernetes[nsTargetId];
        if (namespaces != null) {
          namespaces.remove(uid);
          if (namespaces.isEmpty) emptyTargets.add(nsTargetId);
        }
        final names = data.kubernetesNamespaceNames[nsTargetId];
        if (names != null) {
          names.remove(uid);
          if (names.isEmpty) data.kubernetesNamespaceNames.remove(nsTargetId);
        }
        data.directoryIdentities.remove(_namespaceKey(nsTargetId, uid));
      }
      for (final emptyTarget in emptyTargets) {
        data.kubernetes.remove(emptyTarget);
      }
      for (final runId in runIds) {
        data.testRuns.remove(runId);
      }
      data.kubernetesServices.removeWhere(
        (service) => removedNamespaces.contains((
          service.targetId,
          service.namespaceUid,
        )),
      );
      _removeJointTestMembers(
        data,
        (group, member) =>
            member.namespaceUid != null &&
            removedNamespaces.contains((group.targetId, member.namespaceUid!)),
      );
      await _write(data);
      return true;
    });
  }

  /// Removes all metadata registrations associated with [path] from this
  /// registry. Never touches files on disk or Docker/Kubernetes objects.
  ///
  /// Accepts missing directory paths so stale registrations can be cleaned up.
  /// Set [forceUnverifiedLegacy] to clear incomplete legacy `v1.1.9` creation
  /// intents that lack a persisted `directoryIdentities` entry and cannot be
  /// advanced; verified incomplete intents remain blocked.
  /// Returns `true` when at least one record was removed, `false` otherwise.
  Future<bool> unregisterDirectory(
    String path, {
    bool forceUnverifiedLegacy = false,
  }) async {
    final target = await resolveExistingOrMissingPath(path);
    return _locked('.lock', () async {
      if (_activeReclaims.any((key) => key.startsWith('$target\x00'))) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '管理目录正在执行回收操作，请等待完成后再移除登记。',
        );
      }
      if (await _isLockBusy(_kubernetesWorkspaceLockSuffix(target))) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '管理目录仍有 Kubernetes 工作区操作在执行，请等待完成后再移除登记。',
        );
      }
      final data = await _read();
      final incompleteIntents = data.intents.values
          .where(
            (intent) =>
                intent.directory == target &&
                intent.phase != CreationPhase.completed,
          )
          .toList(growable: false);
      final hasVerifiedIncomplete = incompleteIntents.any(
        (intent) =>
            data.directoryIdentities[_intentKey(intent.operationId)] != null,
      );
      if (hasVerifiedIncomplete ||
          (!forceUnverifiedLegacy && incompleteIntents.isNotEmpty)) {
        throw GcmException(
          GcmErrorCode.conflict,
          '管理目录仍有未完成的创建意图，请等待完成或恢复后再移除登记。',
          hint: !hasVerifiedIncomplete && incompleteIntents.isNotEmpty
              ? '未完成意图缺少目录身份记录，若确认来自旧版迁移，可传 forceUnverifiedLegacy: true 清除。'
              : null,
        );
      }
      final removedNamespaces = <(String, String)>{
        for (final entry in data.kubernetes.entries)
          for (final ns in entry.value.entries)
            if (ns.value == target) (entry.key, ns.key),
      };
      final matchingRuns = data.testRuns.entries
          .where(
            (entry) =>
                entry.value.workspace == target ||
                removedNamespaces.contains((
                  entry.value.targetId,
                  entry.value.namespaceUid,
                )),
          )
          .toList(growable: false);
      final matchingCleanup = data.retainedCleanup.entries
          .where((entry) => entry.value.path == target)
          .toList(growable: false);
      final namespaceLocks = <(String, String)>{
        for (final (nsTargetId, uid) in removedNamespaces) ...[
          (nsTargetId, uid),
          if (data.kubernetesNamespaceNames[nsTargetId]?[uid] case final name?)
            (nsTargetId, name),
        ],
        for (final entry in matchingRuns)
          (entry.value.targetId, entry.value.namespace),
        for (final group in data.jointTests.values)
          for (final member in group.members)
            if (member.directory == target ||
                (member.namespaceUid != null &&
                    removedNamespaces.contains((
                      group.targetId,
                      member.namespaceUid!,
                    ))))
              (group.targetId, member.namespace),
        for (final entry in matchingCleanup)
          if (entry.value.kubernetesTarget
              case {
                'targetId': final String nsTargetId,
                'namespace': final String namespace,
              }
              when nsTargetId.isNotEmpty && namespace.isNotEmpty)
            (nsTargetId, namespace),
      };
      for (final (nsTargetId, namespace) in namespaceLocks) {
        if (await _isLockBusy(_kubernetesLockSuffix(nsTargetId, namespace))) {
          throw const GcmException(
            GcmErrorCode.conflict,
            '管理目录仍有 Kubernetes 命名空间操作在执行，请等待完成后再移除登记。',
          );
        }
      }
      final composeProjects = <String>{
        for (final resource in data.entries[target] ?? const <String>[])
          if (_composeSourceId(resource) case final sourceId?)
            if (data.composeSources[sourceId]?.projectName case final project?
                when project.isNotEmpty)
              project,
        for (final entry in matchingCleanup)
          for (final volume
              in entry.value.workspaceVolumes ?? const <Map<String, Object?>>[])
            if (volume['composeProject'] case final String project
                when project.isNotEmpty)
              project,
      };
      for (final project in composeProjects) {
        if (await _isLockBusy(_composeLockSuffix(project))) {
          throw const GcmException(
            GcmErrorCode.conflict,
            '管理目录仍有 Compose 项目操作在执行，请等待完成后再移除登记。',
          );
        }
      }
      if (matchingRuns.any((entry) => entry.value.isActive)) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '管理目录仍有活跃的 Kubernetes 测试轮次，请先完成、取消或放弃后再移除登记。',
        );
      }
      if (matchingCleanup.any(
        (entry) => entry.value.outcome.status.needsReadback,
      )) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '管理目录仍有待确认的回收记录，请等待确认后再移除登记。',
        );
      }
      var removed = false;
      final removedResources = data.entries.remove(target);
      if (removedResources != null) {
        removed = true;
        for (final resource in removedResources) {
          data.directoryIdentities.remove(_resourceKey(target, resource));
          final containerId = _resourceContainerId(resource);
          if (containerId != null) {
            data.retained.remove(containerId);
          }
          final sourceId = _composeSourceId(resource);
          if (sourceId != null) {
            data.composeSources.remove(sourceId);
          }
        }
      }
      if (data.directoryIdentities.remove(_imageHistoryKey(target)) != null) {
        removed = true;
      }
      if (data.cleanupPolicies.remove(target) != null) {
        removed = true;
      }
      final intentIds = data.intents.entries
          .where((entry) => entry.value.directory == target)
          .map((entry) => entry.key)
          .toList(growable: false);
      for (final operationId in intentIds) {
        data.intents.remove(operationId);
        data.directoryIdentities.remove(_intentKey(operationId));
        removed = true;
      }
      final emptyTargets = <String>[];
      for (final (nsTargetId, uid) in removedNamespaces) {
        final namespaces = data.kubernetes[nsTargetId];
        if (namespaces != null) {
          namespaces.remove(uid);
          removed = true;
          if (namespaces.isEmpty) emptyTargets.add(nsTargetId);
        }
        final names = data.kubernetesNamespaceNames[nsTargetId];
        if (names != null) {
          names.remove(uid);
          if (names.isEmpty) data.kubernetesNamespaceNames.remove(nsTargetId);
        }
        data.directoryIdentities.remove(_namespaceKey(nsTargetId, uid));
      }
      for (final emptyTarget in emptyTargets) {
        data.kubernetes.remove(emptyTarget);
      }
      for (final entry in matchingRuns) {
        data.testRuns.remove(entry.key);
        removed = true;
      }
      if (removedNamespaces.isNotEmpty) {
        final beforeServices = data.kubernetesServices.length;
        data.kubernetesServices.removeWhere(
          (service) => removedNamespaces.contains((
            service.targetId,
            service.namespaceUid,
          )),
        );
        if (data.kubernetesServices.length != beforeServices) {
          removed = true;
        }
      }
      for (final entry in matchingCleanup) {
        data.retainedCleanup.remove(entry.key);
        removed = true;
      }
      if (_removeJointTestMembers(
        data,
        (group, member) =>
            member.directory == target ||
            (member.namespaceUid != null &&
                removedNamespaces.contains((
                  group.targetId,
                  member.namespaceUid!,
                ))),
      )) {
        removed = true;
      }
      if (!removed) return false;
      await _write(data);
      return true;
    });
  }

  static String _kubernetesWorkspaceLockSuffix(String workspace) =>
      '.kubernetes-test-${sha256.convert(utf8.encode(workspace))}.lock';

  Future<T> withKubernetesWorkspaceLock<T>(
    String workspace,
    Future<T> Function() action,
  ) => _locked(_kubernetesWorkspaceLockSuffix(workspace), action);

  Future<List<KubernetesTestRun>> kubernetesTestRuns(
    String workspace, {
    bool includeHistory = false,
  }) async {
    final data = await _read();
    final current = includeHistory ? null : await directoryIdentity(workspace);
    return data.testRuns.values
        .where(
          (run) =>
              run.workspace == workspace &&
              (includeHistory ||
                  _matchesIdentity(
                    data,
                    _namespaceKey(run.targetId, run.namespaceUid),
                    current,
                  )),
        )
        .toList()
        .reversed
        .toList();
  }

  Future<void> reserveKubernetesTestRun(KubernetesTestRun run) =>
      _locked('.lock', () async {
        final data = await _read();
        if (data.kubernetes[run.targetId]?[run.namespaceUid] != run.workspace ||
            !_matchesIdentity(
              data,
              _namespaceKey(run.targetId, run.namespaceUid),
              await directoryIdentity(run.workspace),
            ) ||
            data.testRuns.containsKey(run.id)) {
          throw const GcmException(
            GcmErrorCode.conflict,
            'Kubernetes 测试轮次归属已变更。',
          );
        }
        data.testRuns[run.id] = run;
        await _write(data);
      });

  Future<KubernetesTestRun> recordKubernetesTestSubmission(
    String id, {
    String? uid,
    bool rejected = false,
    bool finished = false,
    bool executed = false,
    String? startupFailure,
    Map<String, String>? podUids,
    KubernetesTestCleanup? cleanup,
    KubernetesTestCancellation? cancellation,
    String? finalPodUid,
    Map<String, KubernetesTestCleanup> retryPodCleanup = const {},
  }) => _locked('.lock', () async {
    final data = await _read();
    final run = data.testRuns[id]!;
    if ((run.jobUid != null && uid != null && run.jobUid != uid) ||
        (run.startupFailure != null && executed) ||
        (startupFailure != null && run.executed) ||
        (rejected && run.jobUid != null) ||
        (run.rejected && uid != null) ||
        (run.finalPodUid != null &&
            finalPodUid != null &&
            run.finalPodUid != finalPodUid)) {
      throw const GcmException(
        GcmErrorCode.conflict,
        'Kubernetes 测试 Job 身份已变更。',
      );
    }
    if ((uid == null || run.jobUid == uid) &&
        (!rejected || run.rejected) &&
        (!finished || run.finished) &&
        (!executed || run.executed) &&
        (startupFailure == null || run.startupFailure != null) &&
        (podUids == null || run.podUids != null) &&
        (finalPodUid == null || finalPodUid == run.finalPodUid) &&
        retryPodCleanup.entries.every(
          (entry) => run.retryPodCleanup[entry.key] == entry.value,
        ) &&
        (cleanup == null || cleanup == run.cleanup) &&
        (cancellation == null || cancellation == run.cancellation)) {
      return run;
    }
    final updated = run.recordSubmission(
      uid: run.jobUid ?? uid,
      rejected: run.rejected || rejected,
      finished: run.finished || finished,
      executed: executed,
      startupFailure: startupFailure,
      podUids: podUids,
      cleanup: cleanup,
      cancellation: cancellation,
      finalPodUid: finalPodUid,
      retryPodCleanup: retryPodCleanup,
    );
    data.testRuns[id] = updated;
    _pruneGoneTestRuns(data, updated.workspace);
    await _write(data);
    return updated;
  });

  static void _pruneGoneTestRuns(_RegistryData data, String workspace) {
    final goneKeys = <String>[];
    for (final entry in data.testRuns.entries) {
      if (entry.value.workspace == workspace &&
          entry.value.cleanup == KubernetesTestCleanup.gone) {
        goneKeys.add(entry.key);
      }
    }
    final excess = goneKeys.length - 50;
    if (excess > 0) {
      for (var i = 0; i < excess; i++) {
        data.testRuns.remove(goneKeys[i]);
      }
    }
  }

  Future<void> registerKubernetesNamespace(
    String directory,
    String targetId,
    String uid, {
    String? name,
  }) async {
    final identity = await canonicalPath(directory);
    if (identity != directory || targetId.isEmpty || uid.isEmpty) {
      throw const GcmException(GcmErrorCode.conflict, 'Kubernetes 归属身份已变更。');
    }
    await _locked('.lock', () async {
      final data = await _read();
      if (data.publicNamespaces[targetId]?.containsKey(uid) == true) {
        throw const GcmException(GcmErrorCode.conflict, '公共区命名空间不可登记为工作区。');
      }
      final namespaces = data.kubernetes.putIfAbsent(targetId, () => {});
      final existing = namespaces[uid];
      final key = _namespaceKey(targetId, uid);
      final current = await directoryIdentity(identity);
      if (current == null ||
          (existing != null &&
              (existing != identity ||
                  !_matchesIdentity(data, key, current)))) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '该 Kubernetes 命名空间已归属其他工作区。',
        );
      }
      if (existing == identity && name == null) return;
      if (existing == null) {
        await _recordCleanupRegistration(data, identity, current);
      }
      namespaces[uid] = identity;
      data.directoryIdentities[key] = current;
      var changed = existing == null;
      if (name != null) {
        if (name.isNotEmpty) {
          final names = data.kubernetesNamespaceNames.putIfAbsent(
            targetId,
            () => {},
          );
          if (names[uid] != name) {
            names[uid] = name;
            changed = true;
          }
        }
        // Pin pending memberships in the same transaction as ownership.
        // Status queries cannot adopt namespaces by name.
        for (final entry in data.jointTests.entries) {
          final group = entry.value;
          if (group.targetId != targetId) continue;
          bool pending(JointTestMember member) =>
              member.directory == identity &&
              member.namespace == name &&
              member.namespaceUid == null;
          if (!group.members.any(pending)) continue;
          data.jointTests[entry.key] = JointTestGroup(group.name, targetId, [
            for (final member in group.members)
              pending(member) ? member.pinNamespace(uid) : member,
          ]);
          changed = true;
        }
      }
      if (changed) await _write(data);
    });
  }

  Future<List<KubernetesServiceOwnership>> kubernetesServiceOwnerships(
    String directory,
  ) async {
    final data = await _read();
    final canonical = await canonicalPath(directory);
    final current = await directoryIdentity(canonical);
    return List.unmodifiable(
      data.kubernetesServices.where(
        (record) =>
            data.kubernetes[record.targetId]?[record.namespaceUid] ==
                canonical &&
            _matchesIdentity(
              data,
              _namespaceKey(record.targetId, record.namespaceUid),
              current,
            ),
      ),
    );
  }

  Future<void> registerKubernetesServiceOwnership(
    String directory,
    KubernetesServiceOwnership record,
  ) async {
    KubernetesServiceOwnership.fromJson(record.toJson());
    await _locked('.lock', () async {
      final data = await _read();
      final current = await directoryIdentity(directory);
      if (data.kubernetes[record.targetId]?[record.namespaceUid] != directory ||
          !_matchesIdentity(
            data,
            _namespaceKey(record.targetId, record.namespaceUid),
            current,
          )) {
        throw const GcmException(GcmErrorCode.conflict, 'Kubernetes 归属身份已变更。');
      }
      final matches = data.kubernetesServices.where(
        (v) =>
            v.targetId == record.targetId &&
            v.namespaceUid == record.namespaceUid &&
            v.kind == record.kind &&
            v.name == record.name &&
            v.uid == record.uid,
      );
      if (matches.isNotEmpty) {
        return;
      }
      data.kubernetesServices.add(record);
      await _write(data);
    });
  }

  /// Registers a full Docker container ID using the ownership-aware encoding.
  Future<void> registerContainer(String path, String containerId) {
    return registerContainers(path, [containerId]);
  }

  /// Commits directory ownership and explicit one-off retention together.
  Future<void> registerRetainedContainer(
    String path,
    String id,
    String name, {
    String? expectedDirectoryIdentity,
  }) async {
    if (!_validId(id) || !_taskNamePattern.hasMatch(name)) {
      throw ArgumentError('Invalid retained Compose container identity');
    }
    final directory = await canonicalPath(path);
    await _locked('.lock', () async {
      final data = await _read();
      final existing = data.retained[id];
      if ((existing != null && existing.name != name) ||
          data.intents.values.any((intent) => intent.containerId == id)) {
        throw StateError('Container already has a different registration');
      }
      final stamp = await _requireIdentity(
        directory,
        expectedDirectoryIdentity,
      );
      await _register(data, directory, 'container:$id', stamp);
      data.retained.putIfAbsent(
        id,
        () => RetainedContainer(id: id, name: name),
      );
      await _write(data);
    });
  }

  Future<List<RetainedContainer>> retainedContainers(String path) async {
    final directory = await canonicalPath(path);
    final data = await _read();
    final current = await directoryIdentity(directory);
    return [
      for (final id in _activeResources(
        data,
        directory,
        current,
      ).map(_resourceContainerId).toSet())
        ?data.retained[id],
    ];
  }

  Future<List<RetainedContainer>> retainedContainerRegistrations(
    String canonicalDirectory,
  ) async {
    final data = await _read();
    return [
      for (final id
          in (data.entries[canonicalDirectory] ?? [])
              .map(_resourceContainerId)
              .toSet())
        ?data.retained[id],
    ];
  }

  /// IDs written by earlier versions without explicit one-off metadata.
  Future<List<String>> unclassifiedContainers(String path) async {
    final directory = await canonicalPath(path);
    final data = await _read();
    final current = await directoryIdentity(directory);
    final claimed = {
      ...data.retained.keys,
      for (final intent in data.intents.values) intent.containerId,
    };
    return [
      for (final id in _activeResources(
        data,
        directory,
        current,
      ).map(_resourceContainerId).toSet())
        if (id != null && !claimed.contains(id)) id,
    ];
  }

  Future<RetainedContainer?> updateRetainedContainer(
    String path,
    String id,
    Future<RetainedContainer> Function(
      RetainedContainer,
      Map<String, RetainedContainer>,
    )
    update,
  ) async {
    final directory = await canonicalPath(path);
    return _locked('.lock', () async {
      final data = await _read();
      final current = await directoryIdentity(directory);
      final owned = _activeResources(
        data,
        directory,
        current,
      ).map(_resourceContainerId).toSet();
      final row = data.retained[id];
      if (!owned.contains(id) || row == null) return null;
      final updated = await update(row, {
        for (final id in owned.whereType<String>()) id: ?data.retained[id],
      });
      data.retained[id] = updated;
      await _write(data);
      return updated;
    });
  }

  Future<List<RetainedCleanupRecord>> retainedCleanupRecords([
    String? path,
  ]) async {
    final data = await _read();
    return [
      for (final row in data.retainedCleanup.values)
        if (path == null || row.path == path) row,
    ];
  }

  /// Settle only the original operation after confirming its native ID is gone.
  Future<bool> confirmRetainedCleanupAbsent(
    RetainedCleanupRecord original,
    Future<bool> Function() verifyAbsence,
  ) async {
    final identity = original.directoryIdentity;
    if (identity == null) return false;
    final key = '${original.planId}:${original.id}';
    final resource = _cleanupRegistration(original.id, original.workspaceKind);
    final resourceKey = resource == null
        ? null
        : _resourceKey(original.path, resource);

    bool matchesRecord(_RegistryData data) {
      final record = data.retainedCleanup[key];
      final resources = data.entries[original.path];
      return record != null &&
          record.outcome.status.needsReadback &&
          record.path == original.path &&
          record.reference == original.reference &&
          record.workspaceKind == original.workspaceKind &&
          jsonEncode(record.kubernetesTarget) ==
              jsonEncode(original.kubernetesTarget) &&
          record.directoryIdentity == identity &&
          record.engineId == original.engineId &&
          jsonEncode(record.volumeTarget) ==
              jsonEncode(original.volumeTarget) &&
          (resourceKey == null ||
              data.directoryIdentities[resourceKey] == identity) &&
          (original.workspaceKind != null ||
              data.retained[original.id]?.name == original.reference) &&
          (resource == null || _hasCleanupRegistration(resources, resource));
    }

    final validBefore = await _locked('.lock', () async {
      final data = await _read();
      return matchesRecord(data) &&
          await directoryIdentity(original.path) == identity;
    });
    if (!validBefore || !await verifyAbsence()) return false;

    return _locked('.lock', () async {
      final data = await _read();
      if (!matchesRecord(data) ||
          await directoryIdentity(original.path) != identity) {
        return false;
      }
      final record = data.retainedCleanup[key]!;
      _removeCleanupRegistration(
        data,
        original.path,
        original.id,
        original.workspaceKind,
      );
      data.retainedCleanup[key] = RetainedCleanupRecord(
        planId: record.planId,
        path: record.path,
        id: record.id,
        reference: record.reference,
        source: record.source,
        time: record.time,
        directoryIdentity: identity,
        engineId: record.engineId,
        workspaceKind: record.workspaceKind,
        kubernetesTarget: record.kubernetesTarget,
        workspaceVolumes: record.workspaceVolumes,
        volumeTarget: record.volumeTarget,
        outcome: (
          status: RetainedCleanupStatus.alreadyAbsent,
          reason: 'absenceVerified',
        ),
      );
      await _write(data);
      return true;
    });
  }

  /// Journals the submission under the same lock that protects registration.
  Future<Map<String, CreationIntent>> workspaceCreationIntents(
    String path,
  ) async => {
    for (final intent in (await _read()).intents.values)
      if (intent.directory == path && intent.phase == CreationPhase.completed)
        if (intent.containerId case final String id) id: intent,
  };

  Future<RetainedCleanupOutcome> reclaimRetainedContainer(
    String path,
    String id, {
    required String planId,
    required String reference,
    required RetainedCleanupSource source,
    required DateTime time,
    required String expectedDirectoryIdentity,
    String? originalPlanId,
    DirectoryCleanupPolicy? batchPolicy,
    String? workspaceKind,
    DirectoryCleanupPolicy? workspaceAuthorization,
    Map<String, Object?>? kubernetesTarget,
    Map<String, Object?>? volumeTarget,
    required Future<RetainedCleanupOutcome> Function(
      RetainedContainer?,
      Iterable<RetainedContainer>,
      Future<void> Function({
        String? engineId,
        List<Map<String, Object?>>? workspaceVolumes,
      }),
    )
    reclaim,
  }) async {
    final activeKey = '$path\x00$id';
    while (_activeReclaims.contains(activeKey)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    _activeReclaims.add(activeKey);
    try {
      final key = '$planId:$id';
      final resource = _cleanupRegistration(id, workspaceKind);
      final resourceKey = resource == null
          ? null
          : _resourceKey(path, resource);
      String? submittedEngineId;
      List<Map<String, Object?>>? observedVolumes;

      Future<void> recordInData(
        _RegistryData data,
        RetainedCleanupOutcome outcome,
      ) {
        data.retainedCleanup[key] = RetainedCleanupRecord(
          planId: planId,
          path: path,
          id: id,
          reference: reference,
          source: source,
          time: time,
          outcome: outcome,
          directoryIdentity: expectedDirectoryIdentity,
          engineId: submittedEngineId,
          workspaceKind: workspaceKind,
          kubernetesTarget: kubernetesTarget,
          volumeTarget: volumeTarget,
          workspaceVolumes: observedVolumes,
        );
        return _write(data);
      }

      final precheck = await _locked('.lock', () async {
        final data = await _read();
        Future<
          ({
            RetainedCleanupOutcome? skip,
            RetainedContainer? row,
            List<RetainedContainer> retained,
          })
        >
        skip(String reason) async {
          final outcome = (
            status: RetainedCleanupStatus.skipped,
            reason: reason,
          );
          await recordInData(data, outcome);
          return (
            skip: outcome,
            row: null,
            retained: const <RetainedContainer>[],
          );
        }

        if ((resourceKey != null &&
                data.directoryIdentities[resourceKey] !=
                    expectedDirectoryIdentity) ||
            await directoryIdentity(path) != expectedDirectoryIdentity) {
          return skip('ownerChanged');
        }
        if (workspaceAuthorization != null &&
            !workspaceAuthorization.sameWorkspaceAuthorization(
              await _effectivePolicy(data, path, expectedDirectoryIdentity),
            )) {
          return skip('workspacePolicyChanged');
        }
        if (batchPolicy != null) {
          final current = await _effectivePolicy(
            data,
            path,
            expectedDirectoryIdentity,
          );
          if (batchPolicy.directoryIdentity != current.directoryIdentity ||
              batchPolicy.imageHistoryGlobalRevision !=
                  current.imageHistoryGlobalRevision ||
              batchPolicy.imageHistoryRevision !=
                  current.imageHistoryRevision) {
            return skip('historyPolicyChanged');
          }
        }
        if (volumeTarget != null &&
            (await _effectivePolicy(
              data,
              path,
              expectedDirectoryIdentity,
            )).longTermRetention) {
          return skip('longTermRetention');
        }
        if (originalPlanId != null) {
          final latest = data.retainedCleanup.values
              .where((record) => record.id == id)
              .lastOrNull;
          if (latest?.planId != originalPlanId ||
              latest?.path != path ||
              latest?.directoryIdentity != expectedDirectoryIdentity ||
              latest?.outcome.status != RetainedCleanupStatus.failed) {
            return (
              skip: (
                status: RetainedCleanupStatus.skipped,
                reason: 'attemptChanged',
              ),
              row: null,
              retained: const <RetainedContainer>[],
            );
          }
        }
        if (data.retainedCleanup.values.any(
          (row) => row.id == id && row.outcome.status.needsReadback,
        )) {
          return skip('deletePending');
        }
        if (_pendingIntents(data).any((intent) => intent.directory == path)) {
          return skip('operationPending');
        }
        final resources = data.entries[path];
        final row = data.retained[id];
        if ((workspaceKind == null && row == null) ||
            (resource != null &&
                !_hasCleanupRegistration(resources, resource))) {
          return skip('recordChanged');
        }
        return (
          skip: null,
          row: row,
          retained: data.retained.values.toList(growable: false),
        );
      });

      if (precheck.skip != null) return precheck.skip!;

      RetainedCleanupOutcome outcome;
      try {
        outcome = await reclaim(precheck.row, precheck.retained, ({
          engineId,
          workspaceVolumes,
        }) async {
          await _locked('.lock', () async {
            final data = await _read();
            await _requireIdentity(path, expectedDirectoryIdentity);
            if (workspaceAuthorization != null &&
                !workspaceAuthorization.sameWorkspaceAuthorization(
                  await _effectivePolicy(data, path, expectedDirectoryIdentity),
                )) {
              throw const GcmException(
                GcmErrorCode.permissionDenied,
                '目录预授权已变化。',
              );
            }
            submittedEngineId = engineId;
            observedVolumes =
                workspaceVolumes != null && workspaceVolumes.isNotEmpty
                ? workspaceVolumes
                : null;
            await recordInData(data, (
              status: RetainedCleanupStatus.submitted,
              reason: kubernetesTarget == null ? 'eligible' : 'releasePrepared',
            ));
          });
        });
      } on Object catch (error) {
        final needsReadback = await _locked('.lock', () async {
          final data = await _read();
          return data.retainedCleanup[key]?.outcome.status.needsReadback ==
              true;
        });
        // The callback can throw after submission. The durable marker must
        // block a new delete until the original operation is checked.
        if (needsReadback) rethrow;
        outcome = (
          status: RetainedCleanupStatus.failed,
          reason: error is GcmException
              ? error.code.wireName
              : GcmErrorCode.internal.wireName,
        );
      }

      await _locked('.lock', () async {
        final data = await _read();
        if (outcome.status == RetainedCleanupStatus.deleted ||
            outcome.status == RetainedCleanupStatus.alreadyAbsent) {
          _removeCleanupRegistration(data, path, id, workspaceKind);
        }
        await recordInData(data, outcome);
      });
      return outcome;
    } finally {
      _activeReclaims.remove(activeKey);
    }
  }

  static String? _cleanupRegistration(String id, String? kind) =>
      switch (kind) {
        'image' => null,
        'kubernetes' => null,
        'volume' => null,
        'network' => 'compose-network:$id',
        _ => 'container:$id',
      };

  static bool _hasCleanupRegistration(
    List<String>? resources,
    String resource,
  ) =>
      resources?.any(
        (item) =>
            item == resource ||
            'container:${_resourceContainerId(item)}' == resource,
      ) ??
      false;

  static void _removeCleanupRegistration(
    _RegistryData data,
    String path,
    String id,
    String? kind,
  ) {
    final resource = _cleanupRegistration(id, kind);
    if (resource == null) return;
    final key = _resourceKey(path, resource);
    final identity = data.directoryIdentities.remove(key);
    data.entries[path]?.removeWhere(
      (item) => _hasCleanupRegistration([item], resource),
    );
    if (kind == 'network') return;
    data.retained.remove(id);
    if (data.composeSources.containsKey(id)) {
      final source = 'compose-source:$id';
      if (identity != null) {
        data.entries[path]!.add(source);
        data.directoryIdentities[_resourceKey(path, source)] = identity;
      }
    }
    final operation = data.intents.values
        .where((intent) => intent.containerId == id)
        .singleOrNull;
    if (operation != null) {
      data.intents.remove(operation.operationId);
      data.directoryIdentities.remove(_intentKey(operation.operationId));
    }
  }

  /// Records resources from a single Compose operation together.
  Future<void> registerContainers(
    String path,
    List<String> containerIds, {
    String? expectedDirectoryIdentity,
    Map<String, ComposeProjectInput> composeSources = const {},
    List<String> networkIds = const [],
    Map<String, String> volumes = const {},
  }) async {
    if ([...containerIds, ...networkIds].any((id) => !_validId(id))) {
      throw ArgumentError.value(containerIds, 'containerIds');
    }
    if (volumes.entries.any(
      (entry) =>
          !_validId(entry.key) ||
          !RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$').hasMatch(entry.value),
    )) {
      throw ArgumentError('Invalid Compose volume identity');
    }
    final identity = await canonicalPath(path);
    await _locked('.lock', () async {
      final data = await _read();
      final stamp = await _requireIdentity(identity, expectedDirectoryIdentity);
      for (final id in containerIds) {
        await _register(data, identity, 'container:$id', stamp);
        if (composeSources[id] case final source?) {
          data.composeSources[id] = source;
        }
      }
      for (final id in networkIds) {
        await _register(data, identity, 'compose-network:$id', stamp);
      }
      for (final entry in volumes.entries) {
        await _register(
          data,
          identity,
          'compose-volume:${entry.key}:${entry.value}',
          stamp,
        );
      }
      await _write(data);
    });
  }

  /// Original paths for Compose containers created during this directory lifetime.
  Future<Map<String, ComposeProjectInput>> composeSources(String path) async {
    final data = await _read();
    final stamp = await directoryIdentity(path);
    return {
      for (final resource in _activeResources(data, path, stamp))
        if (_composeSourceId(resource) case final String id)
          id: ?data.composeSources[id],
    };
  }

  static String? _composeSourceId(String resource) =>
      resource.startsWith('compose-source:')
      ? resource.substring(15)
      : _resourceContainerId(resource);

  /// Legacy opaque resources remain supported. Only `container:<full-id>`
  /// represents container ownership; other strings have no inferred type.
  Future<void> register(String path, String resource) async {
    if (resource.startsWith('compose-volume:')) {
      throw ArgumentError(
        'Compose volume registration requires creation evidence',
      );
    }
    final identity = await canonicalPath(path);
    await _locked('.lock', () async {
      final data = await _read();
      await _register(
        data,
        identity,
        resource,
        await _requireIdentity(identity),
      );
      await _write(data);
    });
  }

  Future<String> _requireIdentity(String path, [String? expected]) async {
    final current = await directoryIdentity(path);
    if (current == null || (expected != null && current != expected)) {
      throw const GcmException(GcmErrorCode.conflict, '管理目录身份已变更或无法核实。');
    }
    return current;
  }

  Future<void> _register(
    _RegistryData data,
    String identity,
    String resource,
    String current,
  ) async {
    final id = _resourceContainerId(resource);
    if (id != null ||
        resource.startsWith('compose-network:') ||
        resource.startsWith('compose-volume:')) {
      for (final entry in data.entries.entries) {
        if (entry.key != identity &&
            entry.value.any(
              (item) => id == null
                  ? item == resource
                  : _resourceContainerId(item) == id,
            )) {
          throw StateError('Resource already belongs to another directory');
        }
      }
    }
    await _recordCleanupRegistration(data, identity, current);
    final resources = data.entries.putIfAbsent(identity, () => <String>[]);
    final key = _resourceKey(identity, resource);
    if (id != null &&
        resources.any((item) => _resourceContainerId(item) == id)) {
      if (!_matchesIdentity(data, key, current)) {
        throw const GcmException(GcmErrorCode.conflict, '容器属于历史目录登记。');
      }
      return;
    }
    if (resources.contains(resource)) return;
    resources.add(resource);
    data.directoryIdentities[key] = current;
  }

  /// Call around a whole completion/recovery operation, including runtime checks.
  /// Do not nest this lock for the same operation ID.
  Future<T> withIntentLock<T>(String operationId, Future<T> Function() action) {
    if (!_operationPattern.hasMatch(operationId)) {
      throw ArgumentError.value(operationId, 'operationId');
    }
    return _locked('.intent-$operationId.lock', action);
  }

  /// Snapshot of unfinished operations, including those requiring inspection.
  /// Recovery must re-read each intent under [withIntentLock] before acting.
  Future<List<CreationIntent>> pendingIntents() async {
    final intents = _pendingIntents(await _read()).toList()
      ..sort((a, b) => a.operationId.compareTo(b.operationId));
    return List.unmodifiable(intents);
  }

  Iterable<CreationIntent> _pendingIntents(_RegistryData data) => data
      .intents
      .values
      .where((intent) => intent.phase != CreationPhase.completed);

  Future<CreationIntent?> readIntent(String operationId) async {
    if (!_operationPattern.hasMatch(operationId)) {
      throw ArgumentError.value(operationId, 'operationId');
    }
    return (await _read()).intents[operationId];
  }

  Future<CreationIntent> createIntent({
    required String operationId,
    required String directory,
    required String businessName,
    required String runtimeName,
    bool shouldStart = false,
  }) async {
    if (!_operationPattern.hasMatch(operationId) ||
        businessName.isEmpty ||
        runtimeName.isEmpty) {
      throw ArgumentError('Invalid creation intent');
    }
    final identity = await canonicalPath(directory);
    return _locked('.lock', () async {
      final data = await _read();
      final current = await directoryIdentity(identity);
      final key = _intentKey(operationId);
      if (current == null) {
        throw const GcmException(GcmErrorCode.conflict, '无法核实管理目录身份。');
      }
      final existing = data.intents[operationId];
      if (existing != null) {
        if (existing.directory != identity ||
            !_matchesIdentity(data, key, current) ||
            existing.businessName != businessName ||
            existing.runtimeName != runtimeName ||
            (existing.shouldStart != null &&
                existing.shouldStart != shouldStart)) {
          throw StateError('Operation ID already used');
        }
        return existing;
      }
      final intent = CreationIntent(
        operationId: operationId,
        directory: identity,
        businessName: businessName,
        runtimeName: runtimeName,
        phase: CreationPhase.prepared,
        shouldStart: shouldStart,
      );
      await _recordCleanupRegistration(data, identity, current);
      data.intents[operationId] = intent;
      data.directoryIdentities[key] = current;
      await _write(data);
      return intent;
    });
  }

  /// Records only the failed step. Successful advancement clears the failure.
  Future<CreationIntent> recordIntentFailure(
    String operationId,
    CreationFailureStage failureStage,
  ) async {
    if (!_operationPattern.hasMatch(operationId)) {
      throw ArgumentError.value(operationId, 'operationId');
    }
    return _locked('.lock', () async {
      final data = await _read();
      final old = data.intents[operationId];
      if (old == null ||
          !_failureAllowed(old.phase, old.shouldStart, failureStage)) {
        throw StateError('Invalid intent failure stage');
      }
      if (old.failureStage == failureStage) return old;
      final updated = CreationIntent(
        operationId: old.operationId,
        directory: old.directory,
        businessName: old.businessName,
        runtimeName: old.runtimeName,
        phase: old.phase,
        containerId: old.containerId,
        shouldStart: old.shouldStart,
        failureStage: failureStage,
      );
      data.intents[operationId] = updated;
      await _write(data);
      return updated;
    });
  }

  /// Advances monotonically; registration and ownership are committed together.
  Future<CreationIntent> advanceIntent(
    String operationId,
    CreationPhase phase, {
    String? containerId,
  }) async {
    if (!_operationPattern.hasMatch(operationId) ||
        phase == CreationPhase.prepared ||
        !_validId(containerId)) {
      throw ArgumentError('Invalid intent transition');
    }
    return _locked('.lock', () async {
      final data = await _read();
      final old = data.intents[operationId];
      if (old == null) throw StateError('Unknown creation intent');
      if (old.containerId != null && old.containerId != containerId) {
        throw StateError('Container ID cannot change');
      }
      if (phase == old.phase) return old;
      final valid = switch (old.phase) {
        CreationPhase.prepared => phase == CreationPhase.created,
        CreationPhase.created => phase == CreationPhase.registered,
        CreationPhase.registered =>
          old.shouldStart == true
              ? phase == CreationPhase.started
              : old.shouldStart == false && phase == CreationPhase.completed,
        CreationPhase.started => phase == CreationPhase.completed,
        CreationPhase.completed => false,
      };
      if (!valid) throw StateError('Invalid intent transition');
      if (phase == CreationPhase.registered) {
        final expected = data.directoryIdentities[_intentKey(operationId)];
        if (expected == null) {
          throw const GcmException(GcmErrorCode.conflict, '创建记录的目录身份未核实。');
        }
        final stamp = await _requireIdentity(old.directory, expected);
        await _register(data, old.directory, 'container:$containerId', stamp);
      }
      final updated = CreationIntent(
        operationId: old.operationId,
        directory: old.directory,
        businessName: old.businessName,
        runtimeName: old.runtimeName,
        phase: phase,
        containerId: containerId,
        shouldStart: old.shouldStart,
      );
      data.intents[operationId] = updated;
      await _write(data);
      return updated;
    });
  }
}
