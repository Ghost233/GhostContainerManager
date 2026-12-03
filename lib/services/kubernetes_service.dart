import 'errors.dart';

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
  });

  final KubernetesKind kind;
  final String name;
  final String uid;
  final List<KubernetesOwnerReference> owners;
  final String? phase;
  final bool? ready;
  final String? reason;
  final bool terminating;

  Map<String, Object?> toWire() => {
    'kind': kind.label,
    'name': name,
    'uid': uid,
    'ownerReferences': owners.map((owner) => owner.toWire()).toList(),
    'phase': ?phase,
    'ready': ?ready,
    'reason': ?reason,
    if (kind == KubernetesKind.pod) 'terminating': terminating,
  };
}

class KubernetesService {
  const KubernetesService({required this.open, this.lookupOwnership});

  final Future<KubernetesReadSession> Function() open;
  final KubernetesOwnershipLookup? lookupOwnership;

  static final _namespaceName = RegExp(
    r'^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$',
  );
  static const _systemNamespaces = {
    'kube-system',
    'kube-public',
    'kube-node-lease',
  };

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
    if (!_namespaceName.hasMatch(namespace)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Kubernetes 命名空间名称无效。',
      );
    }
    return _read((session) async {
      if (expectedTargetId != null && expectedTargetId != session.target.id) {
        throw const GcmException(
          GcmErrorCode.conflict,
          '当前本机 Kubernetes 目标已变更，请刷新命名空间列表。',
        );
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
      final groups = await Future.wait(
        KubernetesKind.values.map((kind) async {
          final items = await _list(
            session,
            '${kind.apiPath}/namespaces/$namespace/${kind.plural}',
          );
          return items.map((item) => _resource(kind, namespace, item)).toList()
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

  Future<T> _read<T>(Future<T> Function(KubernetesReadSession) action) async {
    final session = await open();
    try {
      return await action(session);
    } on FormatException {
      throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '本机 Kubernetes 返回了无法识别的资源数据。',
      );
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
        : await lookupOwnership?.call(session.target.id, uid) ??
              const KubernetesOwnership._(KubernetesOwnershipKind.unassociated);
    return KubernetesNamespace(name, uid, phase, ownership);
  }

  static Future<List<Map<String, dynamic>>> _list(
    KubernetesReadSession session,
    String path,
  ) async {
    final items = <Map<String, dynamic>>[];
    final tokens = <String>{};
    String? token;
    do {
      final query = Uri(queryParameters: {'limit': '500', 'continue': ?token})
          .query;
      final result = await session.get('$path?$query');
      items.addAll(_array(result['items']).map(_object));
      token = _optionalText(_object(result['metadata'])['continue']);
      if (token != null && !tokens.add(token)) throw const FormatException();
    } while (token != null);
    return items;
  }

  static KubernetesResource _resource(
    KubernetesKind kind,
    String namespace,
    Map<String, dynamic> item,
  ) {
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
    bool? ready;
    if (isPod) {
      for (final entry in _array(status['conditions'] ?? const [])) {
        final condition = _object(entry);
        if (condition['type'] == 'Ready') {
          ready = switch (condition['status']) {
            'True' => true,
            'False' => false,
            _ => null,
          };
          break;
        }
      }
    }
    return KubernetesResource(
      kind: kind,
      name: _text(metadata['name']),
      uid: _text(metadata['uid']),
      owners: owners,
      phase: isPod ? _optionalText(status['phase']) : null,
      ready: ready,
      reason: isPod ? _podReason(status) : null,
      terminating: isPod && metadata['deletionTimestamp'] != null,
    );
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
