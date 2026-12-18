part of 'kubernetes_service.dart';

extension KubernetesJointTests on KubernetesService {
  Future<List<String>> listJointTestGroups() =>
      _jointRegistry.kubernetesJointTestGroups();

  Future<List<JointTestGroup>> listJointTestDetails() async {
    final registry = _jointRegistry;
    final names = await registry.kubernetesJointTestGroups();
    final groups = <JointTestGroup>[];
    for (final name in names) {
      final group = await registry.kubernetesJointTestGroup(name);
      if (group != null) groups.add(group);
    }
    return groups;
  }

  Future<bool> unbindJointTest({
    required String group,
    required String directory,
  }) async {
    _checkJointGroupName(group);
    final registry = _jointRegistry;
    final workspace = await KubernetesService._canonicalWorkspace(
      registry,
      directory,
    );
    // Calls DirectoryRegistry method added by w1-docker-bridge.
    final removed = await (registry as dynamic).removeJointTestMember(
      group: group,
      directory: workspace,
    ) as bool;
    if (removed) _notifyChanged();
    return removed;
  }

  Future<bool> deleteJointTest(String group) async {
    _checkJointGroupName(group);
    final registry = _jointRegistry;
    // Calls DirectoryRegistry method added by w1-docker-bridge.
    final removed =
        await (registry as dynamic).deleteJointTestGroup(group) as bool;
    if (removed) _notifyChanged();
    return removed;
  }

