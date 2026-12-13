import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'directory_registry.dart';
import 'errors.dart';
import 'image_models.dart' show isFullImageId, splitImageReference;
import 'image_service.dart' show ImageDeletionBlocked;
import 'kubernetes_joint_test.dart';
import 'kubernetes_project_config.dart';
import 'kubernetes_test_run.dart';
import 'project_cleanup.dart'
    show CleanupPreviewMode, ReadImageHistoryReplacement, WorkspacePowerAction;
import 'project_service.dart';
import 'workspace_drain.dart';
export 'kubernetes_joint_test.dart';
export 'kubernetes_test_run.dart' show KubernetesTestCleanup;

part 'kubernetes_workspace_tests.dart';
part 'kubernetes_test_retention.dart';
part 'kubernetes_test_cancellation.dart';
part 'kubernetes_joint_tests.dart';
part 'kubernetes_cleanup_preview.dart';
part 'kubernetes_image_references.dart';
part 'kubernetes_preview_rollout.dart';
part 'kubernetes_workspace_release.dart';
part 'kubernetes_deep_cleanup.dart';
part 'kubernetes_workspace_pause.dart';

enum KubernetesOwnershipKind { workspace, system, public, unassociated }

class KubernetesOwnership {
  const KubernetesOwnership.workspace(String path)
    : kind = KubernetesOwnershipKind.workspace,
      workspacePath = path;
  const KubernetesOwnership.public()
    : kind = KubernetesOwnershipKind.public,
      workspacePath = null;
  const KubernetesOwnership._(this.kind) : workspacePath = null;

  final KubernetesOwnershipKind kind;
  final String? workspacePath;
}

/// GCM ownership records use Kubernetes identities, independent of the context
/// name and unrelated to Docker or Compose directory registrations.
typedef KubernetesOwnershipLookup = Future<KubernetesOwnership?> Function(
  String targetId,
  String namespaceUid,
);

class KubernetesTarget {
  const KubernetesTarget({
    required this.context,
    required this.server,
    required this.id,
  });

  final String context;
  final Uri server;

  /// UID of the verified cluster’s kube-system namespace.
  final String id;

  Map<String, Object?> toWire() => {
    'context': context,
    'server': server.toString(),
    'id': id,
  };
}

abstract interface class KubernetesReadSession {
  KubernetesTarget get target;
  Future<Map<String, dynamic>> get(String path);
  void close();
}

abstract interface class KubernetesWriteSession
    implements KubernetesReadSession {
  String get defaultNamespace;
  Future<Map<String, dynamic>> post(String path, Map<String, dynamic> body);
  Future<Map<String, dynamic>> apply(String path, Map<String, dynamic> body);
}

abstract interface class KubernetesLogSession implements KubernetesReadSession {
  Future<String> readLog(String path);
}

abstract interface class KubernetesPreviewSession
    implements KubernetesReadSession {
  Future<Map<String, dynamic>> patchPreviewDeployment(
    String path,
    Map<String, dynamic> body,
  );
}

abstract interface class KubernetesTestDeleteSession
    implements KubernetesReadSession {
  Future<void> deleteTestObject(
    String path,
    String uid,
    String? resourceVersion,
  );
}

abstract interface class KubernetesTestStopSession
    implements KubernetesTestDeleteSession {
  Future<void> suspendTestJob(
    String path,
    String uid,
    String resourceVersion,
    String runId,
  );
}

abstract interface class KubernetesReleaseDeleteSession
    implements KubernetesReadSession {
  Future<void> deleteReleaseObject(
    String path,
    String uid,
    String resourceVersion,
  );
}

class KubernetesNamespace {
  const KubernetesNamespace(this.name, this.uid, this.phase, this.ownership);

  final String name;
  final String uid;
  final String? phase;
  final KubernetesOwnership ownership;

  Map<String, Object?> toWire() => {
    'name': name,
    'uid': uid,
    'phase': ?phase,
    'ownership': {
      'category': ownership.kind.name,
      'workspacePath': ?ownership.workspacePath,
    },
  };
}

enum KubernetesKind {
  deployment('Deployment', '/apis/apps/v1', 'deployments'),
  service('Service', '/api/v1', 'services'),
  replicaSet('ReplicaSet', '/apis/apps/v1', 'replicasets'),
  job('Job', '/apis/batch/v1', 'jobs'),
  pod('Pod', '/api/v1', 'pods');

