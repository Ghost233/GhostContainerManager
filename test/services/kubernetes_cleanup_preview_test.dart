import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';

void main() {
  test(
    'explains workload and endpoint protections using observed identity',
    () async {
      final directory = await Directory.systemTemp.createTemp('gcm-preview-');
      addTearDown(() => directory.delete(recursive: true));
      final path = await directory.resolveSymbolicLinks();
      final registry = DirectoryRegistry(File('$path/registry.json'));
      await registry.registerKubernetesNamespace(path, 'local', 'ns-original');
      final session = _FixtureSession(partialInventory: true, evidence: true);
      final retained = <Map<String, Object?>>[];
      final unassociated = <Map<String, Object?>>[];
      await appendKubernetesCleanupPreview(
        KubernetesService(open: () async => session),
        registry,
        path,
        CleanupPreviewMode.workspace,
        retained: retained,
        unavailable: [],
        unassociated: unassociated,
      );
      final rows = [...retained, ...unassociated];
      List<Object?> reasons(String uid) =>
          rows.singleWhere((row) => row['identity'] == uid)['reasons']
              as List<Object?>;
      expect(reasons('job-1'), contains('jobProtected'));
      expect(reasons('pod-1'), contains('restartPolicyNever'));
      expect(reasons('dep-1'), contains('imagePullNever'));
      expect(reasons('rs-1'), contains('rollbackReplicaSet'));
      expect(reasons('rs-stale'), isNot(contains('rollbackReplicaSet')));
      expect(reasons('svc-1'), contains('serviceUnready'));
      expect(reasons('svc-unknown'), contains('serviceReadinessUnknown'));
      expect(reasons('svc-ready'), isNot(contains('serviceUnready')));
    },
  );
  test('follows continuation and rejects a recreated namespace UID', () async {
    final directory = await Directory.systemTemp.createTemp('gcm-preview-');
    addTearDown(() => directory.delete(recursive: true));
    final path = await directory.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('$path/registry.json'));
    await registry.registerKubernetesNamespace(path, 'local', 'ns-original');
    final session = _FixtureSession();
    final retained = <Map<String, Object?>>[];
    final unavailable = <Map<String, Object?>>[];
    final unassociated = <Map<String, Object?>>[];

    await appendKubernetesCleanupPreview(
      KubernetesService(open: () async => session),
      registry,
      path,
      CleanupPreviewMode.workspace,
      retained: retained,
      unavailable: unavailable,
      unassociated: unassociated,
    );

    expect(session.namespacePages, 2);
    expect(session.closed, isTrue);
    expect(retained, isNot(contains(containsPair('identity', 'pod-1'))));
    expect(unassociated, isNot(contains(containsPair('identity', 'pod-1'))));
    expect(unavailable, isNotEmpty);
  });

  test(
    'keeps binding and storage references after a later page fails',
    () async {
      final directory = await Directory.systemTemp.createTemp('gcm-preview-');
      addTearDown(() => directory.delete(recursive: true));
      final path = await directory.resolveSymbolicLinks();
      final storage = File('$path/registry.json');
      final registry = DirectoryRegistry(storage);
      await registry.registerKubernetesNamespace(path, 'local', 'ns-original');
      await registry.bindKubernetesJointTestMember(
        'fixture-group',
        'local',
        JointTestMember(
          namespace: 'selected',
          service: 'fixture-service',
          ownership: JointTestOwnership.workspace,
          directory: path,
          namespaceUid: 'ns-original',
        ),
      );
      final registryContents = await storage.readAsString();
      final session = _FixtureSession(partialInventory: true);
      final retained = <Map<String, Object?>>[];
      final unavailable = <Map<String, Object?>>[];
      final unassociated = <Map<String, Object?>>[];

      await appendKubernetesCleanupPreview(
        KubernetesService(open: () async => session),
        registry,
        path,
        CleanupPreviewMode.workspace,
        retained: retained,
        unavailable: unavailable,
        unassociated: unassociated,
      );

      expect(unavailable, contains(containsPair('reference', 'Deployment')));
      final service = retained.singleWhere((row) => row['identity'] == 'svc-1');
      expect(service['references'], contains('jointTest/fixture-group'));
      expect(service['reasons'], contains('jointTestBinding'));
      final claim = retained.singleWhere((row) => row['identity'] == 'pvc-1');
      expect(claim['references'], contains('Deployment/scaled-down'));
      expect(claim['reasons'], contains('persistentData'));
      final deployment = unassociated.singleWhere(
        (row) => row['identity'] == 'dep-1',
      );
      expect(deployment['reasons'], contains('scaledZero'));
      expect(deployment['references'], contains('Image/fixture:v1'));
      expect(await storage.readAsString(), registryContents);
      expect(session.closed, isTrue);
    },
  );

  test(
    'deep preview retains bound data for a missing registered directory',
    () async {
      final fixture = await Directory.systemTemp.createTemp('gcm-preview-');
      addTearDown(() => fixture.delete(recursive: true));
      final root = await fixture.resolveSymbolicLinks();
      final directory = await Directory('$root/project').create();
      final registry = DirectoryRegistry(File('$root/registry.json'));
      await registry.registerKubernetesNamespace(
        directory.path,
        'local',
        'ns-original',
      );
      await directory.delete();
      final session = _FixtureSession(partialInventory: true);
      final retained = <Map<String, Object?>>[];
      await appendKubernetesCleanupPreview(
        KubernetesService(open: () async => session),
        registry,
        directory.path,
        CleanupPreviewMode.deep,
        retained: retained,
        unavailable: [],
        unassociated: [],
      );
      final namespace = retained.singleWhere(
        (row) => row['identity'] == 'ns-original',
      );
      expect(namespace['reasons'], contains('directoryMissing'));
      final volume = retained.singleWhere((row) => row['identity'] == 'pv-1');
      expect(
        volume['references'],
        contains('PersistentVolumeClaim/selected/fixture-data'),
      );
      expect(volume['reclaimPolicy'], 'Delete');
      expect(volume['recoverability'], 'unverified');
      expect(volume['action'], 'none');
      final snapshot = retained.singleWhere(
        (row) => row['identity'] == 'snapshot-1',
      );
      expect(
        snapshot['references'],
        contains('PersistentVolumeClaim/fixture-data'),
      );
    },
  );
}

