import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_project_config.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/kubernetes_test_run.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart'
    show WorkspacePowerAction;
import 'package:yaml/yaml.dart';

class _FakeManageSession
    implements
        KubernetesWriteSession,
        KubernetesLogSession,
        KubernetesPreviewSession,
        KubernetesReleaseDeleteSession,
        KubernetesResourceManageSession {
  _FakeManageSession({required this.targetId});

  final String targetId;
  @override
  final String defaultNamespace = 'work';
  final Map<String, Map<String, dynamic>> objects = {};
  final Map<String, List<Map<String, dynamic>>> lists = {};
  final Map<String, String> logs = {};
  final List<String> logPaths = [];
  final List<String> deletedPaths = [];
  final List<({String path, Map<String, dynamic> body})> patched = [];
  GcmException? nextPatchError;

  @override
  KubernetesTarget get target => KubernetesTarget(
    context: 'fake-local',
    server: Uri.parse('https://127.0.0.1:16443'),
    id: targetId,
  );

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final clean = Uri.parse(path).path;
    if (objects.containsKey(clean)) return objects[clean]!;
    if (clean == '/api/v1/namespaces' && !lists.containsKey(clean)) {
      final ns = objects['/api/v1/namespaces/work'];
      return {
        'metadata': <String, dynamic>{},
        'items': ns == null ? const <Map<String, dynamic>>[] : [ns],
      };
    }
    if (lists.containsKey(clean)) {
      return {'metadata': <String, dynamic>{}, 'items': lists[clean]!};
    }
    if (clean == '/apis') return {'groups': const []};
    if (clean == '/api/v1') return {'resources': const []};
    if (clean.startsWith('/api/') || clean.startsWith('/apis/')) {
      final parts = Uri.parse(clean).pathSegments;
      if (parts.contains('namespaces') && parts.last != 'namespaces') {
        if (parts.length == 4 && parts[2] == 'namespaces') {
          throw const GcmException(GcmErrorCode.notFound, 'not found');
        }
        return {'metadata': <String, dynamic>{}, 'items': const []};
      }
    }
    throw const GcmException(GcmErrorCode.notFound, 'not found');
  }

  @override
  Future<String> readLog(String path) async {
    logPaths.add(path);
    return logs[path] ?? 'pod log line';
  }

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async => body;

  @override
  Future<Map<String, dynamic>> apply(
    String path,
    Map<String, dynamic> body,
  ) async => body;

  @override
  Future<Map<String, dynamic>> patchPreviewDeployment(
    String path,
    Map<String, dynamic> body,
  ) => patchResource(path, body);

  @override
  Future<Map<String, dynamic>> patchResource(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (nextPatchError != null) {
      final err = nextPatchError!;
      nextPatchError = null;
      throw err;
    }
    patched.add((path: path, body: body));
    final current = Map<String, dynamic>.from(objects[path] ?? {});
    final meta = Map<String, dynamic>.from((current['metadata'] as Map?) ?? {});
    meta['resourceVersion'] = '99';
    meta['generation'] = ((meta['generation'] as int?) ?? 1) + 1;
    final spec = Map<String, dynamic>.from((current['spec'] as Map?) ?? {});
    if (body['spec'] is Map) {
      spec.addAll((body['spec'] as Map).cast<String, dynamic>());
    }
    final updated = {...current, 'metadata': meta, 'spec': spec};
    objects[path] = updated;
    return updated;
  }

  @override
  Future<void> deleteReleaseObject(
    String path,
    String uid,
    String resourceVersion,
  ) async {
    deletedPaths.add(path);
    objects.remove(path);
  }

  @override
  Future<void> deleteResourceObject(
    String path,
    String uid,
    String resourceVersion, {
    String propagationPolicy = 'Background',
  }) async {
    deletedPaths.add(path);
    objects.remove(path);
  }

  @override
  void close() {}
}

class _TestRegistry extends DirectoryRegistry {
  _TestRegistry(super.storage);

  final List<({String group, String directory})> unbound = [];
  final List<String> deletedGroups = [];
  final List<({String directory, String? targetId, String? namespaceUid})>
  unregisteredStale = [];
  bool returnRemoved = true;

  @override
  Future<bool> removeJointTestMember({
    required String group,
    required String directory,
  }) async {
    unbound.add((group: group, directory: directory));
    return returnRemoved;
  }

  @override
  Future<bool> deleteJointTestGroup(String group) async {
    deletedGroups.add(group);
    return returnRemoved;
  }

  @override
  Future<bool> unregisterStaleKubernetesNamespace(
    String directory, {
    String? targetId,
    String? namespaceUid,
  }) async {
    unregisteredStale.add((
      directory: directory,
      targetId: targetId,
      namespaceUid: namespaceUid,
    ));
    return returnRemoved;
  }
}

