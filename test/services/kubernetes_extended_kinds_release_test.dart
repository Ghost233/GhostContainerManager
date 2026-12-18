import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/project_service.dart';

import 'project_service_test.dart' show FakeProjectCli;

void main() {
  late String path;
  late DirectoryRegistry registry;
  late _ExtendedSession session;
  late KubernetesService kube;
  late ProjectService projects;
  late DateTime now;

  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('gcm-k8s-ext-');
    addTearDown(() => dir.delete(recursive: true));
    path = await dir.resolveSymbolicLinks();
    registry = DirectoryRegistry(File('$path/registry.json'));
    await registry.registerKubernetesNamespace(
      path,
      'cluster',
      'ns-uid',
      name: 'work',
    );
    session = _ExtendedSession();
    kube = KubernetesService(
      open: () async => session,
      directoryRegistry: registry,
    );
    now = DateTime.utc(2026, 12, 18);
    final bridge = FakeContainerBridge()
      ..statusResult = BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode({'ID': 'engine'}),
        stderr: '',
      );
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    projects = ProjectService(
      cli: FakeProjectCli(),
      containerService: containers,
      imageService: images,
      cleanup: ProjectCleanup(
        containers: containers,
        images: images,
        clock: () => now,
      ),
      directoryRegistry: registry,
    );
  });

  Future<void> own(String kind, String name, String uid, String file) =>
      registry.registerKubernetesServiceOwnership(
        path,
        KubernetesServiceOwnership(
          targetId: 'cluster',
          namespaceUid: 'ns-uid',
          kind: kind,
          name: name,
          uid: uid,
          files: [file],
        ),
      );

  test('releases all 9 non-PVC kinds in dependency order, retains PVC, and never leaks Secret data', () async {
    const secretPlain = 'SUPER_SECRET_TOKEN_VALUE_12345';
    const secretB64 = 'U1VQRVJfU0VDUkVUX0JBU0U2NF85ODc2NQ==';
    final manifest = File('$path/all.yaml');
    await manifest.writeAsString('''
apiVersion: v1
kind: ConfigMap
metadata: {name: app-cfg, namespace: work}
data: {MODE: prod}
---
apiVersion: v1
kind: Secret
metadata: {name: app-sec, namespace: work}
stringData: {TOKEN: $secretPlain}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: app-data, namespace: work}
spec: {}
---
apiVersion: v1
kind: Service
metadata: {name: web-svc, namespace: work}
spec:
  selector: {app: web}
---
apiVersion: v1
kind: Service
metadata: {name: db-headless, namespace: work}
spec:
  clusterIP: None
  selector: {app: db}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: work}
spec:
  replicas: 1
  template:
    metadata: {labels: {app: web}}
    spec:
      containers:
        - name: web
          image: example.com/web:v1
          envFrom:
            - configMapRef: {name: app-cfg}
            - secretRef: {name: app-sec}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db, namespace: work}
spec:
  serviceName: db-headless
  replicas: 1
  template:
    metadata: {labels: {app: db}}
    spec:
      containers:
        - name: db
          image: example.com/db:v1
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: agent, namespace: work}
spec:
  template:
    metadata: {labels: {app: agent}}
    spec:
      containers:
        - name: agent
          image: example.com/agent:v1
          envFrom:
            - configMapRef: {name: app-cfg}
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: nightly, namespace: work}
spec:
  schedule: "0 0 * * *"
  jobTemplate:
    spec:
      template:
        spec:
          containers:
            - name: job
              image: example.com/job:v1
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: edge, namespace: work}
spec:
  tls:
    - secretName: app-sec
  rules:
    - http:
        paths:
          - path: /
            pathType: Prefix
            backend:
              service: {name: web-svc, port: {number: 80}}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: web-hpa, namespace: work}
spec:
  scaleTargetRef: {apiVersion: apps/v1, kind: Deployment, name: web}
  maxReplicas: 3
''');

    session.put('/api/v1/namespaces/work/configmaps/app-cfg', {
      'metadata': _meta('app-cfg', 'cm-uid'),
      'data': {'MODE': 'prod'},
    });
    // Unrelated system ConfigMap and Secret should never be listed or returned.
    session.put('/api/v1/namespaces/work/configmaps/kube-root-ca.crt', {
      'metadata': _meta('kube-root-ca.crt', 'sys-cm'),
      'data': {'ca.crt': 'pem'},
    });
    session.put('/api/v1/namespaces/work/secrets/app-sec', {
      'metadata': _meta('app-sec', 'sec-uid'),
      'data': {'TOKEN': secretB64},
      'stringData': {'PLAIN': secretPlain},
    });
    session.put('/api/v1/namespaces/work/secrets/unrelated-sec', {
      'metadata': _meta('unrelated-sec', 'other-sec'),
      'data': {'KEY': 'DO_NOT_READ'},
    });
    session.put('/api/v1/namespaces/work/persistentvolumeclaims/app-data', {
      'metadata': _meta('app-data', 'pvc-uid'),
      'spec': <String, dynamic>{},
      'status': {'phase': 'Pending'},
    });
    session.put('/api/v1/namespaces/work/services/web-svc', {
      'metadata': _meta('web-svc', 'svc-web-uid'),
      'spec': {
        'selector': {'app': 'web'},
      },
    });
    session.put('/api/v1/namespaces/work/services/db-headless', {
      'metadata': _meta('db-headless', 'svc-db-uid'),
      'spec': {
        'clusterIP': 'None',
        'selector': {'app': 'db'},
      },
    });
    session.put('/apis/apps/v1/namespaces/work/deployments/web', {
      'metadata': _meta('web', 'dep-uid'),
      'spec': {
        'replicas': 1,
        'template': {
          'metadata': {
            'labels': {'app': 'web'},
          },
          'spec': {
            'containers': [
              {
                'name': 'web',
                'image': 'example.com/web:v1',
                'envFrom': [
                  {
                    'configMapRef': {'name': 'app-cfg'},
                  },
                  {
                    'secretRef': {'name': 'app-sec'},
                  },
                ],
              },
            ],
          },
        },
      },
    });
    session.put('/apis/apps/v1/namespaces/work/statefulsets/db', {
      'metadata': _meta('db', 'sts-uid'),
      'spec': {
        'serviceName': 'db-headless',
        'replicas': 1,
        'template': {
          'metadata': {
            'labels': {'app': 'db'},
          },
          'spec': {
            'containers': [
              {'name': 'db', 'image': 'example.com/db:v1'},
            ],
          },
        },
      },
    });
    session.put('/apis/apps/v1/namespaces/work/controllerrevisions/db-rev', {
      'metadata': _meta(
        'db-rev',
        'sts-rev-uid',
        owners: [_owner('StatefulSet', 'db', 'sts-uid', 'apps/v1')],
      ),
    });
    session.put('/apis/apps/v1/namespaces/work/daemonsets/agent', {
      'metadata': _meta('agent', 'ds-uid'),
      'spec': {
        'template': {
          'metadata': {
            'labels': {'app': 'agent'},
          },
          'spec': {
            'containers': [
              {
                'name': 'agent',
                'image': 'example.com/agent:v1',
                'envFrom': [
                  {
                    'configMapRef': {'name': 'app-cfg'},
                  },
                ],
              },
            ],
          },
        },
      },
    });
    session.put('/apis/apps/v1/namespaces/work/controllerrevisions/agent-rev', {
      'metadata': _meta(
        'agent-rev',
        'ds-rev-uid',
        owners: [_owner('DaemonSet', 'agent', 'ds-uid', 'apps/v1')],
      ),
    });
    session.put('/api/v1/namespaces/work/pods/agent-pod', {
      'metadata': _meta(
        'agent-pod',
        'ds-pod-uid',
        owners: [_owner('DaemonSet', 'agent', 'ds-uid', 'apps/v1')],
      ),
      'spec': {'containers': []},
    });
    session.put('/apis/batch/v1/namespaces/work/cronjobs/nightly', {
      'metadata': _meta('nightly', 'cj-uid'),
      'spec': {
        'schedule': '0 0 * * *',
        'jobTemplate': {
          'spec': {
            'template': {
              'spec': {
                'containers': [
                  {'name': 'job', 'image': 'example.com/job:v1'},
                ],
              },
            },
          },
        },
      },
    });
    session.put('/apis/batch/v1/namespaces/work/jobs/nightly-done', {
      'metadata': _meta(
        'nightly-done',
        'job-done-uid',
        owners: [_owner('CronJob', 'nightly', 'cj-uid', 'batch/v1')],
      ),
      'spec': {
        'template': {
          'spec': {'containers': []},
        },
      },
      'status': {
        'completionTime': '2026-12-18T00:01:00Z',
        'conditions': [
          {'type': 'Complete', 'status': 'True'},
        ],
      },
    });
    session.put('/apis/networking.k8s.io/v1/namespaces/work/ingresses/edge', {
      'metadata': _meta('edge', 'ing-uid'),
      'spec': {
        'tls': [
          {'secretName': 'app-sec'},
        ],
        'rules': [
          {
            'http': {
              'paths': [
                {
                  'backend': {
                    'service': {
                      'name': 'web-svc',
                      'port': {'number': 80},
                    },
                  },
                },
              ],
            },
          },
        ],
      },
    });
    session.put(
      '/apis/autoscaling/v2/namespaces/work/horizontalpodautoscalers/web-hpa',
      {
        'metadata': _meta('web-hpa', 'hpa-uid'),
        'spec': {
          'scaleTargetRef': {
            'apiVersion': 'apps/v1',
            'kind': 'Deployment',
            'name': 'web',
          },
          'maxReplicas': 3,
        },
      },
    );

    for (final (kind, name, uid) in const [
      ('ConfigMap', 'app-cfg', 'cm-uid'),
      ('Secret', 'app-sec', 'sec-uid'),
      ('PersistentVolumeClaim', 'app-data', 'pvc-uid'),
      ('Service', 'web-svc', 'svc-web-uid'),
      ('Service', 'db-headless', 'svc-db-uid'),
      ('Deployment', 'web', 'dep-uid'),
      ('StatefulSet', 'db', 'sts-uid'),
      ('DaemonSet', 'agent', 'ds-uid'),
      ('CronJob', 'nightly', 'cj-uid'),
      ('Ingress', 'edge', 'ing-uid'),
      ('HorizontalPodAutoscaler', 'web-hpa', 'hpa-uid'),
    ]) {
      await own(kind, name, uid, manifest.path);
    }

    final plan = await projects.planWorkspaceRelease(
      path: path,
      kubernetes: kube,
    );
    final encodedPlan = jsonEncode(plan);
    expect(encodedPlan, isNot(contains(secretPlain)));
    expect(encodedPlan, isNot(contains(secretB64)));
    expect(encodedPlan, isNot(contains('DO_NOT_READ')));
    expect(encodedPlan, isNot(contains('kube-root-ca.crt')));
    expect(
      session.requestedPaths.where(
        (p) => p.startsWith('/api/v1/namespaces/work/secrets?'),
      ),
      isEmpty,
    );

    final candidates = (plan['candidates'] as List)
        .cast<Map<Object?, Object?>>();
    final candidateIds = candidates.map((row) => row['id'] as String).toSet();
    expect(candidateIds, {
      'kubernetes:hpa-uid',
      'kubernetes:ing-uid',
      'kubernetes:dep-uid',
      'kubernetes:sts-uid',
      'kubernetes:ds-uid',
      'kubernetes:cj-uid',
      'kubernetes:svc-web-uid',
      'kubernetes:svc-db-uid',
      'kubernetes:cm-uid',
      'kubernetes:sec-uid',
    });
    for (final row in candidates) {
      expect(row['action'], 'drainAndDeleteKubernetesObject');
    }

    Map<Object?, Object?> byId(String id) =>
        candidates.singleWhere((row) => row['id'] == id);
    expect(byId('kubernetes:hpa-uid')['dependsOn'], isEmpty);
    expect(byId('kubernetes:ing-uid')['dependsOn'], isEmpty);
    expect(
      byId('kubernetes:dep-uid')['dependsOn'],
      unorderedEquals(['kubernetes:hpa-uid', 'kubernetes:ing-uid']),
    );
    expect(
      byId('kubernetes:svc-web-uid')['dependsOn'],
      unorderedEquals(['kubernetes:dep-uid', 'kubernetes:ing-uid']),
    );
    expect(byId('kubernetes:svc-db-uid')['dependsOn'], ['kubernetes:sts-uid']);
    expect(
      byId('kubernetes:cm-uid')['dependsOn'],
      unorderedEquals(['kubernetes:dep-uid', 'kubernetes:ds-uid']),
    );
    expect(
      byId('kubernetes:sec-uid')['dependsOn'],
      unorderedEquals(['kubernetes:dep-uid', 'kubernetes:ing-uid']),
    );

    // PVC is retained with workspace ownership and persistentData reason.
    final retainedPvc = (plan['retained'] as List)
        .cast<Map<Object?, Object?>>()
        .singleWhere((row) => row['identity'] == 'pvc-uid');
    expect(retainedPvc['ownership'], 'workspace');
    expect(retainedPvc['reason'], 'persistentData');
    expect(retainedPvc['dataEffect'], 'mayAffectPersistentData');

    // Single-pass execution deletes all 10 non-PVC candidates in valid order.
    final result = await projects.executeProjectCleanup(
      path: path,
      planId: plan['planId'] as String,
      approved: candidateIds.toList().reversed.toList(),
    );
    expect(result['skipped'], isEmpty, reason: '$result');
    expect(result['failed'], isEmpty, reason: '$result');
    final deleted = (result['deleted'] as List).cast<String>();
    expect(deleted.toSet(), candidateIds);
    expect(
      session.objects.containsKey(
        '/api/v1/namespaces/work/persistentvolumeclaims/app-data',
      ),
      isTrue,
    );

    // Every submitted DELETE path passes LocalKubernetes's strict allowlist.
    for (final (deletePath, uid, rv) in session.deleted) {
      expect(
        kubernetesReleaseDeleteOptions(deletePath, uid, rv)['kind'],
        'DeleteOptions',
      );
    }

    // Check topological ordering in deleted list.
    int pos(String id) => deleted.indexOf(id);
    expect(pos('kubernetes:hpa-uid'), lessThan(pos('kubernetes:dep-uid')));
    expect(pos('kubernetes:ing-uid'), lessThan(pos('kubernetes:dep-uid')));
    expect(pos('kubernetes:dep-uid'), lessThan(pos('kubernetes:svc-web-uid')));
    expect(pos('kubernetes:sts-uid'), lessThan(pos('kubernetes:svc-db-uid')));
    expect(pos('kubernetes:dep-uid'), lessThan(pos('kubernetes:cm-uid')));
    expect(pos('kubernetes:ds-uid'), lessThan(pos('kubernetes:cm-uid')));
    expect(pos('kubernetes:dep-uid'), lessThan(pos('kubernetes:sec-uid')));
    expect(pos('kubernetes:ing-uid'), lessThan(pos('kubernetes:sec-uid')));

    final encodedResult = jsonEncode(result);
    expect(encodedResult, isNot(contains(secretPlain)));
    expect(encodedResult, isNot(contains(secretB64)));
    final records = await projects.retainedCleanupRecords(path);
    expect(
      jsonEncode(records.map((r) => r.toJson()).toList()),
      isNot(contains(secretPlain)),
    );
  });

  test('fails closed for unsafe storage, active CronJob, unregistered consumers, and transitive retention', () async {
    final manifest = File('$path/unsafe.yaml');
    await manifest.writeAsString('''
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db-vct, namespace: work}
spec:
  serviceName: db-vct
  replicas: 1
  volumeClaimTemplates:
    - metadata: {name: data}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db-del, namespace: work}
spec:
  serviceName: db-del
  replicas: 1
  persistentVolumeClaimRetentionPolicy:
    whenDeleted: Delete
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: busy-cron, namespace: work}
spec: {schedule: "* * * * *"}
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: ephem-cron, namespace: work}
spec: {schedule: "* * * * *"}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: shared-cm, namespace: work}
---
apiVersion: v1
kind: Secret
metadata: {name: sa-sec, namespace: work}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: bound-del, namespace: work}
spec: {volumeName: pv-del}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: ext-ing, namespace: work}
spec:
  defaultBackend:
    service: {name: ext-svc, port: {number: 80}}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: ext-hpa, namespace: work}
spec:
  scaleTargetRef: {kind: Deployment, name: ext-dep}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: scaled-by-ext, namespace: work}
spec: {replicas: 1}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: blocked-hpa, namespace: work}
spec:
  scaleTargetRef: {kind: Deployment, name: chain-dep}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: chain-dep, namespace: work}
spec: {replicas: 1}
---
apiVersion: v1
kind: ConfigMap
metadata: {name: chain-cm, namespace: work}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: db-vct-hpa, namespace: work}
spec:
  scaleTargetRef: {kind: StatefulSet, name: db-vct}
---
apiVersion: v1
kind: Service
metadata: {name: shared-svc, namespace: work}
spec:
  selector: {app: shared}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: shared-ing, namespace: work}
spec:
  tls:
    - secretName: shared-tls
  defaultBackend:
    service: {name: shared-svc, port: {number: 80}}
---
apiVersion: v1
kind: Secret
metadata: {name: shared-tls, namespace: work}
---
apiVersion: v1
kind: Service
metadata: {name: manual-ep-svc, namespace: work}
spec:
  selector: {app: manual}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: manual-ep-ing, namespace: work}
spec:
  defaultBackend:
    service: {name: manual-ep-svc, port: {number: 80}}
''');

    session.put('/apis/apps/v1/namespaces/work/statefulsets/db-vct', {
      'metadata': _meta('db-vct', 'sts-vct'),
      'spec': {
        'replicas': 1,
        'volumeClaimTemplates': [
          {
            'metadata': {'name': 'data'},
          },
        ],
      },
    });
    session.put('/apis/apps/v1/namespaces/work/statefulsets/db-del', {
      'metadata': _meta('db-del', 'sts-del'),
      'spec': {
        'replicas': 1,
        'persistentVolumeClaimRetentionPolicy': {'whenDeleted': 'Delete'},
      },
    });
    session.put('/apis/batch/v1/namespaces/work/cronjobs/busy-cron', {
      'metadata': _meta('busy-cron', 'cj-busy'),
      'spec': {'schedule': '* * * * *'},
    });
    session.put('/apis/batch/v1/namespaces/work/jobs/busy-cron-1', {
      'metadata': _meta(
        'busy-cron-1',
        'job-busy',
        owners: [_owner('CronJob', 'busy-cron', 'cj-busy', 'batch/v1')],
      ),
      'status': {'active': 1},
    });
    session.put('/apis/batch/v1/namespaces/work/cronjobs/ephem-cron', {
      'metadata': _meta('ephem-cron', 'cj-ephem'),
      'spec': {
        'schedule': '* * * * *',
        'jobTemplate': {
          'spec': {
            'template': {
              'spec': {
                'volumes': [
                  {'name': 'scratch', 'ephemeral': <String, dynamic>{}},
                ],
              },
            },
          },
        },
      },
    });
    session.put('/api/v1/namespaces/work/configmaps/shared-cm', {
      'metadata': _meta('shared-cm', 'cm-shared'),
    });
    session.put('/api/v1/namespaces/work/pods/unregistered-reader', {
      'metadata': _meta('unregistered-reader', 'pod-reader'),
      'spec': {
        'containers': [
          {
            'name': 'c',
            'image': 'busybox',
            'envFrom': [
              {
                'configMapRef': {'name': 'shared-cm'},
              },
            ],
          },
        ],
      },
    });
    session.put('/api/v1/namespaces/work/secrets/sa-sec', {
      'metadata': _meta('sa-sec', 'sec-sa'),
    });
    session.put('/api/v1/namespaces/work/serviceaccounts/default', {
      'metadata': _meta('default', 'sa-default'),
      'imagePullSecrets': [
        {'name': 'sa-sec'},
      ],
    });
    session.coreResources.add({
      'name': 'serviceaccounts',
      'kind': 'ServiceAccount',
      'namespaced': true,
      'verbs': ['list', 'get'],
    });
    session.put('/api/v1/namespaces/work/persistentvolumeclaims/bound-del', {
      'metadata': _meta('bound-del', 'pvc-del'),
      'spec': {'volumeName': 'pv-del'},
      'status': {'phase': 'Bound'},
    });
    session.put('/api/v1/persistentvolumes/pv-del', {
      'metadata': {
        'name': 'pv-del',
        'uid': 'pv-del-uid',
        'resourceVersion': '1',
      },
      'spec': {
        'persistentVolumeReclaimPolicy': 'Delete',
        'claimRef': {
          'name': 'bound-del',
          'uid': 'pvc-del',
          'namespace': 'work',
        },
      },
    });
    session.put('/api/v1/namespaces/work/services/ext-svc', {
      'metadata': _meta('ext-svc', 'svc-ext'),
      'spec': {
        'selector': {'app': 'ext'},
      },
    });
    session.put(
      '/apis/networking.k8s.io/v1/namespaces/work/ingresses/ext-ing',
      {
        'metadata': _meta('ext-ing', 'ing-ext'),
        'spec': {
          'defaultBackend': {
            'service': {
              'name': 'ext-svc',
              'port': {'number': 80},
            },
          },
        },
      },
    );
    session.put('/apis/apps/v1/namespaces/work/deployments/ext-dep', {
      'metadata': _meta('ext-dep', 'dep-ext'),
      'spec': {'replicas': 1},
    });
    session.put(
      '/apis/autoscaling/v2/namespaces/work/horizontalpodautoscalers/ext-hpa',
      {
        'metadata': _meta('ext-hpa', 'hpa-ext'),
        'spec': {
          'scaleTargetRef': {'kind': 'Deployment', 'name': 'ext-dep'},
        },
      },
    );
    session.put('/apis/apps/v1/namespaces/work/deployments/scaled-by-ext', {
      'metadata': _meta('scaled-by-ext', 'dep-sbe'),
      'spec': {'replicas': 1},
    });
    session.put(
      '/apis/autoscaling/v2/namespaces/work/horizontalpodautoscalers/unreg-hpa',
      {
        'metadata': _meta('unreg-hpa', 'hpa-unreg'),
        'spec': {
          'scaleTargetRef': {'kind': 'Deployment', 'name': 'scaled-by-ext'},
        },
      },
    );
    // Transitive chain: blocked-hpa (terminating) -> chain-dep -> chain-cm.
    session.put(
      '/apis/autoscaling/v2/namespaces/work/horizontalpodautoscalers/blocked-hpa',
      {
        'metadata': {
          ..._meta('blocked-hpa', 'hpa-blocked'),
          'deletionTimestamp': '2026-12-18T00:00:00Z',
        },
        'spec': {
          'scaleTargetRef': {'kind': 'Deployment', 'name': 'chain-dep'},
        },
      },
    );
    session.put('/apis/apps/v1/namespaces/work/deployments/chain-dep', {
      'metadata': _meta('chain-dep', 'dep-chain'),
      'spec': {
        'replicas': 1,
        'template': {
          'spec': {
            'containers': [
              {
                'name': 'c',
                'image': 'example.com/c:v1',
                'envFrom': [
                  {
                    'configMapRef': {'name': 'chain-cm'},
                  },
                ],
              },
            ],
          },
        },
      },
    });
    session.put('/api/v1/namespaces/work/configmaps/chain-cm', {
      'metadata': _meta('chain-cm', 'cm-chain'),
    });
    // Co-retention: HPA targeting retained StatefulSet, Ingress + TLS Secret
    // targeting shared Service, and Ingress targeting Service with manual Endpoints.
    session.put(
      '/apis/autoscaling/v2/namespaces/work/horizontalpodautoscalers/db-vct-hpa',
      {
        'metadata': _meta('db-vct-hpa', 'hpa-db-vct'),
        'spec': {
          'scaleTargetRef': {'kind': 'StatefulSet', 'name': 'db-vct'},
        },
      },
    );
    session.put('/api/v1/namespaces/work/pods/unreg-shared-pod', {
      'metadata': {
        ..._meta('unreg-shared-pod', 'pod-unreg-shared'),
        'labels': {'app': 'shared'},
      },
    });
    session.put('/api/v1/namespaces/work/services/shared-svc', {
      'metadata': _meta('shared-svc', 'svc-shared'),
      'spec': {
        'selector': {'app': 'shared'},
      },
    });
    session.put(
      '/apis/networking.k8s.io/v1/namespaces/work/ingresses/shared-ing',
      {
        'metadata': _meta('shared-ing', 'ing-shared'),
        'spec': {
          'tls': [
            {'secretName': 'shared-tls'},
          ],
          'defaultBackend': {
            'service': {
              'name': 'shared-svc',
              'port': {'number': 80},
            },
          },
        },
      },
    );
    session.put('/api/v1/namespaces/work/secrets/shared-tls', {
      'metadata': {
        ..._meta('shared-tls', 'sec-shared-tls'),
        'annotations': {
          'kubectl.kubernetes.io/last-applied-configuration':
              '{"data":{"tls.key":"TOPSECRET"}}',
        },
      },
      'data': {'tls.key': 'TOPSECRET'},
    });
    session.put('/api/v1/namespaces/work/services/manual-ep-svc', {
      'metadata': _meta('manual-ep-svc', 'svc-manual-ep'),
      'spec': {
        'selector': {'app': 'manual'},
      },
    });
    session.coreResources.add({
      'name': 'endpoints',
      'kind': 'Endpoints',
      'namespaced': true,
      'verbs': ['list', 'get'],
    });
    session.put('/api/v1/namespaces/work/endpoints/manual-ep-svc', {
      'metadata': _meta('manual-ep-svc', 'ep-manual'),
      'subsets': [
        {
          'addresses': [
            {'ip': '10.0.0.9'},
          ],
        },
      ],
    });
    session.put(
      '/apis/networking.k8s.io/v1/namespaces/work/ingresses/manual-ep-ing',
      {
        'metadata': _meta('manual-ep-ing', 'ing-manual-ep'),
        'spec': {
          'defaultBackend': {
            'service': {
              'name': 'manual-ep-svc',
              'port': {'number': 80},
            },
          },
        },
      },
    );

    for (final (kind, name, uid) in const [
      ('StatefulSet', 'db-vct', 'sts-vct'),
      ('StatefulSet', 'db-del', 'sts-del'),
      ('CronJob', 'busy-cron', 'cj-busy'),
      ('CronJob', 'ephem-cron', 'cj-ephem'),
      ('ConfigMap', 'shared-cm', 'cm-shared'),
      ('Secret', 'sa-sec', 'sec-sa'),
      ('PersistentVolumeClaim', 'bound-del', 'pvc-del'),
      ('Ingress', 'ext-ing', 'ing-ext'),
      ('HorizontalPodAutoscaler', 'ext-hpa', 'hpa-ext'),
      ('Deployment', 'scaled-by-ext', 'dep-sbe'),
      ('HorizontalPodAutoscaler', 'blocked-hpa', 'hpa-blocked'),
      ('Deployment', 'chain-dep', 'dep-chain'),
      ('ConfigMap', 'chain-cm', 'cm-chain'),
      ('HorizontalPodAutoscaler', 'db-vct-hpa', 'hpa-db-vct'),
      ('Service', 'shared-svc', 'svc-shared'),
      ('Ingress', 'shared-ing', 'ing-shared'),
      ('Secret', 'shared-tls', 'sec-shared-tls'),
      ('Service', 'manual-ep-svc', 'svc-manual-ep'),
      ('Ingress', 'manual-ep-ing', 'ing-manual-ep'),
    ]) {
      await own(kind, name, uid, manifest.path);
    }

    final report = await kube.assessKubernetesWorkspaceRelease(path);
    expect(report.candidates, isEmpty, reason: '${report.candidates}');

    List<Object?> reasonsOf(String uid) =>
        (report.retained.singleWhere((row) => row['identity'] == uid)['reasons']
            as List<Object?>);
    expect(reasonsOf('sts-vct'), contains('statefulStorageCascadeUnverified'));
    expect(reasonsOf('sts-del'), contains('statefulStorageCascadeUnverified'));
    expect(reasonsOf('cj-busy'), contains('workspaceInUse'));
    expect(reasonsOf('cj-ephem'), contains('storageCascadeUnverified'));
    expect(reasonsOf('cm-shared'), contains('referencedByWorkload'));
    expect(reasonsOf('sec-sa'), contains('referencedByWorkload'));
    expect(
      reasonsOf('pvc-del'),
      containsAll(['persistentData', 'storageCascadeUnverified']),
    );
    expect(reasonsOf('ing-ext'), contains('sharedService'));
    expect(reasonsOf('hpa-ext'), contains('externalController'));
    expect(reasonsOf('dep-sbe'), contains('externalController'));
    expect(reasonsOf('hpa-blocked'), contains('terminating'));
    expect(reasonsOf('dep-chain'), contains('dependentKubernetesObject'));
    expect(reasonsOf('cm-chain'), contains('dependentKubernetesObject'));
    expect(reasonsOf('hpa-db-vct'), contains('dependentKubernetesObject'));
    expect(reasonsOf('svc-shared'), contains('sharedService'));
    expect(reasonsOf('ing-shared'), contains('dependentKubernetesObject'));
    expect(reasonsOf('sec-shared-tls'), contains('dependentKubernetesObject'));
    expect(reasonsOf('svc-manual-ep'), contains('dependentEndpoints'));
    expect(reasonsOf('ing-manual-ep'), contains('dependentKubernetesObject'));
    expect(jsonEncode(report.retained), isNot(contains('TOPSECRET')));
  });

  test('pauses and resumes StatefulSet (scale-to-0) and CronJob (suspend), skips DaemonSet', () async {
    final manifest = File('$path/power.yaml');
    await manifest.writeAsString('''
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db, namespace: work}
spec: {replicas: 2}
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: nightly, namespace: work}
spec: {schedule: "0 0 * * *"}
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: agent, namespace: work}
spec: {}
''');
    session.put('/apis/apps/v1/namespaces/work/statefulsets/db', {
      'metadata': {..._meta('db', 'sts-uid'), 'generation': 1},
      'spec': <String, dynamic>{'replicas': 2},
      'status': <String, dynamic>{'observedGeneration': 1, 'replicas': 2},
    });
    session.put('/api/v1/namespaces/work/pods/db-0', {
      'metadata': _meta(
        'db-0',
        'db-pod-0',
        owners: [_owner('StatefulSet', 'db', 'sts-uid', 'apps/v1')],
      ),
      'spec': {'containers': []},
    });
    session.put('/apis/batch/v1/namespaces/work/cronjobs/nightly', {
      'metadata': {..._meta('nightly', 'cj-uid'), 'generation': 1},
      'spec': <String, dynamic>{'schedule': '0 0 * * *', 'suspend': false},
    });
    session.put('/apis/apps/v1/namespaces/work/daemonsets/agent', {
      'metadata': {..._meta('agent', 'ds-uid'), 'generation': 1},
      'spec': <String, dynamic>{},
    });
    for (final (kind, name, uid) in const [
      ('StatefulSet', 'db', 'sts-uid'),
      ('CronJob', 'nightly', 'cj-uid'),
      ('DaemonSet', 'agent', 'ds-uid'),
    ]) {
      await own(kind, name, uid, manifest.path);
    }

    final pausePlan = await projects.planWorkspacePower(
      path: path,
      action: WorkspacePowerAction.pause,
      kubernetes: kube,
    );
    final pauseCandidates = (pausePlan['candidates'] as List)
        .cast<Map<Object?, Object?>>();
    expect(
      pauseCandidates.map((row) => row['id']),
      unorderedEquals(['kubernetes:sts-uid', 'kubernetes:cj-uid']),
    );
    final cjCandidate = pauseCandidates.singleWhere(
      (row) => row['id'] == 'kubernetes:cj-uid',
    );
    expect(cjCandidate['action'], 'suspendCronJob');

    final paused = await projects.executeProjectCleanup(
      path: path,
      planId: pausePlan['planId'] as String,
      approved: ['kubernetes:sts-uid', 'kubernetes:cj-uid'],
    );
    expect(paused['failed'], isEmpty, reason: '$paused');
    expect(paused['skipped'], isEmpty, reason: '$paused');
    expect(paused['changed'], hasLength(2));
    expect(
      (session.objects['/apis/apps/v1/namespaces/work/statefulsets/db']!['spec']
          as Map)['replicas'],
      0,
    );
    expect(
      (session.objects['/apis/batch/v1/namespaces/work/cronjobs/nightly']!['spec']
          as Map)['suspend'],
      isTrue,
    );

    final resumePlan = await projects.planWorkspacePower(
      path: path,
      action: WorkspacePowerAction.resume,
      kubernetes: kube,
    );
    expect(
      (resumePlan['candidates'] as List).cast<Map>().map((row) => row['id']),
      unorderedEquals(['kubernetes:sts-uid', 'kubernetes:cj-uid']),
      reason: '$resumePlan',
    );
    final resumed = await projects.executeProjectCleanup(
      path: path,
      planId: resumePlan['planId'] as String,
      approved: ['kubernetes:sts-uid', 'kubernetes:cj-uid'],
    );
    expect(resumed['failed'], isEmpty, reason: '$resumed');
    expect(resumed['skipped'], isEmpty, reason: '$resumed');
    expect(resumed['changed'], hasLength(2));
    expect(
      (session.objects['/apis/apps/v1/namespaces/work/statefulsets/db']!['spec']
          as Map)['replicas'],
      2,
    );
    expect(
      (session.objects['/apis/batch/v1/namespaces/work/cronjobs/nightly']!['spec']
          as Map)['suspend'],
      isFalse,
    );

    // Registered HPA targeting Deployment blocks pause (even though release uses dependsOn).
    final hpaFile = File('$path/dep-hpa.yaml');
    await hpaFile.writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: work}
spec: {replicas: 1}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: web-hpa, namespace: work}
spec:
  scaleTargetRef: {kind: Deployment, name: web}