  const KubernetesKind(this.label, this.apiPath, this.plural);
  final String label;
  final String apiPath;
  final String plural;
}

class KubernetesOwnerReference {
  const KubernetesOwnerReference({
    required this.apiVersion,
    required this.kind,
    required this.name,
    required this.uid,
    required this.controller,
  });

  final String apiVersion;
  final String kind;
  final String name;
  final String uid;
  final bool controller;

  Map<String, Object?> toWire() => {
    'apiVersion': apiVersion,
    'kind': kind,
    'name': name,
    'uid': uid,
    'controller': controller,
  };
}

enum KubernetesTestRecordState { identified, pendingIdentification }

class KubernetesContainer {
  const KubernetesContainer({
    required this.name,
    required this.state,
    this.id,
    this.image,
    this.reason,
    this.exitCode,
    this.initializing = false,
    this.historical = false,
    this.abnormal = false,
  });

  final String name;
  final String state;
  final String? id;
  final String? image;
  final String? reason;
  final int? exitCode;
  final bool initializing;
  final bool historical;
  final bool abnormal;
}

class KubernetesResource {
  const KubernetesResource({
    required this.kind,
    required this.name,
    required this.uid,
    required this.owners,
    this.phase,
    this.ready,
    this.reason,
    this.terminating = false,
    this.testRecordState,
    this.testRunId,
    this.containers = const [],
  });

  final KubernetesKind kind;
  final String name;
  final String uid;
  final List<KubernetesOwnerReference> owners;
  final String? phase;
  final bool? ready;
  final String? reason;
  final bool terminating;
  final KubernetesTestRecordState? testRecordState;
  final String? testRunId;
  final List<KubernetesContainer> containers;

  Map<String, Object?> toWire() => {
    'kind': kind.label,
    'name': name,
    'uid': uid,
    'ownerReferences': owners.map((owner) => owner.toWire()).toList(),
    'phase': ?phase,
    'ready': ?ready,
    'reason': ?reason,
    if (kind == KubernetesKind.pod) 'terminating': terminating,
    'testRecordState': ?testRecordState?.name,
  };
}

class KubernetesService {
  KubernetesService({
    required this.open,
    this.lookupOwnership,
    this.directoryRegistry,
    this.projectService,
    this.readComposeImageReferences,
    this.previewObservationTimeout = const Duration(seconds: 60),
    this.previewObservationInterval = const Duration(seconds: 1),
    this.testObservationInterval = const Duration(seconds: 1),
  });

  final Future<KubernetesReadSession> Function() open;
  final KubernetesOwnershipLookup? lookupOwnership;
  final DirectoryRegistry? directoryRegistry;
  final ProjectService? projectService;
  final ReadImageHistoryReplacement? readComposeImageReferences;
  final Duration previewObservationTimeout;
  final Duration previewObservationInterval;
  final Duration testObservationInterval;
  final _testObservers = <String, Timer>{};
  bool _disposed = false;

  void dispose() {
    _disposed = true;
    for (final timer in _testObservers.values) {
      timer.cancel();
    }
    _testObservers.clear();
  }

  bool get canStartWorkspaceServices => directoryRegistry != null;

