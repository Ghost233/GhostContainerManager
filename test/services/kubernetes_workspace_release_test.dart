import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/fake_container_bridge.dart';
import 'package:ghost_container_manager/mcp/mcp_server.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/project_cleanup.dart';
import 'package:ghost_container_manager/services/project_service.dart';
import 'package:ghost_container_manager/services/system_service.dart';
import 'package:mcp_dart/mcp_dart.dart';

import 'project_service_test.dart' show FakeProjectCli;

void main() {
  test('unavailable inventory never creates release candidates', () async {
    final directory = await Directory.systemTemp.createTemp('gcm-release-');
    addTearDown(() => directory.delete(recursive: true));
    final registry = DirectoryRegistry(File('${directory.path}/registry.json'));
    final service = KubernetesService(
      directoryRegistry: registry,
      open: () async => throw const FormatException(),
    );
    final result = await service.assessKubernetesWorkspaceRelease(
      directory.path,
    );
    expect(result.candidates, isEmpty);
    expect(result.unavailable, isNotEmpty);
  });
  test('unverified release never submits a delete', () async {
    final service = KubernetesService(open: () async => _ReadbackSession());
    var submitted = false;
    final result = await service.executeKubernetesWorkspaceRelease(
      '/workspace',
      {},
      () async {
        submitted = true;
      },
    );
    expect(result.status, RetainedCleanupStatus.skipped);
    expect(result.reason, 'targetChanged');
    expect(submitted, isFalse);
  });
  test('readback refuses incomplete durable identities', () async {
    final service = KubernetesService(open: () async => _ReadbackSession());
    final result = await service.observeKubernetesWorkspaceRelease({
      'targetId': 'cluster',
      'namespace': 'work',
      'namespaceUid': 'ns',
      'kind': 'Deployment',
      'reference': 'app',
      'identity': 'dep',
    });
    expect(result['observation'], 'unavailable');
  });
  test(
    'readback waits for a recorded child after controller disappears',
    () async {
      final service = KubernetesService(open: () async => _ReadbackSession());
      final result = await service.observeKubernetesWorkspaceRelease({
        'targetId': 'cluster',
        'namespace': 'work',
        'namespaceUid': 'ns',
        'kind': 'Deployment',
        'reference': 'app',
        'identity': 'dep',
        'children': [
          {'kind': 'Pod', 'reference': 'app-pod', 'identity': 'pod'},
        ],
      });
      expect(result['observation'], 'present');
      expect(result['finalizers'], contains('example/hold'));
    },
  );

  group('Kubernetes workspace approval', () {
    late DirectoryRegistry registry;
    late ProjectService projects;
    late FakeContainerBridge bridge;
    late ContainerService containers;
    late KubernetesService kube;
    late _ReleaseSession session;
    late String path;
    late Uri drainUri;
    late DateTime now;
    void Function()? onDrain;
    Future<void> Function()? onDrainProbe;
    var drainRequests = 0;
    var taskEnded = false;
    var inFlight = 0;

    setUp(() async {
      final dir = await Directory.systemTemp.createTemp('gcm-k8s-approval-');
      addTearDown(() => dir.delete(recursive: true));
      path = await dir.resolveSymbolicLinks();
      registry = DirectoryRegistry(File('$path/registry.json'));
      session = _ReleaseSession();
      final drain = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => drain.close(force: true));
      final closed = <String>{};
      drainRequests = 0;
      taskEnded = false;
      inFlight = 0;
      now = DateTime.utc(2026, 12, 12);
      onDrain = null;
      onDrainProbe = null;
      drain.listen((request) async {
        final service = request.uri.path == '/service';
        final uid = service ? 'svc' : 'dep';
        final identity = {
          'kubernetesUid': uid,
          'targetId': 'cluster',
          'namespaceUid': 'ns',
          'kind': service ? 'Service' : 'Deployment',
        };
        if (request.method == 'POST') {
          expect(jsonDecode(await utf8.decoder.bind(request).join()), {
            'action': 'drainForRelease',
            ...identity,
          });
          drainRequests++;
          closed.add(uid);
          onDrain?.call();
        } else {
          await onDrainProbe?.call();
        }
        request.response.write(
          jsonEncode({
            'workspaceRelease': {
              ...identity,
              'exclusive': true,
              'canDrain': true,
              'admissionClosed': taskEnded || closed.contains(uid),
              'taskEnded': taskEnded,
              'rebuildable': true,
              'inFlight': inFlight,
            },
          }),
        );
        await request.response.close();
      });
      final config = File('$path/kube.yaml');
      drainUri = Uri.http('127.0.0.1:${drain.port}', '/drain');
      final url = drainUri.toString();
      await config.writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata:
  name: app
  namespace: work
  annotations:
    io.ghost233.gcm.rollout.url: $url
spec:
  replicas: 1
  template:
    spec:
      volumes:
        - name: data
          persistentVolumeClaim:
            claimName: data
''');
      session.deployment['metadata']['annotations'] = {
        'io.ghost233.gcm.rollout.url': url,
      };
      await registry.registerKubernetesNamespace(
        path,
        'cluster',
        'ns',
        name: 'work',
      );
      await registry.registerKubernetesServiceOwnership(
        path,
        KubernetesServiceOwnership(
          targetId: 'cluster',
          namespaceUid: 'ns',
          kind: 'Deployment',
          name: 'app',
          uid: 'dep',
          files: [config.path],
        ),
      );
      kube = KubernetesService(
        open: () async => session,
        directoryRegistry: registry,
      );
      bridge = FakeContainerBridge();
      containers = ContainerService(bridge: bridge);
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

    Future<Map<String, Object?>> approve() =>
        projects.planWorkspaceRelease(path: path, kubernetes: kube);
    Future<Map<String, Object?>> execute(
      Map<String, Object?> plan, [
      List<String> approved = const ['kubernetes:dep'],
    ]) => projects.executeProjectCleanup(
      path: path,
      planId: plan['planId'] as String,
      approved: approved,
    );

    test('preauthorized Kubernetes release protects another live user and retains PVC', () async {
      await registry.setCleanupPolicy(path, workspacePreauthorization: true);
      taskEnded = true;
      inFlight = 1;
      Future<Map<String, Object?>> plan() => projects.planWorkspaceRelease(
        path: path,
        kubernetes: kube,
        preauthorized: true,
      );
      final blocked = await plan();
      expect(blocked['executable'], false);
      expect(
        blocked['retained'],
        contains(containsPair('reason', 'taskEndUnverified')),
      );
      inFlight = 0;
      final allowed = await plan();
      expect(allowed['candidates'], [containsPair('id', 'kubernetes:dep')]);
      final result = await projects.executeProjectCleanup(
        path: path,
        planId: allowed['planId'] as String,
        approved: ['kubernetes:dep'],
        preauthorized: true,
      );
      expect(result['pending'], ['kubernetes:dep'], reason: '$result');
      expect(drainRequests, 0);
      expect(session.deleted, hasLength(1));
      final audit = (await projects.retainedCleanupRecords(path)).single;
      expect(audit.source, RetainedCleanupSource.preauthorized);
      expect(audit.workspaceVolumes, [containsPair('reference', 'data')]);
      session.deploymentPresent = false;
      final verification = await projects.recheckRetainedCleanup(
        path: path,
        planId: allowed['planId'] as String,
        kubernetes: kube,
      );
      expect(
        verification['records'],
        contains(containsPair('reconciliation', 'settled')),
      );
      expect(session.claim['metadata']['uid'], 'pvc');
      expect(session.volume['metadata']['uid'], 'pv');
    });

    test(
      'cross-workspace joint binding protects a preauthorized controller',
      () async {
        await registry.setCleanupPolicy(path, workspacePreauthorization: true);
        taskEnded = true;
        final ready = await projects.planWorkspaceRelease(
          path: path,
          kubernetes: kube,
          preauthorized: true,
        );
        expect(ready['candidates'], [containsPair('id', 'kubernetes:dep')]);
        await registry.bindKubernetesJointTestMember(
          'joint',
          'cluster',
          JointTestMember(
            namespace: 'work',
            service: 'app',
            ownership: JointTestOwnership.workspace,
            directory: path,
            namespaceUid: 'ns',
          ),
        );
        await registry.bindKubernetesJointTestMember(
          'joint',
          'cluster',
          const JointTestMember(
            namespace: 'another',
            service: 'task',
            ownership: JointTestOwnership.workspace,
            directory: '/other-workspace',
            namespaceUid: 'other-uid',
          ),
        );
        final denied = await projects.executeProjectCleanup(
          path: path,
          planId: ready['planId'] as String,
          approved: ['kubernetes:dep'],
          preauthorized: true,
        );
        expect(denied['skipped'], [
          containsPair('reason', 'protectionChanged'),
        ]);
        final blocked = await projects.planWorkspaceRelease(
          path: path,
          kubernetes: kube,
          preauthorized: true,
        );
        expect(blocked['candidates'], isEmpty);
        expect(
          blocked['retained'],
          contains(containsPair('reason', 'workspaceInUse')),
        );
        expect(session.deleted, isEmpty);
        expect(drainRequests, 0);
      },
    );

    test('read-only preview, approval, finalizer and restart verification share native identity', () async {
      final preview = await projects.previewDirectoryCleanup(
        path: path,
        mode: CleanupPreviewMode.workspace,
        kubernetes: kube,
      );
      expect(
        preview['confirmationRequired'],
        contains(containsPair('id', 'kubernetes:dep')),
      );
      expect(preview, isNot(contains('planId')));
      expect(drainRequests, 0);
      final plan = await approve();
      expect(
        plan['candidates'],
        contains(containsPair('id', 'kubernetes:dep')),
      );
      await expectLater(
        projects.executeProjectCleanup(
          path: path,
          planId: plan['planId'] as String,
          approved: ['kubernetes:pvc'],
        ),
        throwsA(isA<GcmException>()),
      );
      expect(drainRequests, 0);
      final result = await execute(plan);
      expect(result['pending'], ['kubernetes:dep'], reason: '$result');
      expect(result['deleted'], isEmpty);
      expect(drainRequests, 1);
      expect(session.deleted, [
        ('/apis/apps/v1/namespaces/work/deployments/app', 'dep', '2'),
      ]);
      await expectLater(execute(plan), throwsA(isA<GcmException>()));
      final record = (await projects.retainedCleanupRecords(path)).single;
      expect(record.outcome.reason, 'finalizersPending');
      expect(record.workspaceVolumes, [
        {
          'reference': 'data',
          'identity': 'pvc',
          'volumeName': 'backing',
          'volumeIdentity': 'pv',
        },
      ]);
      final observed = await projects.observeRetainedCleanupRecord(
        record,
        kubernetes: kube,
      );
      expect(observed['finalizers'], ['test/hold']);
      expect(observed['observation'], 'present');
      session.deploymentPresent = false;
      final readback = await projects.recheckRetainedCleanup(
        path: path,
        planId: plan['planId'] as String,
        kubernetes: kube,
      );
      expect(
        readback['records'],
        contains(containsPair('reconciliation', 'settled')),
      );
      expect(session.deleted, hasLength(1));
      expect(session.claim['metadata']['uid'], 'pvc');
      expect(session.volume['metadata']['uid'], 'pv');
    });

    test('HTTP C approval requires a settled workload receipt and verifies retained PV', () async {
      session.enableExclusiveVolume();
      expect(
        (await kube.assessKubernetesDeepCleanup(path)).candidates,
        isEmpty,
      );
      final release = await approve();
      expect(release['planId'], isNotNull, reason: '$release');
      await execute(release);
      session.deploymentPresent = false;
      final workload = (await projects.retainedCleanupRecords(path)).single;
      await projects.recheckRetainedCleanup(
        path: path,
        planId: workload.planId,
        kubernetes: kube,
      );

      final plan = await kube.assessKubernetesDeepCleanup(path);
      final candidate = plan.candidates.single;
      expect(candidate['identity'], 'pvc');
      expect(candidate['reclaimPolicy'], 'Retain');
      final claimSpec = session.claim['spec'] as Map<String, dynamic>;
      final volumeSpec = session.volume['spec'] as Map<String, dynamic>;
      claimSpec['accessModes'] = ['ReadWriteMany'];
      expect(
        (await kube.assessKubernetesDeepCleanup(path)).candidates,
        isEmpty,
      );
      claimSpec['accessModes'] = ['ReadWriteOnce'];
      volumeSpec['hostPath'] = {'path': '/fixture'};
      expect(
        (await kube.assessKubernetesDeepCleanup(path)).candidates,
        isEmpty,
      );
      volumeSpec.remove('hostPath');
      volumeSpec['persistentVolumeReclaimPolicy'] = 'Delete';
      expect(
        (await kube.assessKubernetesDeepCleanup(path)).candidates,
        isEmpty,
      );
      volumeSpec['persistentVolumeReclaimPolicy'] = 'Retain';

      final drift = await kube.executeKubernetesDeepCleanup(
        path,
        candidate,
        () async {
          session.enableVolumeSnapshot();
        },
      );
      expect(drift, (
        status: RetainedCleanupStatus.skipped,
        reason: 'protectionChanged',
      ));
      expect(session.deleted.map((call) => call.$2), ['dep']);
      expect(
        (await kube.assessKubernetesDeepCleanup(path)).retained,
        contains(containsPair('snapshots', ['work/VolumeSnapshot/backup'])),
      );
      session.discovery.remove('/apis');

      session.claim['metadata']['resourceVersion'] = '3';
      var journaled = false;
      final skipped = await kube.executeKubernetesDeepCleanup(
        path,
        candidate,
        () async {
          journaled = true;
        },
      );
      expect(skipped.status, RetainedCleanupStatus.skipped);
      expect(journaled, isFalse);

      final server = GcmMcpServer(
        systemService: SystemService(bridge: bridge),
        containerService: containers,
        projectService: projects,
        kubernetesService: kube,
        port: 0,
        enableJsonResponse: true,
      );
      await server.start();
      addTearDown(server.stop);
      final client = McpClient(
        const Implementation(name: 'gcm115-kube', version: '1'),
      );
      await client.connect(
        StreamableHttpClientTransport(
          Uri.parse('http://127.0.0.1:${server.boundPort}/mcp'),
        ),
      );
      addTearDown(client.close);
      Future<CallToolResult> call(
        String tool,
        Map<String, dynamic> arguments,
      ) => client.callTool(
        CallToolRequest(
          name: 'gcm_call',
          arguments: {
            'tool': tool,
            'arguments': {'path': path, ...arguments},
          },
        ),
      );
      Future<String> approveClaim() async {
        final approved = await call('project_cleanup_plan', {
          'mode': 'deep',
          'prepareApproval': true,
        });
        expect(
          approved.isError,
          isFalse,
          reason: '${approved.structuredContent}',
        );
        expect(approved.structuredContent?['candidates'], [
          allOf(
            containsPair('id', 'kubernetes:pvc'),
            containsPair('previousMounts', ['Deployment/app · kubernetes:dep']),
          ),
        ]);
        return approved.structuredContent!['planId'] as String;
      }

      final denied = await call('project_cleanup_execute', {
        'planId': await approveClaim(),
        'approved': ['kubernetes:dep'],
        'confirmedVolume': 'kubernetes:dep',
      });
      expect(denied.isError, isTrue);
      final unconfirmed = await call('project_cleanup_execute', {
        'planId': await approveClaim(),
        'approved': ['kubernetes:pvc'],
      });
      expect(unconfirmed.isError, isTrue);
      expect(session.deleted.map((call) => call.$2), ['dep']);
      final planId = await approveClaim();
      session.denyReleasedVolumeRead = true;
      final reply = await call('project_cleanup_execute', {
        'planId': planId,
        'approved': ['kubernetes:pvc'],
        'confirmedVolume': 'kubernetes:pvc',
      });
      expect(reply.isError, isFalse, reason: '${reply.structuredContent}');
      final result = reply.structuredContent!;
      expect(result['deleted'], isEmpty, reason: '$result');
      expect(result['pending'], ['kubernetes:pvc']);
      final pending =
          ((result['volumes'] as List).single as Map)['observation'] as Map;
      expect(pending['pvc'], containsPair('observation', 'absent'));
      expect(pending['pv'], containsPair('observation', 'unavailable'));
      final claimReceipt = (await projects.retainedCleanupRecords(path))
          .singleWhere((record) => record.id == 'kubernetes:pvc');
      expect(claimReceipt.outcome, (
        status: RetainedCleanupStatus.pending,
        reason: 'readbackUnavailable',
      ));
      expect(session.deleted.last, (
        '/api/v1/namespaces/work/persistentvolumeclaims/data',
        'pvc',
        '3',
      ));
      session.denyReleasedVolumeRead = false;
      final reconciled = await call('project_cleanup_recheck', {
        'planId': planId,
      });
      expect(
        reconciled.isError,
        isFalse,
        reason: '${reconciled.structuredContent}',
      );
      expect(
        reconciled.structuredContent?['records'],
        contains(containsPair('reconciliation', 'settled')),
      );
      expect(session.deleted.map((call) => call.$2), ['dep', 'pvc']);
      final readback = await call('project_cleanup_records', {
        'planId': planId,
      });
      expect(
        readback.isError,
        isFalse,
        reason: '${readback.structuredContent}',
      );
      final observation =
          (readback.structuredContent!['records'] as List).single as Map;
      final volumeResult = observation['volumeResult'] as Map;
      expect(observation['observation'], 'absent');
      expect(volumeResult['pvc'], containsPair('observation', 'absent'));
      expect(volumeResult['pv'], containsPair('observation', 'retained'));
      expect(volumeResult['data'], containsPair('observation', 'unknown'));
    });

    test('protects a claim owned by a descendant and rejects resourceVersion drift', () async {
      session.claim['metadata']['ownerReferences'] = [
        session.owner('Pod', 'app-pod', 'pod', 'v1'),
      ];
      final blocked = await approve();
      expect(blocked['candidates'], isEmpty);
      expect(
        blocked['retained'],
        contains(containsPair('reason', 'statefulStorageCascadeUnverified')),
      );
      session.claim['metadata'].remove('ownerReferences');
      final plan = await approve();
      session.deployment['metadata']['resourceVersion'] = '3';
      final result = await execute(plan);
      expect(
        result['skipped'],
        contains(containsPair('reason', 'protectionChanged')),
      );
      expect(session.deleted, isEmpty);
      expect(drainRequests, 0);
    });

    test('expired approval or failed durable journal leaves admission and objects unchanged', () async {
      final plan = await approve();
      now = now.add(const Duration(minutes: 31));
      await expectLater(execute(plan), throwsA(isA<GcmException>()));
      final candidates = await kube.assessKubernetesWorkspaceRelease(path);
      final result = await kube.executeKubernetesWorkspaceRelease(
        path,
        candidates.candidates.single,
        () async {
          throw const FileSystemException('fixture journal write failed');
        },
      );
      expect(result.status, RetainedCleanupStatus.skipped);
      expect(drainRequests, 0);
      expect(session.deleted, isEmpty);
    });

    test(
      'drift after admission closes is recorded without sending a delete',
      () async {
        final plan = await approve();
        onDrain = () => session.deployment['metadata']['resourceVersion'] = '3';
        final result = await execute(plan);
        expect(
          result['failed'],
          contains(containsPair('error', 'drainedProtectionChanged')),
        );
        expect(drainRequests, 1);
        expect(session.deleted, isEmpty);
        expect(
          (await projects.retainedCleanupRecords(path)).single.outcome.reason,
          'drainedProtectionChanged',
        );
      },
    );

    test(
      'approval expiring during the pre-POST probe cannot close admission',
      () async {
        final plan = await approve();
        var expiredDuringProbe = false;
        onDrainProbe = () async {
          final records = await registry.retainedCleanupRecords(path);
          if (records.any(
            (row) => row.outcome.status == RetainedCleanupStatus.submitted,
          )) {
            now = now.add(const Duration(minutes: 31));
            expiredDuringProbe = true;
          }
        };
        final result = await execute(plan);
        expect(expiredDuringProbe, isTrue);
        expect(
          result['skipped'],
          contains(containsPair('reason', 'planExpired')),
        );
        expect(drainRequests, 0);
        expect(session.deleted, isEmpty);
      },
    );

    test('concurrent approvals for one native UID submit only once', () async {
      final first = await approve();
      final second = await approve();
      Future<Object> resultOf(Map<String, Object?> plan) async {
        try {
          return await execute(plan);
        } on GcmException catch (error) {
          return error;
        }
      }

      final results = await Future.wait([resultOf(first), resultOf(second)]);
      expect(
        results.whereType<Map>().where((row) => row['pending'] != null),
        hasLength(1),
      );
      expect(drainRequests, 1);
      expect(session.deleted, hasLength(1));
    });

    test('checks alternate API versions and retains objects if owned types cannot be listed', () async {
      session.discovery.addAll({
        '/apis': {
          'groups': [
            {
              'preferredVersion': {'groupVersion': 'example.invalid/v1'},
              'versions': [
                {'groupVersion': 'example.invalid/v1'},
                {'groupVersion': 'example.invalid/v1beta1'},
              ],
            },
          ],
        },
        '/apis/example.invalid/v1': {'resources': []},
        '/apis/example.invalid/v1beta1': {
          'resources': [
            {
              'name': 'external-children',
              'kind': 'ExternalChild',
              'namespaced': true,
              'verbs': ['list', 'delete'],
            },
          ],
        },
        '/apis/example.invalid/v1beta1/namespaces/work/external-children': {
          'metadata': <String, Object?>{},
          'items': [
            session.object(
              'child',
              'external',
              owners: [session.owner('Deployment', 'app', 'dep', 'apps/v1')],
            ),
          ],
        },
      });
      final cascade = await approve();
      expect(cascade['candidates'], isEmpty);
      expect(
        cascade['retained'],
        contains(containsPair('reason', 'cascadeUnverified')),
      );
      session.discovery['/apis/example.invalid/v1beta1'] = {
        'resources': [
          {
            'name': 'external-children',
            'kind': 'ExternalChild',
            'namespaced': true,
            'verbs': ['get', 'delete'],
          },
        ],
      };
      final unreadable = await approve();
      expect(unreadable['candidates'], isEmpty);
      expect(
        unreadable['retained'],
        contains(containsPair('reason', 'inventoryIncomplete')),
      );
      expect(drainRequests, 0);
      expect(session.deleted, isEmpty);
    });

    Future<void> registerService() async {
      final source = File('$path/service.yaml');
      final url = drainUri.replace(path: '/service').toString();
      await source.writeAsString('''
apiVersion: v1
kind: Service
metadata:
  name: fixture-service
  namespace: work
  annotations:
    io.ghost233.gcm.rollout.url: $url
spec:
  selector:
    app: fixture
''');
      session.service['metadata']['annotations'] = {
        'io.ghost233.gcm.rollout.url': url,
      };
      session.servicePresent = true;
      await registry.registerKubernetesServiceOwnership(
        path,
        KubernetesServiceOwnership(
          targetId: 'cluster',
          namespaceUid: 'ns',
          kind: 'Service',
          name: 'fixture-service',
          uid: 'svc',
          files: [source.path],
        ),
      );
    }

    test('scale waits for exiting Pods, then restores only the prior replica count', () async {
      await registerService();
      final spec = session.deployment['spec'] as Map;
      spec['replicas'] = 3;
      (spec['template']['spec'] as Map)['containers'] = [
        {
          'name': 'fixture',
          'image': 'fixture:local',
          'imagePullPolicy': 'Never',
        },
      ];
      session.deployment['metadata']['generation'] = 1;
      session.deployment['status'] = {'observedGeneration': 1, 'replicas': 3};
      session.zeroPodReads = 0;
      final scaledZero = session.object(
        'never-started',
        'zero',
        spec: {'replicas': 0},
      );
      session.extraDeployments.add(scaledZero);
      final zeroPath = File('$path/zero.yaml');
      await zeroPath.writeAsString('''
apiVersion: apps/v1
kind: Deployment
metadata:
  name: never-started
  namespace: work
spec:
  replicas: 0
''');
      await registry.registerKubernetesServiceOwnership(
        path,
        KubernetesServiceOwnership(
          targetId: 'cluster',
          namespaceUid: 'ns',
          kind: 'Deployment',
          name: 'never-started',
          uid: 'zero',
          files: [zeroPath.path],
        ),
      );
      Future<Map<String, Object?>> power(WorkspacePowerAction action) =>
          projects.planWorkspacePower(
            path: path,
            action: action,
            kubernetes: kube,
          );
      final pause = await power(WorkspacePowerAction.pause);
      expect(pause['candidates'], [
        containsPair('originalReplicas', 3),
      ], reason: '$pause');
      expect(pause['retained'], contains(containsPair('reason', 'scaledZero')));
      final stopped = await execute(pause);
      expect(stopped['changed'], [
        allOf(containsPair('replicas', 0), containsPair('originalReplicas', 3)),
      ], reason: '$stopped');
      expect(session.zeroScaleReads, greaterThanOrEqualTo(3));
      expect(session.zeroPodReads, 2);
      expect((await approve())['candidates'], isEmpty);
      expect(session.servicePresent, isTrue);
      expect(
        (await kube.readImageReferences())
            .protectionFor(
              'sha256:${'a' * 64}',
              knownReferences: ['fixture:local'],
            )
            .references,
        contains('work/Deployment/app'),
      );
      final resume = await power(WorkspacePowerAction.resume);
      expect(resume['candidates'], [containsPair('originalReplicas', 3)]);
      final restored = await execute(resume);
      expect(restored['changed'], [
        allOf(
          containsPair('replicas', 3),
          containsPair('readyReplicas', 0),
          containsPair('state', 'replicasRestored'),
        ),
      ], reason: '$restored');
      expect((await power(WorkspacePowerAction.resume))['candidates'], isEmpty);
      expect(session.scales, [0, 3]);
      expect(scaledZero['spec']['replicas'], 0);
      expect(session.deleted, isEmpty);
      expect(session.claim['metadata']['uid'], 'pvc');
      expect(session.volume['metadata']['uid'], 'pv');
    });

    test('dedicated Service waits for approved controller and children to disappear', () async {
      await registerService();
      final partial = await execute(await approve(), ['kubernetes:svc']);
      expect(
        partial['skipped'],
        contains(containsPair('reason', 'dependentKubernetesObject')),
      );
      expect(drainRequests, 0);
      session.removeImmediately = true;
      final result = await execute(await approve(), [
        'kubernetes:svc',
        'kubernetes:dep',
      ]);
      expect(result['deleted'], [
        'kubernetes:dep',
        'kubernetes:svc',
      ], reason: '$result');
      expect(session.deleted.map((call) => call.$2), ['dep', 'svc']);
      expect(drainRequests, 2);
    });
  });
}

class _ReadbackSession implements KubernetesReadSession {
  @override
  final target = KubernetesTarget(
    context: 'fixture',
    server: Uri.parse('http://127.0.0.1:1'),
    id: 'cluster',
  );
  @override
  void close() {}
  @override
  Future<Map<String, dynamic>> get(String path) async {
    if (path == '/api/v1/namespaces/work') {
      return {
        'metadata': {'name': 'work', 'uid': 'ns'},
        'status': {'phase': 'Active'},
      };
    }
    if (path.endsWith('/pods/app-pod')) {
      return {
        'metadata': {
          'name': 'app-pod',
          'namespace': 'work',
          'uid': 'pod',
          'finalizers': ['example/hold'],
        },
      };
    }
    throw const GcmException(GcmErrorCode.notFound, 'missing');
  }
}

class _ReleaseSession extends _ReadbackSession
    implements KubernetesReleaseDeleteSession, KubernetesPreviewSession {
  bool deploymentPresent = true;
  bool claimPresent = true;
  bool denyReleasedVolumeRead = false;
  final extraDeployments = <Map<String, dynamic>>[];
  final scales = <int>[];
  int zeroScaleReads = 0;
  int? zeroPodReads;
  bool servicePresent = false;
  bool removeImmediately = false;
  final deleted = <(String, String, String)>[];
  final discovery = <String, Map<String, dynamic>>{};

  late final deployment = object(
    'app',
    'dep',
    spec: {
      'replicas': 1,
      'template': {
        'metadata': {
          'labels': {'app': 'fixture'},
        },
        'spec': <String, Object?>{
          'volumes': [
            {
              'persistentVolumeClaim': {'claimName': 'data'},
            },
          ],
        },
      },
    },
  );
  late final replicaSet = object(
    'app-rs',
    'rs',
    owners: [owner('Deployment', 'app', 'dep', 'apps/v1')],
  );
  late final pod = object(
    'app-pod',
    'pod',
    owners: [owner('ReplicaSet', 'app-rs', 'rs', 'apps/v1')],
  );
  late final claim = object('data', 'pvc', spec: {'volumeName': 'backing'});
  late final service = object(
    'fixture-service',
    'svc',
    spec: {
      'selector': {'app': 'fixture'},
    },
  );
  late final volume = object(
    'backing',
    'pv',
    spec: {
      'claimRef': {'name': 'data', 'uid': 'pvc', 'namespace': 'work'},
      'persistentVolumeReclaimPolicy': 'Delete',
    },
  );

  void enableExclusiveVolume() {
    const driver = 'example.csi.invalid';
    claim['metadata']['finalizers'] = ['kubernetes.io/pvc-protection'];
    claim['metadata']['annotations'] = {
      'io.ghost233.gcm.cleanup.exclusive': 'true',
      'volume.kubernetes.io/storage-provisioner': driver,
    };
    claim['spec'] = <String, dynamic>{
      ...claim['spec'],
      'storageClassName': 'retained',
    };
    claim['spec']['accessModes'] = ['ReadWriteOnce'];
    claim['status'] = {'phase': 'Bound'};
    volume['metadata'].remove('namespace');
    volume['metadata']['annotations'] = {
      'pv.kubernetes.io/provisioned-by': driver,
    };
    volume['spec'] = <String, dynamic>{
      ...volume['spec'],
      'persistentVolumeReclaimPolicy': 'Retain',
      'storageClassName': 'retained',
      'accessModes': ['ReadWriteOnce'],
      'csi': {'driver': driver, 'volumeHandle': 'fixture-handle'},
    };
    volume['status'] = {'phase': 'Bound'};
    discovery['/apis/storage.k8s.io/v1/storageclasses/retained'] = {
      'metadata': {'name': 'retained', 'uid': 'sc'},
      'provisioner': driver,
    };
  }

  void enableVolumeSnapshot() {
    const group = 'snapshot.storage.k8s.io';
    discovery['/apis'] = {
      'groups': [
        {
          'name': group,
          'versions': [
            {'groupVersion': '$group/v1'},
          ],
        },
      ],
    };
    discovery['/apis/$group/v1'] = {'resources': []};
    discovery['/apis/$group/v1/volumesnapshots'] = {
      'metadata': <String, dynamic>{},
      'items': [
        object(
          'backup',
          'snapshot',
          spec: {
            'source': {'persistentVolumeClaimName': 'data'},
          },
        ),
      ],
    };
  }

  Map<String, dynamic> object(
    String name,
    String uid, {
    List<Map<String, Object>> owners = const [],
    Map<String, Object> spec = const {},
  }) => {
    'metadata': <String, dynamic>{
      'namespace': 'work',
      'name': name,
      'uid': uid,
      'resourceVersion': '2',
      'ownerReferences': owners,
    },
    'spec': spec,
  };

  Map<String, Object> owner(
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

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final uri = Uri.parse(path);
    if (uri.path == '/api/v1/persistentvolumes/backing' &&
        !claimPresent &&
        denyReleasedVolumeRead) {
      throw const GcmException(
        GcmErrorCode.permissionDenied,
        'volume inspection denied',
      );
    }
    if (discovery[uri.path] case final reply?) return reply;
    if (uri.path == '/apis') return {'groups': []};
    if (uri.path == '/api/v1') return {'resources': []};
    if (uri.queryParameters.containsKey('limit')) {
      final collection = uri.pathSegments.last;
      if (collection == 'pods' &&
          scales.lastOrNull == 0 &&
          zeroPodReads != null &&
          zeroPodReads! < 2) {
        zeroPodReads = zeroPodReads! + 1;
      }
      final items = switch (uri.pathSegments.last) {
        'namespaces' => [await super.get('/api/v1/namespaces/work')],
        'deployments' => [
          if (deploymentPresent) deployment,
          ...extraDeployments,
        ],
        'replicasets' => [if (deploymentPresent) replicaSet],
        'services' => [if (servicePresent) service],
        'pods' => [if (deploymentPresent && zeroPodReads != 2) pod],
        'persistentvolumeclaims' => [if (claimPresent) claim],
        'persistentvolumes' => [volume],
        _ => <Map<String, dynamic>>[],
      };
      return {'items': items, 'metadata': <String, Object?>{}};
    }
    if (uri.path == '/api/v1/namespaces/work') return super.get(path);
    if (uri.path.endsWith('/services/fixture-service') && servicePresent) {
      return service;
    }
    final match = switch (uri.pathSegments.last) {
      'data' when claimPresent => claim,
      'backing' => volume,
      'app' when deploymentPresent => deployment,
      'app-rs' when deploymentPresent => replicaSet,
      'app-pod' when deploymentPresent => pod,
      _ => null,
    };
    if (match == deployment && scales.lastOrNull == 0) {
      zeroScaleReads++;
      if (zeroScaleReads == 2) {
        (deployment['status'] as Map).remove('terminatingReplicas');
      }
    }
    if (match != null) return match;
    throw const GcmException(GcmErrorCode.notFound, 'missing');
  }

  @override
  Future<Map<String, dynamic>> patchPreviewDeployment(
    String path,
    Map<String, dynamic> body,
  ) async {
    expect(path, '/apis/apps/v1/namespaces/work/deployments/app');
    expect(body['metadata'], {
      'uid': 'dep',
      'resourceVersion': deployment['metadata']['resourceVersion'],
    });
    final replicas = body['spec']['replicas'] as int;
    expect(body['spec'], {'replicas': replicas});
    scales.add(replicas);
    final metadata = deployment['metadata'] as Map;
    final generation = (metadata['generation'] as int) + 1;
    metadata['generation'] = generation;
    metadata['resourceVersion'] =
        '${int.parse(metadata['resourceVersion'] as String) + 1}';
    (deployment['spec'] as Map)['replicas'] = replicas;
    deployment['status'] = {
      'observedGeneration': generation,
      'replicas': replicas,
      'readyReplicas': 0,
      if (replicas == 0) 'terminatingReplicas': 1,
    };
    if (replicas == 0) {
      (pod['metadata'] as Map)['deletionTimestamp'] = '2026-12-12T00:00:00Z';
    }
    return deployment;
  }

  @override
  Future<void> deleteReleaseObject(
    String path,
    String uid,
    String resourceVersion,
  ) async {
    deleted.add((path, uid, resourceVersion));
    if (uid == 'pvc') {
      claimPresent = false;
      volume['status'] = {'phase': 'Released'};
      return;
    }
    if (uid == 'svc') {
      servicePresent = false;
      return;
    }
    if (removeImmediately) {
      deploymentPresent = false;
      return;
    }
    deployment['metadata']['deletionTimestamp'] = '2026-12-12T00:00:00Z';
    deployment['metadata']['finalizers'] = ['test/hold'];
  }
}