''');
    session.put('/apis/apps/v1/namespaces/work/deployments/web', {
      'metadata': {..._meta('web', 'dep-uid'), 'generation': 1},
      'spec': <String, dynamic>{'replicas': 1},
      'status': <String, dynamic>{'observedGeneration': 1, 'replicas': 1},
    });
    session.put(
      '/apis/autoscaling/v2/namespaces/work/horizontalpodautoscalers/web-hpa',
      {
        'metadata': _meta('web-hpa', 'hpa-uid'),
        'spec': {
          'scaleTargetRef': {'kind': 'Deployment', 'name': 'web'},
        },
      },
    );
    await own('Deployment', 'web', 'dep-uid', hpaFile.path);
    await own('HorizontalPodAutoscaler', 'web-hpa', 'hpa-uid', hpaFile.path);
    final hpaPause = await kube.assessKubernetesWorkspaceRelease(
      path,
      workspaceAction: WorkspacePowerAction.pause,
    );
    expect(
      hpaPause.candidates.where((row) => row['identity'] == 'dep-uid'),
      isEmpty,
    );
    expect(
      hpaPause.retained.singleWhere(
        (row) => row['identity'] == 'dep-uid',
      )['reasons'],
      contains('externalController'),
    );

    // Already-suspended CronJob is retained with scaledZero on pause.
    (session.objects['/apis/batch/v1/namespaces/work/cronjobs/nightly']!['spec']
            as Map)['suspend'] =
        true;
    final suspendedPause = await kube.assessKubernetesWorkspaceRelease(
      path,
      workspaceAction: WorkspacePowerAction.pause,
    );
    expect(
      suspendedPause.retained.singleWhere(
        (row) => row['identity'] == 'cj-uid',
      )['reason'],
      'scaledZero',
    );

    // Forbidden Secret read marks unavailable and suppresses all candidates.
    final secFile = File('$path/sec.yaml');
    await secFile.writeAsString(
      'apiVersion: v1\nkind: Secret\nmetadata: {name: locked, namespace: work}\n',
    );
    await own('Secret', 'locked', 'sec-locked', secFile.path);
    session.deniedPaths.add('/api/v1/namespaces/work/secrets/locked');
    final deniedReport = await kube.assessKubernetesWorkspaceRelease(path);
    expect(deniedReport.candidates, isEmpty);
    expect(
      deniedReport.unavailable,
      contains(containsPair('reference', 'Secret')),
    );
  });
}

Map<String, dynamic> _meta(
  String name,
  String uid, {
  List<Map<String, Object>> owners = const [],
}) => {
  'namespace': 'work',
  'name': name,
  'uid': uid,
  'resourceVersion': '1',
  if (owners.isNotEmpty) 'ownerReferences': owners,
};

Map<String, Object> _owner(
  String kind,
  String name,
  String uid,
  String apiVersion,
) => {
  'kind': kind,
  'name': name,
  'uid': uid,
  'apiVersion': apiVersion,
  'controller': true,
};

class _ExtendedSession
    implements KubernetesReleaseDeleteSession, KubernetesPreviewSession {
  final Map<String, Map<String, dynamic>> objects = {};
  final List<Map<String, Object?>> coreResources = [];
  final Set<String> deniedPaths = {};
  final List<String> requestedPaths = [];
  final List<(String, String, String)> deleted = [];

  @override
  final target = KubernetesTarget(
    context: 'fake',
    server: Uri.parse('https://127.0.0.1:6443'),
    id: 'cluster',
  );

  void put(String path, Map<String, dynamic> body) {
    objects[path] = body;
  }

  @override
  void close() {}

  @override
  Future<Map<String, dynamic>> get(String path) async {
    requestedPaths.add(path);
    final uri = Uri.parse(path);
    final clean = uri.path;
    if (clean == '/api/v1/namespaces/work') {
      return {
        'metadata': {'name': 'work', 'uid': 'ns-uid'},
        'status': {'phase': 'Active'},
      };
    }
    if (clean == '/api/v1/namespaces') {
      return {
        'metadata': <String, dynamic>{},
        'items': [
          {
            'metadata': {'name': 'work', 'uid': 'ns-uid'},
            'status': {'phase': 'Active'},
          },
        ],
      };
    }
    if (deniedPaths.contains(clean)) {
      throw GcmException(GcmErrorCode.permissionDenied, 'forbidden: $clean');
    }
    if (clean == '/apis') {
      return {
        'groups': [
          {
            'name': 'apps',
            'versions': [
              {'groupVersion': 'apps/v1'},
            ],
          },
        ],
      };
    }
    if (clean == '/apis/apps/v1') {
      return {
        'resources': [
          {
            'name': 'controllerrevisions',
            'kind': 'ControllerRevision',
            'namespaced': true,
            'verbs': ['list', 'get'],
          },
        ],
      };
    }
    if (clean == '/api/v1') return {'resources': coreResources};
    if (uri.queryParameters.containsKey('limit')) {
      final prefix = '$clean/';
      return {
        'metadata': <String, dynamic>{},
        'items': [
          for (final entry in objects.entries)
            if (entry.key.startsWith(prefix) &&
                !entry.key.substring(prefix.length).contains('/'))
              entry.value,
        ],
      };
    }
    if (objects[clean] case final found?) return found;
    throw GcmException(GcmErrorCode.notFound, 'not found: $clean');
  }

  @override
  Future<Map<String, dynamic>> patchPreviewDeployment(
    String path,
    Map<String, dynamic> body,
  ) async {
    final existing = objects[path];
    if (existing == null) {
      throw const GcmException(GcmErrorCode.notFound, 'missing');
    }
    final meta = existing['metadata'] as Map<String, dynamic>;
    final patchMeta = body['metadata'] as Map<String, dynamic>;
    if (patchMeta['uid'] != meta['uid'] ||
        patchMeta['resourceVersion'] != meta['resourceVersion']) {
      throw const GcmException(GcmErrorCode.conflict, 'version mismatch');
    }
    final nextGen = (meta['generation'] as int) + 1;
    meta['generation'] = nextGen;
    meta['resourceVersion'] =
        '${int.parse(meta['resourceVersion'] as String) + 1}';
    final spec = existing['spec'] as Map<String, dynamic>;
    final patchSpec = body['spec'] as Map<String, dynamic>;
    if (patchSpec.containsKey('replicas')) {
      final replicas = patchSpec['replicas'] as int;
      spec['replicas'] = replicas;
      existing['status'] = <String, dynamic>{
        'observedGeneration': nextGen,
        'replicas': replicas,
        'readyReplicas': 0,
      };
      if (replicas == 0) {
        objects.removeWhere((k, v) {
          if (!k.startsWith('/api/v1/namespaces/work/pods/')) return false;
          final owners = (v['metadata'] as Map)['ownerReferences'] as List?;
          return owners?.any((o) => (o as Map)['uid'] == meta['uid']) ?? false;
        });
      }
    }
    if (patchSpec.containsKey('suspend')) {
      spec['suspend'] = patchSpec['suspend'];
    }
    return existing;
  }

  @override
  Future<void> deleteReleaseObject(
    String path,
    String uid,
    String resourceVersion,
  ) async {
    deleted.add((path, uid, resourceVersion));
    final existing = objects.remove(path);
    if (existing == null) {
      throw const GcmException(GcmErrorCode.notFound, 'missing');
    }
    final meta = existing['metadata'] as Map<String, dynamic>;
    if (meta['uid'] != uid || meta['resourceVersion'] != resourceVersion) {
      throw const GcmException(GcmErrorCode.conflict, 'precondition failed');
    }
    // Simulate foreground GC removing owned descendants.
    final removedUids = <String>{uid};
    var changed = true;
    while (changed) {
      changed = false;
      final toRemove = <String>[];
      for (final entry in objects.entries) {
        final owners =
            (entry.value['metadata'] as Map)['ownerReferences'] as List?;
        if (owners != null &&
            owners.any((o) => removedUids.contains((o as Map)['uid']))) {
          toRemove.add(entry.key);
          removedUids.add((entry.value['metadata'] as Map)['uid'] as String);
        }
      }
      for (final key in toRemove) {
        objects.remove(key);
        changed = true;
      }
    }
  }
}