class _FixtureSession implements KubernetesReadSession {
  _FixtureSession({this.partialInventory = false, this.evidence = false});

  final bool partialInventory;
  final bool evidence;
  bool closed = false;
  int namespacePages = 0;
  int namespaceReads = 0;

  @override
  final target = KubernetesTarget(
    context: 'fixture',
    server: Uri.parse('http://127.0.0.1'),
    id: 'local',
  );

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    if (uri.path == '/api/v1/namespaces') {
      namespacePages++;
      if (uri.queryParameters['continue'] == null) {
        return _page([], 'next');
      }
      expect(uri.queryParameters['continue'], 'next');
      return _page([_namespace('ns-original')]);
    }
    if (uri.path == '/api/v1/namespaces/selected') {
      return _namespace(
        namespaceReads++ == 0 || partialInventory ? 'ns-original' : 'ns-new',
      );
    }
    if (partialInventory) {
      switch (uri.path) {
        case '/apis/apps/v1/namespaces/selected/deployments':
          if (uri.queryParameters['continue'] == 'broken') {
            throw const GcmException(
              GcmErrorCode.runtimeUnavailable,
              'fixture page failed',
            );
          }
          return _page([
            {
              'metadata': _metadata('scaled-down', 'dep-1'),
              'spec': {
                'replicas': 0,
                'template': {
                  'spec': {
                    'containers': [
                      {'image': 'fixture:v1', 'imagePullPolicy': 'Never'},
                    ],
                    'volumes': [
                      {
                        'persistentVolumeClaim': {'claimName': 'fixture-data'},
                      },
                    ],
                  },
                },
              },
            },
          ], 'broken');
        case '/api/v1/namespaces/selected/services':
          return _page([
            {'metadata': _metadata('fixture-service', 'svc-1')},
            if (evidence) {'metadata': _metadata('unknown', 'svc-unknown')},
            if (evidence) {'metadata': _metadata('ready', 'svc-ready')},
          ]);
        case '/api/v1/namespaces/selected/endpoints/fixture-service':
          return {
            'metadata': _metadata('fixture-service', 'ep-1'),
            'subsets': [],
          };
        case '/api/v1/namespaces/selected/endpoints/ready':
          return {
            'metadata': _metadata('ready', 'ep-2'),
            'subsets': [
              {
                'addresses': [
                  {'ip': '10.0.0.1'},
                ],
              },
            ],
          };
        case '/api/v1/namespaces/selected/endpoints/unknown':
          throw const GcmException(
            GcmErrorCode.runtimeUnavailable,
            'fixture unavailable',
          );
        case '/apis/batch/v1/namespaces/selected/jobs':
          return _page(
            evidence
                ? [
                    {'metadata': _metadata('job', 'job-1')},
                  ]
                : [],
          );
        case '/apis/apps/v1/namespaces/selected/replicasets':
          return _page(
            evidence
                ? [
                    {
                      'metadata': {
                        ..._metadata('old', 'rs-1'),
                        'ownerReferences': [
                          {
                            'kind': 'Deployment',
                            'apiVersion': 'apps/v1',
                            'controller': true,
                            'name': 'scaled-down',
                            'uid': 'dep-1',
                          },
                        ],
                      },
                      'spec': {'replicas': 0},
                    },
                    {
                      'metadata': {
                        ..._metadata('stale', 'rs-stale'),
                        'ownerReferences': [
                          {
                            'kind': 'Deployment',
                            'apiVersion': 'apps/v1',
                            'controller': true,
                            'name': 'scaled-down',
                            'uid': 'old-uid',
                          },
                        ],
                      },
                      'spec': {'replicas': 0},
                    },
                  ]
                : [],
          );
        case '/api/v1/namespaces/selected/persistentvolumeclaims':
          return _page([
            {'metadata': _metadata('fixture-data', 'pvc-1')},
          ]);
        case '/api/v1/persistentvolumes':
          return _page([
            {
              'metadata': {'name': 'fixture-volume', 'uid': 'pv-1'},
              'spec': {
                'persistentVolumeReclaimPolicy': 'Delete',
                'claimRef': _metadata('fixture-data', 'pvc-1'),
              },
            },
          ]);
        case '/apis/snapshot.storage.k8s.io/v1':
          return {
            'resources': [
              {'name': 'volumesnapshots'},
            ],
          };
        case '/apis/snapshot.storage.k8s.io/v1/namespaces/selected/volumesnapshots':
          return _page([
            {
              'metadata': _metadata('fixture-snapshot', 'snapshot-1'),
              'spec': {
                'source': {'persistentVolumeClaimName': 'fixture-data'},
              },
            },
          ]);
      }
    }
    if (uri.path == '/api/v1/namespaces/selected/pods') {
      return _page([
        {
          'metadata': {
            'name': 'fixture-pod',
            'namespace': 'selected',
            'uid': 'pod-1',
          },
          'spec': {'containers': [], if (evidence) 'restartPolicy': 'Never'},
        },
      ]);
    }
    return _page([]);
  }

  @override
  void close() => closed = true;
}

Map<String, dynamic> _namespace(String uid) => {
  'metadata': {'name': 'selected', 'uid': uid},
  'status': {'phase': 'Active'},
};

Map<String, dynamic> _metadata(String name, String uid) => {
  'name': name,
  'uid': uid,
  'namespace': 'selected',
};

Map<String, dynamic> _page(List<Map<String, dynamic>> items, [String? next]) =>
    {
      'metadata': {'continue': next ?? ''},
      'items': items,
    };