Future<({String caPem, String certPem, String keyPem})> _generateSelfSignedPem(
  Directory dir,
) async {
  final keyFile = File('${dir.path}/key.pem');
  final certFile = File('${dir.path}/cert.pem');
  final confFile = await File('${dir.path}/openssl.cnf').writeAsString('''
[req]
distinguished_name = req_distinguished_name
x509_extensions = v3_req
prompt = no
[req_distinguished_name]
CN = localhost
[v3_req]
basicConstraints = critical, CA:TRUE
keyUsage = critical, digitalSignature, keyEncipherment, keyCertSign
extendedKeyUsage = serverAuth
subjectAltName = @alt_names
[alt_names]
DNS.1 = localhost
IP.1 = 127.0.0.1
IP.2 = ::1
''');
  final result = await Process.run('/usr/bin/openssl', [
    'req',
    '-x509',
    '-newkey',
    'rsa:2048',
    '-keyout',
    keyFile.path,
    '-out',
    certFile.path,
    '-days',
    '1',
    '-nodes',
    '-config',
    confFile.path,
  ]);
  if (result.exitCode != 0) {
    throw StateError('openssl failed: ${result.stderr}');
  }
  return (
    caPem: await certFile.readAsString(),
    certPem: await certFile.readAsString(),
    keyPem: await keyFile.readAsString(),
  );
}

