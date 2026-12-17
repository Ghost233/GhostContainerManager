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
  Future<String> readLog(String path) async => logs[path] ?? 'pod log line';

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
}