  static final _namespaceName = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );
  static const _systemNamespaces = {
    'kube-system',
    'kube-public',
    'kube-node-lease',
  };

  Future<({KubernetesTarget target, KubernetesNamespace namespace})>
  registerPublicNamespace({
    required String targetId,
    required String namespace,
    required String namespaceUid,
  }) async {
    final registry = directoryRegistry;
    if (registry == null) throw _writeUnavailable;
    _checkNamespaceName(namespace);
    if (_systemNamespaces.contains(namespace)) {
      throw const GcmException(GcmErrorCode.conflict, '系统命名空间不可登记为公共区。');
    }
    return _read((session) async {
      if (targetId != session.target.id) throw _targetChanged;
      return registry.withKubernetesNamespaceLock(
        targetId,
        namespace,
        () async {
          Future<void> verifyIdentity(KubernetesReadSession observed) async {
            if (observed.target.id != targetId) throw _targetChanged;
            final raw = await _getIfPresent(
              observed,
              '/api/v1/namespaces/$namespace',
            );
            if (raw == null) throw _namespaceChanged;
            final metadata = _object(raw['metadata']);
            if (metadata['name'] != namespace ||
                metadata['uid'] != namespaceUid) {
              throw _namespaceChanged;
            }
            final status = _object(raw['status'] ?? const <String, dynamic>{});
            if (status['phase'] != 'Active' ||
                metadata['deletionTimestamp'] != null) {
              throw const GcmException(
                GcmErrorCode.conflict,
                'Kubernetes 命名空间当前不可登记。',
              );
            }
          }

          await verifyIdentity(session);
          await registry.registerKubernetesPublicNamespace(
            targetId,
            namespaceUid,
            namespace,
            verify: () => _read(verifyIdentity),
          );
          return (
            target: session.target,
            namespace: KubernetesNamespace(
              namespace,
              namespaceUid,
              'Active',
              const KubernetesOwnership.public(),
            ),
          );
        },
      );
    });
  }

  Future<KubernetesTarget?> unregisterPublicNamespace({
    required String targetId,
    required String namespace,
    required String namespaceUid,
    bool stale = false,
  }) async {
    final registry = directoryRegistry;
    if (registry == null) throw _writeUnavailable;
    _checkNamespaceName(namespace);
    Future<void> removeRecord() async {
      try {
        await registry.unregisterKubernetesPublicNamespace(
          targetId,
          namespaceUid,
          namespace,
        );
      } on FormatException {
        throw const GcmException(
          GcmErrorCode.runtimeUnavailable,
          '无法识别本机 Kubernetes 归属记录。',
        );
      }
    }

    try {
      return await registry.withKubernetesNamespaceLock<KubernetesTarget?>(
        targetId,
        namespace,
        () async {
          if (stale) {
            await removeRecord();
            return null;
          }
          return _read((session) async {
            if (targetId != session.target.id) throw _targetChanged;
            await removeRecord();
            return session.target;
          });
        },
      );
    } on FileSystemException {
      throw _registryUnavailable;
    }
  }

  Future<
    ({
      KubernetesTarget target,
      KubernetesNamespace namespace,
      List<KubernetesResource> resources,
      Map<String, Object?>? previewRollout,
    })
  >
  startWorkspaceServices({
    required String directory,
    required List<String> files,
    String? expectedTargetId,
    String? expectedNamespaceUid,
    Map<String, String> observedNamespaceUids = const {},
  }) async {
    final registry = directoryRegistry;
    if (registry == null) throw _writeUnavailable;
    final workspace = await _canonicalWorkspace(registry, directory);
    final config = await KubernetesProjectConfig.load(workspace, files);
    final preview = _PreviewConfig.from(config);
    return _read((session) async {
      if (session is! KubernetesWriteSession) throw _writeUnavailable;
      if (expectedTargetId != null && expectedTargetId != session.target.id) {
        throw _targetChanged;
      }
      final name = config.namespaceFor(session.defaultNamespace);
      _checkNamespaceName(name);
      if (_systemNamespaces.contains(name)) throw _namespaceProtected;
      final expectedUid = expectedNamespaceUid ?? observedNamespaceUids[name];
      return registry.withKubernetesNamespaceLock(
        session.target.id,
        name,
        () async {
          if (await _canonicalWorkspace(registry, directory) != workspace) {
            throw const GcmException(GcmErrorCode.conflict, '管理目录已变更，请重选目录。');
          }
          final path = '/api/v1/namespaces/$name';
          final existing = await _getIfPresent(session, path);
          if (expectedUid != null &&
              (existing == null ||
                  _object(existing['metadata'])['uid'] != expectedUid)) {
            throw _namespaceChanged;
          }
          if (preview != null && existing == null) throw _namespaceChanged;
          final raw =
              existing ??
              await session.post('/api/v1/namespaces', {
                'apiVersion': 'v1',
                'kind': 'Namespace',
                'metadata': {'name': name},
              });
          final selected = await _workspaceNamespace(
            session,
            raw,
            name,
            workspace,
          );
          if (preview != null) {
            if (selected.ownership.workspacePath != workspace) {
              throw _namespaceProtected;
            }
            return _rolloutPreview(
              session,
              registry,
              selected,
              workspace,
              files,
              preview,
            );
          }
          await registry.registerKubernetesNamespace(
            workspace,
            session.target.id,
            selected.uid,
            name: name,
          );
          final resources = <KubernetesResource>[];
          // The namespace lock serializes GCM calls. Native controllers may
          // still change resourceVersion between read and apply.
          for (final item in config.documents) {
            final collection =
                '${item.kind.apiPath}/namespaces/$name/${item.kind.plural}';
            final objectPath = '$collection/${item.name}';
            final metadata = item.body['metadata'] as Map<String, dynamic>;
            metadata['namespace'] = name;
            final applied = await _applyService(
              session,
              objectPath,
              item.body,
              verifyNamespace: () => _assertWorkspaceNamespace(
                session,
                path,
                name,
                workspace,
                selected.uid,
              ),
            );
            final resource = _resource(item.kind, name, applied.object);
            if (resource.name != item.name ||
                (metadata.containsKey('uid') &&
                    resource.uid != metadata['uid'])) {
              throw const FormatException();
            }
            if (applied.created) {
              await _assertWorkspaceNamespace(
                session,
                path,
                name,
                workspace,
                selected.uid,
              );
              await registry.registerKubernetesServiceOwnership(
                workspace,
                KubernetesServiceOwnership(
                  targetId: session.target.id,
                  namespaceUid: selected.uid,
                  kind: item.kind.label,
                  name: resource.name,
                  uid: resource.uid,
                  files: List.unmodifiable(files),
                ),
              );
            }
            resources.add(resource);
          }
          final associated = await _assertWorkspaceNamespace(
            session,
            path,
            name,
            workspace,
            selected.uid,
          );
          return (
            target: session.target,
            namespace: associated,
            resources: resources,
            previewRollout: null,
          );
        },
      );
    });
  }

  static Future<({Map<String, dynamic> object, bool created})> _applyService(
    KubernetesWriteSession session,
    String path,
    Map<String, dynamic> body, {
    required Future<KubernetesNamespace> Function() verifyNamespace,
  }) async {
    final metadata = _object(body['metadata']);
    final existing = await _getIfPresent(session, path);
    await verifyNamespace();
    // POST is atomic: a competing creation fails instead of being adopted.
    if (existing == null) {
      final collection = path.substring(0, path.lastIndexOf('/'));
      return (object: await session.post(collection, body), created: true);
    }
    final recorded = _object(existing['metadata']);
    if (recorded['name'] != metadata['name'] ||
        recorded['namespace'] != metadata['namespace']) {
      throw const FormatException();
    }
    final uid = _text(recorded['uid']);
    var version = _text(recorded['resourceVersion']);
    metadata['uid'] = uid;
    for (var attempt = 0; ; attempt++) {
      metadata['resourceVersion'] = version;
      try {
        return (object: await session.apply(path, body), created: false);
      } on GcmException catch (error) {
        if (error.code != GcmErrorCode.conflict || attempt >= 2) rethrow;
        await verifyNamespace();
        final current = await _getIfPresent(session, path);
        final latest = _object(
          current?['metadata'] ?? const <String, dynamic>{},
        );
        if (latest['uid'] != uid) rethrow;
        final next = _text(latest['resourceVersion']);
        if (next == version) rethrow;
        version = next;
      }
    }
  }

  static Future<String> _canonicalWorkspace(
    DirectoryRegistry registry,
    String path,
  ) async {
    try {
      return await registry.canonicalPath(path);
    } on ArgumentError {
      throw _invalidWorkspace;
    } on FileSystemException {
      throw _invalidWorkspace;
    }
  }

  static Future<Map<String, dynamic>?> _getIfPresent(
    KubernetesReadSession session,
    String path,
  ) async {
    try {
      return await session.get(path);
    } on GcmException catch (error) {
      if (error.code == GcmErrorCode.notFound) return null;
      rethrow;
    }
  }

  Future<KubernetesNamespace> _workspaceNamespace(
    KubernetesReadSession session,
    Map<String, dynamic> raw,
    String name,
    String workspace,
  ) async {
    final selected = await _namespace(session, raw);
    if (selected.name != name) throw const FormatException();
    final ownership = selected.ownership;
    if (ownership.kind == KubernetesOwnershipKind.public ||
        ownership.kind == KubernetesOwnershipKind.system) {
      throw _namespaceProtected;
    }
    if (ownership.kind == KubernetesOwnershipKind.workspace &&
        (ownership.workspacePath != workspace ||
            await directoryRegistry?.kubernetesNamespaceOwner(
                  session.target.id,
                  selected.uid,
                ) !=
                workspace)) {
      throw const GcmException(
        GcmErrorCode.conflict,
        '该 Kubernetes 命名空间已归属其他工作区。',
      );
    }
    if (selected.phase != 'Active' ||
        _object(raw['metadata'])['deletionTimestamp'] != null) {
      throw const GcmException(GcmErrorCode.conflict, 'Kubernetes 命名空间当前不可写入。');
    }
    return selected;
  }

  Future<KubernetesNamespace> _assertWorkspaceNamespace(
    KubernetesReadSession session,
    String path,
    String name,
    String workspace,
    String uid,
  ) async {
    final raw = await _getIfPresent(session, path);
    if (raw == null || _object(raw['metadata'])['uid'] != uid) {
      throw _namespaceChanged;
    }
    final current = await _workspaceNamespace(session, raw, name, workspace);
    if (current.ownership.workspacePath != workspace) throw _namespaceChanged;
    return current;
  }

  Future<({KubernetesTarget target, List<KubernetesNamespace> namespaces})>
  listNamespaces() => _read((session) async {
    final items = await _list(session, '/api/v1/namespaces');
    final namespaces = await Future.wait(
      items.map((item) => _namespace(session, item)),
    );
    namespaces.sort((a, b) => a.name.compareTo(b.name));
    return (target: session.target, namespaces: namespaces);
  });

  Future<
    ({
      KubernetesTarget target,
      KubernetesNamespace namespace,
      List<KubernetesResource> resources,
    })
  >
  listResources(
    String namespace, {
    String? expectedTargetId,
    String? expectedNamespaceUid,
  }) async {
    _checkNamespaceName(namespace);
    return _read((session) async {
      if (expectedTargetId != null && expectedTargetId != session.target.id) {
        throw _targetChanged;
      }
      final namespacePath = '/api/v1/namespaces/$namespace';
      final selected = await _namespace(
        session,
        await session.get(namespacePath),
      );
      if (selected.name != namespace) throw const FormatException();
      if (expectedNamespaceUid != null &&
          expectedNamespaceUid != selected.uid) {
        throw _namespaceChanged;
      }
      final workspace = selected.ownership.workspacePath;
      final runs = workspace == null
          ? const <KubernetesTestRun>[]
          : await directoryRegistry?.kubernetesTestRuns(workspace) ?? const [];
      final runsByPodUid = {
        for (final run in runs)
          if (run.targetId == session.target.id &&
              run.namespaceUid == selected.uid &&
              run.namespace == namespace &&
              run.jobUid != null)
            for (final uid in run.podUids?.values ?? const <String>[]) uid: run,
      };
      final groups = await Future.wait(
        KubernetesKind.values.map((kind) async {
          final items = await _list(
            session,
            '${kind.apiPath}/namespaces/$namespace/${kind.plural}',
          );
          return items
              .map((item) => _resource(kind, namespace, item, runsByPodUid))
              .toList()
            ..sort((a, b) => a.name.compareTo(b.name));
        }),
      );
      if (_text(
            _object((await session.get(namespacePath))['metadata'])['uid'],
          ) !=
          selected.uid) {
        throw _namespaceChanged;
      }
      return (
        target: session.target,
        namespace: selected,
        resources: groups.expand((items) => items).toList(),
      );
    });
  }

  static const _namespaceChanged = GcmException(
    GcmErrorCode.conflict,
    'Kubernetes 命名空间已变更，请刷新命名空间列表。',
  );
  static const _targetChanged = GcmException(
    GcmErrorCode.conflict,
    '当前本机 Kubernetes 目标已变更，请刷新命名空间列表。',
  );
  static const _namespaceProtected = GcmException(
    GcmErrorCode.conflict,
    '系统或公共区命名空间不可用于工作区服务写入。',
  );
  static const _invalidWorkspace = GcmException(
    GcmErrorCode.invalidArgument,
    '管理目录须为现有的本机绝对路径。',
  );
  static const _writeUnavailable = GcmException(
    GcmErrorCode.runtimeUnavailable,
    '当前本机 Kubernetes 写入不可用。',
  );
  static const _registryUnavailable = GcmException(
    GcmErrorCode.runtimeUnavailable,
    '无法访问本机 Kubernetes 归属记录。',
  );

  static void _checkNamespaceName(String namespace) {
    if (!_namespaceName.hasMatch(namespace)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Kubernetes 命名空间名称无效。',
      );
    }
  }

  Future<T> _read<T>(
    Future<T> Function(KubernetesReadSession) action, {
    Future<KubernetesReadSession> Function()? connect,
  }) async {
    final session = await (connect ?? open)();
    try {
      return await action(session);
    } on FormatException {
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '本机 Kubernetes 返回了无法识别的资源数据。',
      );
    } on FileSystemException {
      throw _registryUnavailable;
    } finally {
      session.close();
    }
  }

  Future<KubernetesNamespace> _namespace(
    KubernetesReadSession session,
    Map<String, dynamic> item,
  ) async {
    final metadata = _object(item['metadata']);
    final name = _text(metadata['name']);
    final uid = _text(metadata['uid']);
    final phase = _optionalText(
      _object(item['status'] ?? const <String, dynamic>{})['phase'],
    );
    final ownership = _systemNamespaces.contains(name)
        ? const KubernetesOwnership._(KubernetesOwnershipKind.system)
        : await _lookup(session.target.id, uid, name);
    return KubernetesNamespace(name, uid, phase, ownership);
  }

  Future<KubernetesOwnership> _lookup(
    String targetId,
    String uid,
    String name,
  ) async {
    final recorded = await directoryRegistry?.kubernetesNamespaceOwnership(
      targetId,
      uid,
    );
    if (recorded?.publicName case final publicName?) {
      if (name != publicName) throw const FormatException();
      return const KubernetesOwnership.public();
    }
    final owner = recorded?.workspace;
    if (owner != null) return KubernetesOwnership.workspace(owner);
    return await lookupOwnership?.call(targetId, uid) ??
        const KubernetesOwnership._(KubernetesOwnershipKind.unassociated);
  }

  static Future<List<Map<String, dynamic>>> _list(
    KubernetesReadSession session,
    String path, {
    String? labelSelector,
    List<Map<String, dynamic>>? observedItems,
  }) async {
    final items = observedItems ?? <Map<String, dynamic>>[];
    final tokens = <String>{};
    String? token;
    do {
      final query = Uri(
        queryParameters: {
          'limit': '500',
          'continue': ?token,
          'labelSelector': ?labelSelector,
        },
      ).query;
      final result = await session.get('$path?$query');
      items.addAll(_array(result['items']).map(_object));
      final continuation = _object(result['metadata'])['continue'];
      if (continuation != null && continuation is! String) {
        throw const FormatException();
      }
      token = _optionalText(continuation);
      if (token != null && !tokens.add(token)) throw const FormatException();
    } while (token != null);
    return items;
  }

  static KubernetesResource _resource(
    KubernetesKind kind,
    String namespace,
    Map<String, dynamic> item, [
    Map<String, KubernetesTestRun>? inventoryRuns,
  ]) {
    final metadata = _object(item['metadata']);
    if (metadata['namespace'] != namespace) throw const FormatException();
    final owners = _array(metadata['ownerReferences'] ?? const []).map((value) {
      final owner = _object(value);
      return KubernetesOwnerReference(
        apiVersion: _text(owner['apiVersion']),
        kind: _text(owner['kind']),
        name: _text(owner['name']),
        uid: _text(owner['uid']),
        controller: owner['controller'] == true,
      );
    }).toList();
    final status = _object(item['status'] ?? const <String, dynamic>{});
    final isPod = kind == KubernetesKind.pod;
    final name = _text(metadata['name']);
    final uid = _text(metadata['uid']);
    final phase = isPod ? _optionalText(status['phase']) : null;
    KubernetesTestRecordState? testRecordState;
    if (inventoryRuns != null && (phase == 'Succeeded' || phase == 'Failed')) {
      final run = inventoryRuns[uid];
      testRecordState =
          run != null &&
              KubernetesTestRetention._matchesRecordedPod(
                run,
                name,
                uid,
                item,
              ) &&
              KubernetesTestRetention._matchesPodController(
                owners,
                run,
                item,
                allowOrphan: true,
              )
          ? KubernetesTestRecordState.identified
          : KubernetesTestRecordState.pendingIdentification;
    }
    final ready = switch (kind) {
      KubernetesKind.pod => _condition(status, 'Ready'),
      KubernetesKind.deployment
          when metadata['generation'] != null &&
              metadata['generation'] == status['observedGeneration'] =>
        _condition(status, 'Available'),
      _ => null,
    };
    return KubernetesResource(
      kind: kind,
      name: name,
      uid: uid,
      owners: owners,
      phase: phase,
      ready: ready,
      reason: isPod ? _podReason(status) : null,
      terminating: isPod && metadata['deletionTimestamp'] != null,
      testRecordState: testRecordState,
      testRunId: testRecordState == KubernetesTestRecordState.identified
          ? (inventoryRuns?[uid]?.id)
          : null,
      containers: isPod && inventoryRuns != null
          ? _podContainers(item, status)
          : const [],
    );
  }

  static List<KubernetesContainer> _podContainers(
    Map<String, dynamic> pod,
    Map<String, dynamic> status,
  ) {
    final spec = _object(pod['spec'] ?? const <String, dynamic>{});
    final result = <KubernetesContainer>[];
    final seenIds = <String>{};
    for (final (definitionsKey, statusesKey) in const [
      ('initContainers', 'initContainerStatuses'),
      ('containers', 'containerStatuses'),
      ('ephemeralContainers', 'ephemeralContainerStatuses'),
    ]) {
      final definitions = {
        for (final entry in _array(
          spec[definitionsKey] ?? const [],
        ).map(_object))
          _text(entry['name']): _optionalText(entry['image']),
      };
      final statuses = {
        for (final entry in _array(
          status[statusesKey] ?? const [],
        ).map(_object))
          _text(entry['name']): entry,
      };
      for (final name in {...definitions.keys, ...statuses.keys}) {
        final entry = statuses[name];
        final state = _object(entry?['state'] ?? const <String, dynamic>{});
        final last = _object(entry?['lastState'] ?? const <String, dynamic>{});
        final previous = last['terminated'];
        final previousId = previous == null
            ? null
            : _optionalText(_object(previous)['containerID']);
        final image = _optionalText(entry?['image']) ?? definitions[name];
        final current = _optionalText(entry?['containerID']);
        final terminated = state['terminated'];
        final waiting = state['waiting'];
        void append(String phase, Object? raw, {bool historical = false}) {
          final info = _object(raw ?? const <String, dynamic>{});
          final id = switch (phase) {
            'Terminated' =>
              _optionalText(info['containerID']) ??
                  (historical ? null : current),
            'Waiting' when current == previousId => null,
            _ => current,
          };
          if (id != null && !seenIds.add(id)) return;
          final reason = _optionalText(info['reason']);
          final exitCode = info['exitCode'];
          result.add(
            KubernetesContainer(
              name: name,
              state: phase,
              id: id,
              image: image,
              reason: reason,
              exitCode: exitCode is int ? exitCode : null,
              initializing: definitionsKey == 'initContainers',
              historical: historical,
              abnormal: switch (phase) {
                'Terminated' => exitCode is int && exitCode != 0,
                'Running' =>
                  entry?['ready'] == false && definitionsKey == 'containers',
                'Waiting' =>
                  reason != null &&
                      reason != 'ContainerCreating' &&
                      reason != 'PodInitializing',
                _ => false,
              },
            ),
          );
        }

        if (terminated != null) {
          append('Terminated', terminated);
        } else if (waiting != null) {
          append('Waiting', waiting);
        } else {
          append(state['running'] != null ? 'Running' : 'Unknown', null);
        }
        if (previous != null) {
          append('Terminated', previous, historical: true);
        }
      }
    }
    return result;
  }

  static bool? _condition(Map<String, dynamic> status, String type) {
    for (final entry in _array(status['conditions'] ?? const [])) {
      final condition = _object(entry);
      if (condition['type'] == type) {
        return switch (condition['status']) {
          'True' => true,
          'False' => false,
          _ => null,
        };
      }
    }
    return null;
  }

  static String? _podReason(Map<String, dynamic> status) {
    final reason = _optionalText(status['reason']);
    if (reason != null) return reason;
    for (final key in ['initContainerStatuses', 'containerStatuses']) {
      for (final entry in _array(status[key] ?? const [])) {
        final state = _object(
          _object(entry)['state'] ?? const <String, dynamic>{},
        );
        final waiting = state['waiting'];
        final waitingReason = waiting == null
            ? null
            : _optionalText(_object(waiting)['reason']);
        if (waitingReason != null) return waitingReason;
      }
    }
    return null;
  }
}

Map<String, dynamic> _object(Object? value) =>
    value is Map<String, dynamic> ? value : throw const FormatException();
List<dynamic> _array(Object? value) =>
    value is List<dynamic> ? value : throw const FormatException();
String _text(Object? value) =>
    _optionalText(value) ?? (throw const FormatException());
String? _optionalText(Object? value) =>
    value is String && value.isNotEmpty ? value : null;