void main() {
  test(
    'K8S-02: rejected test run does not block workspace release or pause',
    () async {
      final dir = await Directory.systemTemp.createTemp('gcm-k8s02-');
      addTearDown(() => dir.delete(recursive: true));
      final registry = DirectoryRegistry(File('${dir.path}/registry.json'));
      final workspace = await registry.canonicalPath(dir.path);
      final manifest = await File('$workspace/app.yaml').writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  namespace: work
spec:
  replicas: 1
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      containers:
        - name: web
          image: example.com/app:v1
''');
      await registry.registerKubernetesNamespace(
        workspace,
        'cluster-1',
        'ns-uid',
        name: 'work',
      );
      await registry.registerKubernetesServiceOwnership(
        workspace,
        KubernetesServiceOwnership(
          targetId: 'cluster-1',
          namespaceUid: 'ns-uid',
          kind: 'Deployment',
          name: 'app',
          uid: 'dep-uid',
          files: [manifest.path],
        ),
      );
      const runId = '0123456789abcdef0123456789abcdef';
      await registry.reserveKubernetesTestRun(
        KubernetesTestRun(
          id: runId,
          workspace: workspace,
          targetId: 'cluster-1',
          namespace: 'work',
          namespaceUid: 'ns-uid',
          jobName: 'gcm-test-$runId',
        ),
      );
      // Simulate legacy rejected=true, finished=false record.
      final rejectedRun = await registry.recordKubernetesTestSubmission(
        runId,
        rejected: true,
      );
      expect(rejectedRun.isActive, isFalse);

      final session = _FakeManageSession(targetId: 'cluster-1');
      session.objects['/api/v1/namespaces/work'] = {
        'metadata': {'name': 'work', 'uid': 'ns-uid'},
        'status': {'phase': 'Active'},
      };
      session.lists['/apis/apps/v1/namespaces/work/deployments'] = [
        {
          'metadata': {
            'name': 'app',
            'uid': 'dep-uid',
            'namespace': 'work',
            'resourceVersion': '10',
            'generation': 1,
          },
          'spec': {
            'replicas': 1,
            'selector': {
              'matchLabels': {'app': 'web'},
            },
            'template': {
              'metadata': {
                'labels': {'app': 'web'},
              },
              'spec': {
                'containers': [
                  {'name': 'web', 'image': 'example.com/app:v1'},
                ],
              },
            },
          },
          'status': {'observedGeneration': 1, 'replicas': 1},
        },
      ];
      session.objects['/apis/apps/v1/namespaces/work/deployments/app'] =
          session.lists['/apis/apps/v1/namespaces/work/deployments']!.single;
      final service = KubernetesService(
        open: () async => session,
        directoryRegistry: registry,
      );
      final report = await service.assessKubernetesWorkspaceRelease(workspace);
      expect(report.candidates, hasLength(1));
      expect(report.candidates.single['reason'], 'eligible');
      expect(report.retained.where((r) => r['kind'] == 'Deployment'), isEmpty);

      // P0-4 safety: newly owned PVC / Ingress are not emitted as B-level release candidates.
      final pvcManifest = await File('$workspace/pvc.yaml').writeAsString('''
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: data
  namespace: work
spec: {}
''');
      await registry.registerKubernetesServiceOwnership(
        workspace,
        KubernetesServiceOwnership(
          targetId: 'cluster-1',
          namespaceUid: 'ns-uid',
          kind: 'PersistentVolumeClaim',
          name: 'data',
          uid: 'pvc-uid',
          files: [pvcManifest.path],
        ),
      );
      session.lists['/api/v1/persistentvolumes'] = const [];
      session.lists['/api/v1/namespaces/work/persistentvolumeclaims'] = [
        {
          'metadata': {
            'name': 'data',
            'uid': 'pvc-uid',
            'namespace': 'work',
            'resourceVersion': '1',
          },
          'spec': <String, dynamic>{},
          'status': {'phase': 'Pending'},
        },
      ];
      final withPvc = await service.assessKubernetesWorkspaceRelease(workspace);
      expect(withPvc.candidates.map((c) => c['kind']), ['Deployment']);
    },
  );

  test('K8S-04 & K8S-05: joint test unbind/delete, listJointTestDetails, abandonTestRun, unregisterStaleWorkspaceNamespace', () async {
    final dir = await Directory.systemTemp.createTemp('gcm-k8s0405-');
    addTearDown(() => dir.delete(recursive: true));
    final registry = _TestRegistry(File('${dir.path}/registry.json'));
    final workspace = await registry.canonicalPath(dir.path);
    await registry.registerKubernetesNamespace(
      workspace,
      'cluster-1',
      'ns-uid',
      name: 'work',
    );
    const runId = 'fedcba9876543210fedcba9876543210';
    await registry.reserveKubernetesTestRun(
      KubernetesTestRun(
        id: runId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'ns-uid',
        jobName: 'gcm-test-$runId',
      ),
    );
    await registry.bindKubernetesJointTestMember(
      'joint-a',
      'cluster-1',
      JointTestMember(
        namespace: 'work',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: workspace,
        namespaceUid: 'ns-uid',
      ),
    );

    var changes = 0;
    final session = _FakeManageSession(targetId: 'cluster-1');
    final service = KubernetesService(
      open: () async => session,
      directoryRegistry: registry,
      onChanged: () => changes++,
    );

    final details = await service.listJointTestDetails();
    expect(details, hasLength(1));
    expect(details.single.name, 'joint-a');

    expect(
      await service.unbindJointTest(group: 'joint-a', directory: workspace),
      isTrue,
    );
    expect(registry.unbound.single.group, 'joint-a');
    expect(await service.deleteJointTest('joint-a'), isTrue);
    expect(registry.deletedGroups.single, 'joint-a');

    // Abandon absent job without forceStale
    final abandoned = await service.abandonTestRun(workspace, runId);
    expect(abandoned.run.finished, isTrue);
    expect(abandoned.run.cleanup, KubernetesTestCleanup.gone);
    expect(session.deletedPaths, isEmpty);

    // Unregister stale workspace namespace when cluster no longer has ns-uid
    expect(
      await service.unregisterStaleWorkspaceNamespace(
        workspace,
        targetId: 'cluster-1',
        namespaceUid: 'ns-uid',
      ),
      isTrue,
    );
    expect(registry.unregisteredStale, hasLength(1));
    expect(changes, greaterThanOrEqualTo(4));
  });

  test('K8S-06: LocalKubernetes supports localhost + Bearer tokenFile, caches session, and retries 503 GET', () async {
    LocalKubernetes.clearCache();
    addTearDown(LocalKubernetes.clearCache);
    final dir = await Directory.systemTemp.createTemp('gcm-k8s06-');
    addTearDown(() => dir.delete(recursive: true));
    final pems = await _generateSelfSignedPem(dir);
    final ctx = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(pems.certPem))
      ..usePrivateKeyBytes(utf8.encode(pems.keyPem));
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv6,
      0,
      ctx,
      v6Only: false,
    );
    addTearDown(() => server.close(force: true));

    var kubeSystemReads = 0;
    var retryPodReads = 0;
    server.listen((req) async {
      if (req.headers.value(HttpHeaders.authorizationHeader) !=
          'Bearer my-secret-token') {
        req.response.statusCode = HttpStatus.unauthorized;
        await req.response.close();
        return;
      }
      if (req.uri.path == '/api/v1/namespaces/kube-system') {
        kubeSystemReads++;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'metadata': {'name': 'kube-system', 'uid': 'local-uid-1'},
          }),
        );
        await req.response.close();
        return;
      }
      if (req.uri.path == '/api/v1/namespaces/default/pods') {
        retryPodReads++;
        if (retryPodReads <= 2) {
          req.response.statusCode = HttpStatus.serviceUnavailable;
          req.response.write('{"message":"transient"}');
          await req.response.close();
          return;
        }
        req.response.headers.contentType = ContentType.json;
        req.response.write(jsonEncode({'items': const []}));
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.notFound;
      await req.response.close();
    });

    final tokenFile = await File('${dir.path}/token')
        .writeAsString('my-secret-token\n');
    final kubeconfig = File('${dir.path}/kubeconfig');
    await kubeconfig.writeAsString('''
apiVersion: v1
kind: Config
current-context: local-dev
contexts:
  - name: local-dev
    context:
      cluster: local-dev
      user: local-user
clusters:
  - name: local-dev
    cluster:
      server: https://localhost:${server.port}
      certificate-authority-data: ${base64Encode(utf8.encode(pems.caPem))}
users:
  - name: local-user
    user:
      tokenFile: ${tokenFile.path}
''');

    final lk = LocalKubernetes(kubeconfigPath: kubeconfig.path);
    final s1 = await lk.open();
    expect(s1.target.id, 'local-uid-1');
    s1.close();
    final s2 = await lk.open();
    expect(s2.target.id, 'local-uid-1');
    // Cached: kube-system was only queried once!
    expect(kubeSystemReads, 1);

    // Retry transient 503 GET (2 retries -> succeeds on 3rd attempt)
    final pods = await s2.get('/api/v1/namespaces/default/pods');
    expect(pods['items'], isEmpty);
    expect(retryPodReads, 3);
    s2.close();
  });

  test('K8S-07 & K8S-18: expanded manifest kinds, secret redaction, scale, restart, delete, cleanupTerminalPods', () async {
    final dir = await Directory.systemTemp.createTemp('gcm-k8s0718-');
    addTearDown(() => dir.delete(recursive: true));
    final canonicalDir = await dir.resolveSymbolicLinks();
    final yamlFile = await File('$canonicalDir/stack.yaml').writeAsString('''
apiVersion: v1
kind: ConfigMap
metadata:
  name: cfg
data:
  key: val
---
apiVersion: v1
kind: Secret
metadata:
  name: sec
stringData:
  pass: s3cr3t
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: db
spec:
  replicas: 1
  selector:
    matchLabels: {app: db}
  template:
    metadata:
      labels: {app: db}
    spec:
      containers:
        - name: db
          image: postgres:16
''');
    final config = await KubernetesProjectConfig.load(canonicalDir, [
      yamlFile.path,
    ]);
    expect(config.documents.map((d) => d.kind), [
      KubernetesKind.configMap,
      KubernetesKind.secret,
      KubernetesKind.statefulSet,
    ]);

    final clusterRoleFile = await File('$canonicalDir/bad.yaml')
        .writeAsString('''
apiVersion: rbac.authorization.k8s.io/v1
kind: ClusterRole
metadata:
  name: bad
rules: []
''');
    await expectLater(
      KubernetesProjectConfig.load(canonicalDir, [clusterRoleFile.path]),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.invalidArgument,
        ),
      ),
    );

    final session = _FakeManageSession(targetId: 'cluster-1');
    session.objects['/api/v1/namespaces/work'] = {
      'metadata': {'name': 'work', 'uid': 'ns-uid'},
      'status': {'phase': 'Active'},
    };
    session.objects['/api/v1/namespaces/work/secrets/sec'] = {
      'apiVersion': 'v1',
      'kind': 'Secret',
      'metadata': {'name': 'sec', 'uid': 'sec-uid', 'namespace': 'work'},
      'data': {'token': 'YWJj'},
      'stringData': {'pass': 's3cr3t'},
    };
    session.objects['/apis/apps/v1/namespaces/work/deployments/web'] = {
      'metadata': {
        'name': 'web',
        'uid': 'web-uid',
        'namespace': 'work',
        'resourceVersion': '5',
      },
      'spec': {'replicas': 1},
    };
    session.lists['/api/v1/namespaces/work/pods'] = [
      {
        'metadata': {
          'name': 'done-pod',
          'uid': 'pod-done',
          'namespace': 'work',
          'resourceVersion': '11',
        },
        'status': {'phase': 'Succeeded'},
      },
      {
        'metadata': {
          'name': 'running-pod',
          'uid': 'pod-run',
          'namespace': 'work',
          'resourceVersion': '12',
        },
        'status': {'phase': 'Running'},
      },
    ];
    final service = KubernetesService(open: () async => session);

    final secret = await service.readResource(
      kind: KubernetesKind.secret,
      namespace: 'work',
      name: 'sec',
    );
    expect((secret.resource['data'] as Map)['token'], '[REDACTED]');
    expect((secret.resource['stringData'] as Map)['pass'], '[REDACTED]');

    await service.scaleWorkload(
      kind: KubernetesKind.deployment,
      namespace: 'work',
      name: 'web',
      replicas: 3,
      uid: 'web-uid',
      resourceVersion: '5',
    );
    expect(session.patched.last.body['spec'], {'replicas': 3});

    await service.rolloutRestartWorkload(
      kind: KubernetesKind.deployment,
      namespace: 'work',
      name: 'web',
      uid: 'web-uid',
      resourceVersion: '99',
    );
    expect(
      ((session.patched.last.body['spec'] as Map)['template']
          as Map)['metadata'],
      isNotNull,
    );

    final preview = await service.cleanupTerminalPods(
      namespace: 'work',
      dryRun: true,
    );
    expect(preview.candidates.map((c) => c.uid), ['pod-done']);

    final cleaned = await service.cleanupTerminalPods(
      namespace: 'work',
      dryRun: false,
      approvedUids: ['pod-done'],
    );
    expect(cleaned.deletedUids, ['pod-done']);
    expect(session.deletedPaths, ['/api/v1/namespaces/work/pods/done-pod']);

    await expectLater(
      service.deleteResource(
        kind: KubernetesKind.pod,
        namespace: 'kube-system',
        name: 'coredns',
        uid: 'u',
        resourceVersion: '1',
      ),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );
  });

  test(
    'K8S-15: pause returns failed=true on 404/409 after submitted=true',
    () async {
      final dir = await Directory.systemTemp.createTemp('gcm-k8s15-');
      addTearDown(() => dir.delete(recursive: true));
      final registry = DirectoryRegistry(File('${dir.path}/registry.json'));
      final workspace = await registry.canonicalPath(dir.path);
      final manifest = await File('$workspace/app.yaml').writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  namespace: work
spec:
  replicas: 1
  selector:
    matchLabels: {app: web}
  template:
    metadata:
      labels: {app: web}
    spec:
      containers:
        - name: web
          image: example.com/app:v1
''');
      await registry.registerKubernetesNamespace(
        workspace,
        'cluster-1',
        'ns-uid',
        name: 'work',
      );
      await registry.registerKubernetesServiceOwnership(
        workspace,
        KubernetesServiceOwnership(
          targetId: 'cluster-1',
          namespaceUid: 'ns-uid',
          kind: 'Deployment',
          name: 'app',
          uid: 'dep-uid',
          files: [manifest.path],
        ),
      );
      final session = _FakeManageSession(targetId: 'cluster-1');
      session.objects['/api/v1/namespaces/work'] = {
        'metadata': {'name': 'work', 'uid': 'ns-uid'},
        'status': {'phase': 'Active'},
      };
      session.lists['/apis/apps/v1/namespaces/work/deployments'] = [
        {
          'metadata': {
            'name': 'app',
            'uid': 'dep-uid',
            'namespace': 'work',
            'resourceVersion': '10',
            'generation': 1,
          },
          'spec': {
            'replicas': 1,
            'selector': {
              'matchLabels': {'app': 'web'},
            },
            'template': {
              'metadata': {
                'labels': {'app': 'web'},
              },
              'spec': {
                'containers': [
                  {'name': 'web', 'image': 'example.com/app:v1'},
                ],
              },
            },
          },
          'status': {'observedGeneration': 1, 'replicas': 1},
        },
      ];
      session.objects['/apis/apps/v1/namespaces/work/deployments/app'] =
          session.lists['/apis/apps/v1/namespaces/work/deployments']!.single;
      final service = KubernetesService(
        open: () async => session,
        directoryRegistry: registry,
      );
      final assess = await service.assessKubernetesWorkspaceRelease(
        workspace,
        workspaceAction: WorkspacePowerAction.pause,
      );
      expect(assess.candidates, hasLength(1));

      session.nextPatchError = const GcmException(GcmErrorCode.conflict, '409');
      final res = await service.changeKubernetesWorkspacePower(
        workspace,
        assess.candidates.single,
        WorkspacePowerAction.pause,
        () async => null,
        () => true,
      );
      expect(res.failed, isTrue);
      expect(res.reason, 'identityOrVersionChanged');

      // Also verify manual release without drainUrl succeeds
      final releaseAssess = await service.assessKubernetesWorkspaceRelease(
        workspace,
      );
      expect(releaseAssess.candidates, hasLength(1));
      final releaseRes = await service.executeKubernetesWorkspaceRelease(
        workspace,
        releaseAssess.candidates.single,
        () async {},
      );
      expect(
        releaseRes.status == RetainedCleanupStatus.deleted ||
            releaseRes.status == RetainedCleanupStatus.pending,
        isTrue,
      );
    },
  );

  test('P1-9 & P2: LocalKubernetes handles malformed YAML, directory KUBECONFIG, multiline base64, 401/tokenFile reload, malformed error UTF-8, and 2 MiB log cap', () async {
    LocalKubernetes.clearCache();
    addTearDown(LocalKubernetes.clearCache);
    final dir = await Directory.systemTemp.createTemp('gcm-p19-');
    addTearDown(() async {
      final unreadable = File('${dir.path}/unreadable');
      if (await unreadable.exists()) {
        await Process.run('chmod', ['600', unreadable.path]);
      }
      await dir.delete(recursive: true);
    });

    final badYaml = await File('${dir.path}/bad.yaml')
        .writeAsString('apiVersion: [unclosed\n');
    await expectLater(
      LocalKubernetes(kubeconfigPath: badYaml.path).open(),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );

    final subDir = await Directory('${dir.path}/as-dir').create();
    await expectLater(
      LocalKubernetes(kubeconfigPath: subDir.path).open(),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );

    final unreadable = await File('${dir.path}/unreadable').writeAsString('x');
    await Process.run('chmod', ['000', unreadable.path]);
    await expectLater(
      LocalKubernetes(kubeconfigPath: unreadable.path).open(),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );

    // KubernetesService._read wraps YamlException / FileSystemException from open().
    final yamlSvc = KubernetesService(
      open: () async => throw YamlException('bad', null),
    );
    await expectLater(
      yamlSvc.listNamespaces(),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );
    final fsSvc = KubernetesService(
      open: () async => throw const FileSystemException('denied'),
    );
    await expectLater(
      fsSvc.listNamespaces(),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );

    // Start secure loopback server for multiline base64, 401/tokenFile, and log cap.
    final pems = await _generateSelfSignedPem(dir);
    final ctx = SecurityContext()
      ..useCertificateChainBytes(utf8.encode(pems.certPem))
      ..usePrivateKeyBytes(utf8.encode(pems.keyPem));
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      ctx,
    );
    addTearDown(() => server.close(force: true));

    var expectedToken = 'tok-1';
    var kubeSystemReads = 0;
    server.listen((req) async {
      final auth = req.headers.value(HttpHeaders.authorizationHeader);
      if (auth != 'Bearer $expectedToken') {
        req.response.statusCode = HttpStatus.unauthorized;
        req.response.write('{"message":"expired"}');
        await req.response.close();
        return;
      }
      if (req.uri.path == '/api/v1/namespaces/kube-system') {
        kubeSystemReads++;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode({
            'metadata': {'name': 'kube-system', 'uid': 'uid-p19'},
          }),
        );
        await req.response.close();
        return;
      }
      if (req.uri.path == '/api/v1/namespaces/work/pods/big/log') {
        final chunk = List<int>.filled(64 * 1024, 0x61); // 'a'
        for (var i = 0; i < 36; i++) {
          req.response.add(chunk);
        }
        try {
          await req.response.close();
        } on Object catch (_) {}
        return;
      }
      if (req.uri.path == '/api/v1/namespaces/work/bad-utf8') {
        req.response.statusCode = HttpStatus.internalServerError;
        req.response.add([0xff, 0xfe, 0xfd]);
        await req.response.close();
        return;
      }
      req.response.statusCode = HttpStatus.ok;
      req.response.write('{}');
      await req.response.close();
    });

    final tokenFile = await File('${dir.path}/token').writeAsString('tok-1');
    final encoded = base64Encode(utf8.encode(pems.caPem));
    final wrappedLines = <String>[];
    for (var i = 0; i < encoded.length; i += 40) {
      wrappedLines.add(
        '        ${encoded.substring(i, i + 40 > encoded.length ? encoded.length : i + 40)}',
      );
    }
    final kubeconfig = await File('${dir.path}/kubeconfig').writeAsString('''
apiVersion: v1
kind: Config
current-context: dev
contexts:
  - name: dev
    context:
      cluster: dev
      user: dev
clusters:
  - name: dev
    cluster:
      server: https://127.0.0.1:${server.port}
      certificate-authority-data: |
${wrappedLines.join('\n')}
users:
  - name: dev
    user:
      tokenFile: ${tokenFile.path}
''');

    // Directory entry before valid file is skipped cleanly.
    final lk = LocalKubernetes(
      kubeconfigPath: '${subDir.path}:${kubeconfig.path}',
    );
    final s1 = await lk.open();
    expect(s1.target.id, 'uid-p19');
    expect(kubeSystemReads, 1);

    // 2 MiB cap on readLog even when server streams > 2.2 MiB.
    final log = await (s1 as KubernetesLogSession).readLog(
      '/api/v1/namespaces/work/pods/big/log',
    );
    expect(log.length, 2 * 1024 * 1024);

    // Malformed UTF-8 error body throws GcmException, not FormatException.
    await expectLater(
      s1.get('/api/v1/namespaces/work/bad-utf8'),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );
    s1.close();

    // Re-open after 500 cache invalidation -> fresh session, then rotate tokenFile.
    final s2 = await lk.open();
    expect(kubeSystemReads, 2);
    expectedToken = 'tok-2-rotated';
    await tokenFile.writeAsString(expectedToken);

    // Fingerprint change invalidates cache on next open() without waiting for TTL.
    final s3 = await lk.open();
    expect(kubeSystemReads, 3);
    expect(await s3.get('/api/v1/namespaces/work/ok'), isEmpty);

    // Displaced s2 receives 401; its invalidate() must NOT evict newer s3!
    await expectLater(
      s2.get('/api/v1/namespaces/work/ok'),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.permissionDenied,
        ),
      ),
    );
    s2.close();

    // s3 is still cached (kubeSystemReads unchanged).
    final s4 = await lk.open();
    expect(kubeSystemReads, 3);
    s3.close();

    // Now 401 on the current cached session evicts cache immediately so next open reloads.
    expectedToken = 'tok-3-rotated';
    await expectLater(
      s4.get('/api/v1/namespaces/work/ok'),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.permissionDenied,
        ),
      ),
    );
    s4.close();
    await tokenFile.writeAsString(expectedToken);
    final s5 = await lk.open();
    expect(kubeSystemReads, 4);
    s5.close();
  });

  test('P1-11: public namespace rejected, mutations locked, cleanupTerminalPods protects latest run, and readPodLog validated', () async {
    final dir = await Directory.systemTemp.createTemp('gcm-p111-');
    addTearDown(() => dir.delete(recursive: true));
    final registry = DirectoryRegistry(File('${dir.path}/registry.json'));
    final workspace = await registry.canonicalPath(dir.path);
    final session = _FakeManageSession(targetId: 'cluster-1');
    session.objects['/api/v1/namespaces/pub'] = {
      'metadata': {'name': 'pub', 'uid': 'pub-uid'},
      'status': {'phase': 'Active'},
    };
    session.objects['/api/v1/namespaces/work'] = {
      'metadata': {'name': 'work', 'uid': 'work-uid'},
      'status': {'phase': 'Active'},
    };
    session.objects['/api/v1/namespaces/work/pods/web-1'] = {
      'metadata': {'name': 'web-1', 'uid': 'p1', 'namespace': 'work'},
    };
    session.objects['/apis/apps/v1/namespaces/work/deployments/web'] = {
      'metadata': {
        'name': 'web',
        'uid': 'web-uid',
        'namespace': 'work',
        'resourceVersion': '5',
      },
      'spec': {'replicas': 1},
    };
    final service = KubernetesService(
      open: () async => session,
      directoryRegistry: registry,
    );
    await service.registerPublicNamespace(
      targetId: 'cluster-1',
      namespace: 'pub',
      namespaceUid: 'pub-uid',
    );
    await registry.registerKubernetesNamespace(
      workspace,
      'cluster-1',
      'work-uid',
      name: 'work',
    );

    // All 4 mutations reject public namespaces.
    await expectLater(
      service.scaleWorkload(
        kind: KubernetesKind.deployment,
        namespace: 'pub',
        name: 'web',
        replicas: 2,
        uid: 'u',
        resourceVersion: '1',
      ),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );
    await expectLater(
      service.rolloutRestartWorkload(
        kind: KubernetesKind.deployment,
        namespace: 'pub',
        name: 'web',
        uid: 'u',
        resourceVersion: '1',
      ),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );
    await expectLater(
      service.deleteResource(
        kind: KubernetesKind.configMap,
        namespace: 'pub',
        name: 'cfg',
        uid: 'u',
        resourceVersion: '1',
      ),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );
    await expectLater(
      service.cleanupTerminalPods(namespace: 'pub'),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.conflict,
        ),
      ),
    );

    // Namespace lock serializes scaleWorkload.
    final hold = Completer<void>();
    final entered = Completer<void>();
    final lockFuture = registry.withKubernetesNamespaceLock(
      'cluster-1',
      'work',
      () async {
        entered.complete();
        await hold.future;
      },
    );
    await entered.future;
    var scaledDone = false;
    final scaleFuture = service
        .scaleWorkload(
          kind: KubernetesKind.deployment,
          namespace: 'work',
          name: 'web',
          replicas: 2,
          uid: 'web-uid',
          resourceVersion: '5',
        )
        .then((_) => scaledDone = true);
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(scaledDone, isFalse);
    hold.complete();
    await Future.wait([lockFuture, scaleFuture]);
    expect(scaledDone, isTrue);

    // readPodLog validates tailLines and sinceSeconds, and adds limitBytes.
    await expectLater(
      service.readPodLog(namespace: 'work', pod: 'web-1', tailLines: -1),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.invalidArgument,
        ),
      ),
    );
    await expectLater(
      service.readPodLog(namespace: 'work', pod: 'web-1', sinceSeconds: 0),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.invalidArgument,
        ),
      ),
    );
    await service.readPodLog(
      namespace: 'work',
      pod: 'web-1',
      tailLines: 0,
      sinceSeconds: 1,
    );
    expect(session.logPaths.last, contains('limitBytes=2097152'));
    expect(session.logPaths.last, contains('tailLines=0'));
    expect(session.logPaths.last, contains('sinceSeconds=1'));

    // cleanupTerminalPods protects active, keep, and latest completed run (including finalPodUid).
    const oldId = '11111111111111111111111111111111';
    const keepId = '22222222222222222222222222222222';
    const latestId = '33333333333333333333333333333333';
    const goneId = '44444444444444444444444444444444';
    const activeId = '55555555555555555555555555555555';
    for (final run in [
      KubernetesTestRun(
        id: oldId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$oldId',
        finished: true,
        executed: true,
        podUids: const {'old-pod': 'uid-old'},
      ),
      KubernetesTestRun(
        id: keepId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$keepId',
        finished: true,
        keep: true,
        podUids: const {'keep-pod': 'uid-keep'},
      ),
      KubernetesTestRun(
        id: latestId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$latestId',
        finished: true,
        executed: true,
        podUids: const {
          'latest-retry': 'uid-latest-retry',
          'latest-final': 'uid-latest-final',
        },
        finalPodUid: 'uid-latest-final',
      ),
      KubernetesTestRun(
        id: goneId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$goneId',
        finished: true,
        cleanup: KubernetesTestCleanup.gone,
      ),
      KubernetesTestRun(
        id: activeId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$activeId',
        podUids: const {'active-pod': 'uid-active'},
      ),
    ]) {
      await registry.reserveKubernetesTestRun(run);
    }

    session.lists['/api/v1/namespaces/work/pods'] = [
      for (final (name, uid) in const [
        ('old-pod', 'uid-old'),
        ('keep-pod', 'uid-keep'),
        ('latest-retry', 'uid-latest-retry'),
        ('latest-final', 'uid-latest-final'),
        ('active-pod', 'uid-active'),
        ('stray-pod', 'uid-stray'),
      ])
        {
          'metadata': {
            'name': name,
            'uid': uid,
            'namespace': 'work',
            'resourceVersion': '1',
          },
          'status': {'phase': 'Succeeded'},
        },
    ];

    final preview = await service.cleanupTerminalPods(namespace: 'work');
    expect(
      preview.candidates.map((c) => c.uid),
      unorderedEquals(['uid-old', 'uid-stray']),
    );
    expect(
      preview.skipped.map((s) => s['uid']),
      unorderedEquals([
        'uid-keep',
        'uid-latest-retry',
        'uid-latest-final',
        'uid-active',
      ]),
    );
  });

  test('A-P1-3: cleanupTerminalPods protects runs with unverified directory identity and unpersisted podUids', () async {
    final dir = await Directory.systemTemp.createTemp('gcm-ap13-');
    addTearDown(() => dir.delete(recursive: true));
    final registryFile = File('${dir.path}/registry.json');
    final registry = DirectoryRegistry(registryFile);
    final workspace = await registry.canonicalPath(dir.path);
    final session = _FakeManageSession(targetId: 'cluster-1');
    session.objects['/api/v1/namespaces/work'] = {
      'metadata': {'name': 'work', 'uid': 'work-uid'},
      'status': {'phase': 'Active'},
    };
    await registry.registerKubernetesNamespace(
      workspace,
      'cluster-1',
      'work-uid',
      name: 'work',
    );
    const keepId = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const noUidId = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    await registry.reserveKubernetesTestRun(
      KubernetesTestRun(
        id: keepId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$keepId',
        finished: true,
        keep: true,
        podUids: const {'keep-pod': 'uid-keep'},
      ),
    );
    await registry.reserveKubernetesTestRun(
      KubernetesTestRun(
        id: noUidId,
        workspace: workspace,
        targetId: 'cluster-1',
        namespace: 'work',
        namespaceUid: 'work-uid',
        jobName: 'gcm-test-$noUidId',
        podUids: null,
      ),
    );
    // Strip directoryIdentities to simulate a legacy v1.1.9 unverified record.
    final raw = jsonDecode(await registryFile.readAsString()) as Map;
    raw.remove('directoryIdentities');
    await registryFile.writeAsString(jsonEncode(raw));
    final freshRegistry = DirectoryRegistry(registryFile);
    final freshService = KubernetesService(
      open: () async => session,
      directoryRegistry: freshRegistry,
    );
    session.lists['/api/v1/namespaces/work/pods'] = [
      {
        'metadata': {
          'name': 'keep-pod',
          'uid': 'uid-keep',
          'namespace': 'work',
          'resourceVersion': '1',
        },
        'status': {'phase': 'Succeeded'},
      },
      {
        'metadata': {
          'name': 'nouid-pod',
          'uid': 'uid-nouid',
          'namespace': 'work',
          'resourceVersion': '1',
          'labels': {KubernetesTestRun.label: noUidId},
        },
        'status': {'phase': 'Succeeded'},
      },
      {
        'metadata': {
          'name': 'stray-pod',
          'uid': 'uid-stray',
          'namespace': 'work',
          'resourceVersion': '1',
        },
        'status': {'phase': 'Succeeded'},
      },
    ];
    final preview = await freshService.cleanupTerminalPods(namespace: 'work');
    expect(preview.candidates.map((c) => c.uid), ['uid-stray']);
    expect(
      preview.skipped.map((s) => s['uid']),
      unorderedEquals(['uid-keep', 'uid-nouid']),
    );
  });

  test('P2: verifyCluster does not swallow runtimeUnavailable, and stale unbind/unregister works on deleted symlinked paths', () async {
    final root = await Directory.systemTemp.createTemp('gcm-p2-deleted-');
    addTearDown(() => root.delete(recursive: true));
    final realParent = await Directory('${root.path}/real').create();
    final alias = await Link('${root.path}/alias').create(realParent.path);
    final work = await Directory('${realParent.path}/work').create();
    final workPath = await work.resolveSymbolicLinks();
    final registry = DirectoryRegistry(File('${root.path}/registry.json'));
    await registry.registerKubernetesNamespace(
      workPath,
      'cluster-1',
      'ns-uid',
      name: 'work',
    );
    await registry.bindKubernetesJointTestMember(
      'joint-del',
      'cluster-1',
      JointTestMember(
        namespace: 'work',
        service: 'api',
        ownership: JointTestOwnership.workspace,
        directory: workPath,
        namespaceUid: 'ns-uid',
      ),
    );

    final offline = KubernetesService(
      open: () async => throw const GcmException(
        GcmErrorCode.runtimeUnavailable,
        'cluster offline',
      ),
      directoryRegistry: registry,
    );

    // Even with targetId and namespaceUid, verifyCluster: true must propagate runtimeUnavailable.
    await expectLater(
      offline.unregisterStaleWorkspaceNamespace(
        workPath,
        targetId: 'cluster-1',
        namespaceUid: 'ns-uid',
        verifyCluster: true,
      ),
      throwsA(
        isA<GcmException>().having(
          (e) => e.code,
          'code',
          GcmErrorCode.runtimeUnavailable,
        ),
      ),
    );
    expect(
      await registry.kubernetesNamespaceOwner('cluster-1', 'ns-uid'),
      workPath,
    );

    // Delete directory and invoke unbind + stale unregister through symlinked alias.
    await work.delete(recursive: true);
    expect(
      await offline.unbindJointTest(
        group: 'joint-del',
        directory: '${alias.path}/work',
      ),
      isTrue,
    );
    expect(await registry.kubernetesJointTestGroup('joint-del'), isNull);

    expect(
      await offline.unregisterStaleWorkspaceNamespace(
        '${alias.path}/work',
        targetId: 'cluster-1',
        namespaceUid: 'ns-uid',
        verifyCluster: false,
      ),
      isTrue,
    );
    expect(await registry.kubernetesNamespaceRegistrations(workPath), isEmpty);
  });
}
