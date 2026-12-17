part of 'kubernetes_service.dart';

extension KubernetesWorkspacePower on KubernetesService {
  Future<({Map<String, Object?>? saved, String? reason, bool failed})>
  changeKubernetesWorkspacePower(
    String directory,
    Map<String, Object?> expected,
    WorkspacePowerAction action,
    Future<String?> Function() scopeChanged,
    bool Function() approvalCurrent,
  ) async {
    final resume = action == WorkspacePowerAction.resume;
    final desired = resume ? expected['originalReplicas'] as int : 0;
    var submitted = false;
    ({Map<String, Object?>? saved, String? reason, bool failed}) result(
      String reason, {
      bool failed = false,
    }) => (saved: null, reason: reason, failed: failed || submitted);
    try {
      return await _read((session) async {
        if (session.target.id != expected['targetId']) {
          return result('targetChanged');
        }
        if (session is! KubernetesPreviewSession) {
          return result('capabilityUnavailable');
        }
        final namespace = _text(expected['namespace']);
        final path = _releaseObjectPath(
          namespace,
          'Deployment',
          _text(expected['reference']),
        );
        Future<Map<String, Object?>?> validate() async {
          final current = await _inspectRelease(
            session,
            directory,
            executing: true,
            workspaceAction: action,
          );
          return current.candidates
              .where(
                (row) => const [
                  'id',
                  'targetId',
                  'namespace',
                  'namespaceUid',
                  'identity',
                  'reference',
                  'generation',
                  'specDigest',
                  'sourceDigest',
                  'desiredReplicas',
                  'drainUrl',
                ].every((key) => row[key] == expected[key]),
              )
              .singleOrNull;
        }

        var current = await validate();
        if (current == null) return result('identityOrProtectionChanged');
        if (!resume) {
          final drainUrl = current['drainUrl'] as String?;
          if (drainUrl != null) {
            final route = workspaceDrainUri(drainUrl)!;
            final proof = _releaseDrainIdentity(current);
            final scope = await scopeChanged();
            if (scope != null) return result(scope);
            if (!await readWorkspaceDrain(
              route,
              proof,
              initiate: true,
              beforePost: approvalCurrent,
            )) {
              return result('drainUnverified', failed: true);
            }
            current = await validate();
            if (current == null ||
                !await readWorkspaceDrain(route, proof, requireDrained: true)) {
              return result('drainedProtectionChanged', failed: true);
            }
          }
        }
        final scope = await scopeChanged();
        if (scope != null) return result(scope);
        final uid = _text(expected['identity']);
        submitted = true;
        final reply = await session.patchPreviewDeployment(path, {
          'metadata': {
            'uid': uid,
            'resourceVersion': _text(current['resourceVersion']),
          },
          'spec': {'replicas': desired},
        });
        final applied = _CleanupKubeObject('Deployment', reply);
        final generation = applied.metadata['generation'];
        if (applied.uid != uid ||
            applied.spec['replicas'] != desired ||
            _deploymentSpecDigest(applied) != expected['specDigest'] ||
            generation is! int ||
            generation <= (expected['generation'] as int)) {
          return result('scaleUnverified');
        }
        final appliedState = _deploymentPowerState(applied);
        for (var attempt = 0; attempt < 32; attempt++) {
          final live = _CleanupKubeObject(
            'Deployment',
            await session.get(path),
          );
          final state = _deploymentPowerState(live);
          if (live.uid != uid ||
              live.metadata['deletionTimestamp'] != null ||
              state.entries.any((row) => row.value != appliedState[row.key])) {
            return result('stateChanged');
          }
          if (resume ||
              (_deploymentScaleObserved(live, generation, desired) &&
                  !await _deploymentHasPods(
                    session,
                    namespace,
                    live,
                    expected,
                  ))) {
            final ns = await session.get('/api/v1/namespaces/$namespace');
            if (_object(ns['metadata'])['uid'] != expected['namespaceUid']) {
              return result('namespaceChanged');
            }
            return (
              saved: {
                ...expected,
                ...state,
                'action': 'restoreDeploymentReplicas',
                'state': resume ? 'replicasRestored' : 'stopped',
                'cascade': <String>[],
                'children': const [],
                if (live.status['observedGeneration'] == generation) ...{
                  'replicas': live.status['replicas'] ?? 0,
                  'readyReplicas': live.status['readyReplicas'] ?? 0,
                },
              },
              reason: null,
              failed: false,
            );
          }
          await Future<void>.delayed(
            Duration(milliseconds: attempt < 3 ? 250 : 1000),
          );
        }
        return result('replicasUnverified');
      });
    } on GcmException catch (error) {
      if (error.code == GcmErrorCode.conflict ||
          error.code == GcmErrorCode.notFound) {
        return result('identityOrVersionChanged');
      }
      return result(error.code.name, failed: true);
    } on Object {
      return result('executionUnverified', failed: true);
    }
  }
}

Map<String, Object?> _deploymentPowerState(_CleanupKubeObject item) => {
  'generation': item.metadata['generation'],
  'desiredReplicas': item.spec['replicas'],
  'specDigest': _deploymentSpecDigest(item),
};

String _deploymentSpecDigest(_CleanupKubeObject item) => sha256
    .convert(utf8.encode(jsonEncode({...item.spec}..remove('replicas'))))
    .toString();

bool _deploymentScaleObserved(
  _CleanupKubeObject item,
  int generation,
  int desired,
) =>
    item.status['observedGeneration'] == generation &&
    (item.status['replicas'] ?? 0) == desired &&
    (item.status['terminatingReplicas'] ?? 0) == 0;

Future<bool> _deploymentHasPods(
  KubernetesReadSession session,
  String namespace,
  _CleanupKubeObject deployment,
  Map<String, Object?> expected,
) async {
  final inventories = await Future.wait([
    KubernetesService._list(
      session,
      '/apis/apps/v1/namespaces/$namespace/replicasets',
    ),
    KubernetesService._list(session, '/api/v1/namespaces/$namespace/pods'),
  ]);
  final objects = [
    deployment,
    ...inventories[0].map((row) => _CleanupKubeObject('ReplicaSet', row)),
  ];
  final previous = (expected['children'] as List).whereType<Map>();
  return inventories[1].any((row) {
    final pod = _CleanupKubeObject('Pod', row);
    return _deploymentOwner(pod, objects) == deployment ||
        previous.any(
          (child) =>
              (child['kind'] == 'Pod' && child['identity'] == pod.uid) ||
              (child['kind'] == 'ReplicaSet' &&
                  pod.owners.any((owner) => owner['uid'] == child['identity'])),
        );
  });
}