  Future<JointTestGroup> bindJointTestMember({
    required String group,
    required String targetId,
    required String service,
    String? directory,
    String? manifest,
    String? namespace,
    String? namespaceUid,
  }) async {
    _checkJointGroupName(group);
    final registry = _jointRegistry;
    final workspaceBinding =
        directory != null &&
        manifest != null &&
        namespace == null &&
        namespaceUid == null;
    final sharedBinding =
        directory == null &&
        manifest == null &&
        namespace != null &&
        namespaceUid != null;
    if ((!workspaceBinding && !sharedBinding) ||
        !JointTestMember.isServiceName(service)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '请指定 Service 名称，以及工作区目录和清单或共享依赖命名空间和 UID。',
      );
    }
    final workspace = directory == null
        ? null
        : await KubernetesService._canonicalWorkspace(registry, directory);
    final config = workspace == null
        ? null
        : await KubernetesProjectConfig.load(workspace, [manifest!]);
    if (config != null &&
        !config.documents.any(
          (item) => item.kind == KubernetesKind.service && item.name == service,
        )) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '项目清单中没有指定的 Service。',
      );
    }

    return _read((session) async {
      if (session.target.id != targetId) throw KubernetesService._targetChanged;
      final name =
          namespace ??
          config!.namespaceFor(
            session is KubernetesWriteSession
                ? session.defaultNamespace
                : 'default',
          );
      KubernetesService._checkNamespaceName(name);
      if (KubernetesService._systemNamespaces.contains(name)) {
        throw const GcmException(GcmErrorCode.conflict, '系统命名空间不可绑定到联测组。');
      }
      return registry.withKubernetesNamespaceLock(targetId, name, () async {
        final current = await _jointNamespace(session, name);
        if (namespaceUid != null && current?.namespace.uid != namespaceUid) {
          throw KubernetesService._namespaceChanged;
        }
        if (current != null && !current.active) {
          throw const GcmException(
            GcmErrorCode.conflict,
            'Kubernetes 命名空间当前不可绑定。',
          );
        }
        final owner = current?.namespace.ownership;
        final JointTestMember member;
        if (workspace != null) {
          if (owner?.kind == KubernetesOwnershipKind.public ||
              owner?.kind == KubernetesOwnershipKind.workspace &&
                  owner?.workspacePath != workspace) {
            throw const GcmException(GcmErrorCode.conflict, '命名空间不属于指定工作区。');
          }
          if (await KubernetesService._canonicalWorkspace(
                registry,
                directory!,
              ) !=
              workspace) {
            throw const GcmException(GcmErrorCode.conflict, '管理目录已变更，请重选目录。');
          }
          member = JointTestMember(
            namespace: name,
            service: service,
            ownership: JointTestOwnership.workspace,
            directory: workspace,
            namespaceUid: current?.namespace.uid,
          );
        } else {
          final category = switch (owner?.kind) {
            KubernetesOwnershipKind.public => JointTestOwnership.public,
            KubernetesOwnershipKind.unassociated =>
              JointTestOwnership.unassociated,
            _ => throw const GcmException(
              GcmErrorCode.conflict,
              '工作区服务须通过其项目清单绑定。',
            ),
          };
          final obj = await _jointService(session, name, service);
          if (obj == null) {
            throw const GcmException(
              GcmErrorCode.notFound,
              '共享依赖须选择现有的 Kubernetes Service。',
            );
          }
          final verified = await _jointNamespace(session, name);
          if (verified?.namespace.uid != namespaceUid ||
              verified?.active != true ||
              verified?.namespace.ownership.kind != owner?.kind) {
            throw KubernetesService._namespaceChanged;
          }
          member = JointTestMember(
            namespace: name,
            service: service,
            ownership: category,
            namespaceUid: namespaceUid,
            serviceUid: obj.uid,
          );
        }
        return registry.bindKubernetesJointTestMember(group, targetId, member);
      });
    });
  }

  Future<JointTestStatus> jointTestStatus(String name) async {
    _checkJointGroupName(name);
    final registry = _jointRegistry;
    Future<JointTestGroup> readGroup() async =>
        await registry.kubernetesJointTestGroup(name) ??
        (throw const GcmException(GcmErrorCode.notFound, 'Kubernetes 联测组不存在。'));
    var group = await readGroup();
    // Retry once if an atomic registry write changed the group while the
    // Kubernetes reads were in flight. Readers never hold the registry lock.
    for (var attempt = 0; attempt < 2; attempt++) {
      final snapshot = group;
      final status = await _read(
        (session) => _observeJointGroup(session, snapshot),
      );
      group = await readGroup();
      if (jsonEncode(group.toJson()) == jsonEncode(snapshot.toJson())) {
        return status;
      }
    }
    return JointTestStatus(group, [
      for (final member in group.members)
        (member: member, reason: JointTestReason.observationUnavailable),
    ]);
  }

  Future<JointTestStatus> _observeJointGroup(
    KubernetesReadSession session,
    JointTestGroup group,
  ) async {
    final members = await Future.wait(
      group.members.map((member) async {
        var reason = JointTestReason.targetChanged;
        if (session.target.id == group.targetId) {
          try {
            reason = await _jointMemberReason(session, member);
          } on GcmException {
            reason = JointTestReason.observationUnavailable;
          } on FormatException {
            reason = JointTestReason.observationUnavailable;
          }
        }
        return (member: member, reason: reason);
      }),
    );
    return JointTestStatus(group, members);
  }

  DirectoryRegistry get _jointRegistry =>
      directoryRegistry ??
      (throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        '当前 Kubernetes 联测记录不可用。',
      ));

  static void _checkJointGroupName(String name) {
    if (!JointTestGroup.validName(name)) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        '请输入长度不超过 80 的联测组名称。',
      );
    }
  }

  Future<({KubernetesNamespace namespace, bool active})?> _jointNamespace(
    KubernetesReadSession session,
    String name,
  ) async {
    final raw = await KubernetesService._getIfPresent(
      session,
      '/api/v1/namespaces/$name',
    );
    if (raw == null) return null;
    final namespace = await _namespace(session, raw);
    if (namespace.name != name) throw const FormatException();
    return (
      namespace: namespace,
      active:
          namespace.phase == 'Active' &&
          _object(raw['metadata'])['deletionTimestamp'] == null,
    );
  }

  static Future<({String uid, bool terminating})?> _jointService(
    KubernetesReadSession session,
    String namespace,
    String name,
  ) async {
    final raw = await KubernetesService._getIfPresent(
      session,
      '/api/v1/namespaces/$namespace/services/$name',
    );
    if (raw == null) return null;
    final resource = KubernetesService._resource(
      KubernetesKind.service,
      namespace,
      raw,
    );
    if (resource.name != name) throw const FormatException();
    return (
      uid: resource.uid,
      terminating: _object(raw['metadata'])['deletionTimestamp'] != null,
    );
  }

  Future<JointTestReason?> _jointNamespaceReason(
    KubernetesReadSession session,
    JointTestMember member,
  ) async {
    final observed = await _jointNamespace(session, member.namespace);
    if (member.namespaceUid == null) {
      final owner = observed?.namespace.ownership;
      if (owner?.kind == KubernetesOwnershipKind.public ||
          owner?.kind == KubernetesOwnershipKind.workspace &&
              owner?.workspacePath != member.directory) {
        return JointTestReason.ownershipChanged;
      }
      return JointTestReason.namespaceNotStarted;
    }
    if (observed == null || observed.namespace.uid != member.namespaceUid) {
      return JointTestReason.namespaceChanged;
    }
    if (!observed.active) return JointTestReason.namespaceTerminating;
    final owner = observed.namespace.ownership;
    if (member.ownership == JointTestOwnership.workspace &&
        owner.kind == KubernetesOwnershipKind.unassociated) {
      return JointTestReason.namespaceNotStarted;
    }
    // A public / unassociated transition updates both records atomically.
    // A mismatch here may be transient even if the group later returns to the
    // original category before the snapshot recheck.
    if ((member.ownership == JointTestOwnership.public &&
            owner.kind == KubernetesOwnershipKind.unassociated) ||
        (member.ownership == JointTestOwnership.unassociated &&
            owner.kind == KubernetesOwnershipKind.public)) {
      return JointTestReason.observationUnavailable;
    }
    final sameOwner = switch (member.ownership) {
      JointTestOwnership.workspace =>
        owner.kind == KubernetesOwnershipKind.workspace &&
            owner.workspacePath == member.directory,
      JointTestOwnership.public => owner.kind == KubernetesOwnershipKind.public,
      JointTestOwnership.unassociated =>
        owner.kind == KubernetesOwnershipKind.unassociated,
    };
    return sameOwner ? null : JointTestReason.ownershipChanged;
  }

  Future<JointTestReason> _jointMemberReason(
    KubernetesReadSession session,
    JointTestMember member,
  ) async {
    final namespaceReason = await _jointNamespaceReason(session, member);
    if (namespaceReason != null) return namespaceReason;
    final service = await _jointService(
      session,
      member.namespace,
      member.service,
    );
    if (member.serviceUid != null && service?.uid != member.serviceUid) {
      return JointTestReason.serviceChanged;
    }
    if (service == null) return JointTestReason.serviceNotStarted;
    if (service.terminating) return JointTestReason.serviceTerminating;
    final slices = await KubernetesService._list(
      session,
      '/apis/discovery.k8s.io/v1/namespaces/${member.namespace}/endpointslices',
      labelSelector: 'kubernetes.io/service-name=${member.service}',
    );
    final ready = slices.any(
      (slice) => _hasReadyEndpoint(slice, member, service.uid),
    );
    if (!ready) return JointTestReason.noReadyEndpoints;

    // Recheck both identities after reading slices to reject a concurrent replacement.
    final latest = await _jointService(
      session,
      member.namespace,
      member.service,
    );
    final latestNamespaceReason = await _jointNamespaceReason(session, member);
    if (latestNamespaceReason != null) return latestNamespaceReason;
    if (latest?.uid != service.uid) return JointTestReason.serviceChanged;
    if (latest!.terminating) return JointTestReason.serviceTerminating;
    return JointTestReason.ready;
  }

  static bool _hasReadyEndpoint(
    Map<String, dynamic> slice,
    JointTestMember member,
    String serviceUid,
  ) {
    final metadata = _object(slice['metadata']);
    if (metadata['namespace'] != member.namespace ||
        metadata['deletionTimestamp'] != null ||
        _object(
              metadata['labels'] ?? const <String, dynamic>{},
            )['kubernetes.io/service-name'] !=
            member.service) {
      return false;
    }
    final owners = _array(metadata['ownerReferences'] ?? const []);
    if (!owners.any(
      (value) => switch (_object(value)) {
        {
          'apiVersion': 'v1',
          'kind': 'Service',
          'name': final name,
          'uid': final uid,
          'controller': true,
        } =>
          name == member.service && uid == serviceUid,
        _ => false,
      },
    )) {
      return false;
    }
    return _array(slice['endpoints'] ?? const []).any((value) {
      final endpoint = _object(value);
      final conditions = _object(
        endpoint['conditions'] ?? const <String, dynamic>{},
      );
      return conditions['ready'] == true &&
          conditions['serving'] != false &&
          conditions['terminating'] != true &&
          _array(endpoint['addresses'])
              .any((address) => address is String && address.isNotEmpty);
    });
  }
}
