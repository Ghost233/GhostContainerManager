import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

import '../support/kubernetes_joint_fixture.dart';

void main() {
  test(
    'only newly created native services gain UID ownership evidence',
    () async {
      final root = await Directory.systemTemp.createTemp('gcm-ownership-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/services.yaml');
      await file.writeAsString(
        'apiVersion: v1\nkind: Service\nmetadata: {name: api, namespace: demo}\nspec: {}\n',
      );
      final registry = DirectoryRegistry(File('${root.path}/registry.json'));
      final cluster = _Cluster()..namespace('demo', 'namespace-uid');
      final service = KubernetesService(
        open: () async => cluster,
        directoryRegistry: registry,
      );
      await service.startWorkspaceServices(
        directory: root.path,
        files: [file.path],
      );
      final records = await registry.kubernetesServiceOwnerships(root.path);
      expect(records, hasLength(1));
      expect(
        [
          records.single.targetId,
          records.single.namespaceUid,
          records.single.kind,
          records.single.name,
          records.single.uid,
        ],
        ['verified-cluster', 'namespace-uid', 'Service', 'api', 'created-uid'],
      );
      expect(records.single.files, [file.path]);
      await service.startWorkspaceServices(
        directory: root.path,
        files: [file.path],
      );
      expect(
        await registry.kubernetesServiceOwnerships(root.path),
        hasLength(1),
      );
    },
  );

  test('existing objects and competing creations are never adopted', () async {
    final root = await Directory.systemTemp.createTemp('gcm-ownership-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/services.yaml');
    await file.writeAsString(
      'apiVersion: v1\nkind: Service\nmetadata: {name: api, namespace: demo}\nspec: {}\n',
    );
    final registry = DirectoryRegistry(File('${root.path}/registry.json'));
    final cluster = _Cluster()
      ..namespace('demo', 'namespace-uid')
      ..service('demo', 'existing-uid');
    final service = KubernetesService(
      open: () async => cluster,
      directoryRegistry: registry,
    );
    await service.startWorkspaceServices(
      directory: root.path,
      files: [file.path],
    );
    expect(await registry.kubernetesServiceOwnerships(root.path), isEmpty);
    cluster.services.clear();
    cluster.race = true;
    await expectLater(
      service.startWorkspaceServices(directory: root.path, files: [file.path]),
      throwsA(isA<GcmException>()),
    );
    expect(await registry.kubernetesServiceOwnerships(root.path), isEmpty);
  });

  test('P0-4: startWorkspaceServices registers all 10 supported kinds and persists cleanly', () async {
    final root = await Directory.systemTemp.createTemp('gcm-all-kinds-');
    addTearDown(() => root.delete(recursive: true));
    final manifest = File('${root.path}/all.yaml');
    await manifest.writeAsString('''
apiVersion: v1
kind: ConfigMap
metadata: {name: cfg, namespace: demo}
data: {a: b}
---
apiVersion: v1
kind: Secret
metadata: {name: sec, namespace: demo}
stringData: {k: v}
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata: {name: data, namespace: demo}
spec: {}
---
apiVersion: v1
kind: Service
metadata: {name: api, namespace: demo}
spec: {}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: web, namespace: demo}
spec: {}
---
apiVersion: apps/v1
kind: StatefulSet
metadata: {name: db, namespace: demo}
spec: {}
---
apiVersion: apps/v1
kind: DaemonSet
metadata: {name: agent, namespace: demo}
spec: {}
---
apiVersion: batch/v1
kind: CronJob
metadata: {name: nightly, namespace: demo}
spec: {}
---
apiVersion: networking.k8s.io/v1
kind: Ingress
metadata: {name: edge, namespace: demo}
spec: {}
---
apiVersion: autoscaling/v2
kind: HorizontalPodAutoscaler
metadata: {name: web-hpa, namespace: demo}
spec: {}
''');
    final storage = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(storage);
    final cluster = _GenericCluster()..namespace('demo', 'namespace-uid');
    final service = KubernetesService(
      open: () async => cluster,
      directoryRegistry: registry,
    );
    final started = await service.startWorkspaceServices(
      directory: root.path,
      files: [manifest.path],
    );
    expect(started.resources, hasLength(10));

    final reloaded = DirectoryRegistry(storage);
    final ownerships = await reloaded.kubernetesServiceOwnerships(root.path);
    expect(
      ownerships.map((r) => r.kind),
      unorderedEquals(KubernetesServiceOwnership.supportedKinds),
    );
  });
}

class _GenericCluster extends JointTestCluster {
  final Map<String, Map<String, dynamic>> created = {};
  var _seq = 0;

  @override
  Future<Map<String, dynamic>> get(String path) async {
    final clean = Uri.parse(path).path;
    if (created.containsKey(clean)) return created[clean]!;
    return super.get(path);
  }

  @override
  Future<Map<String, dynamic>> apply(
    String path,
    Map<String, dynamic> body,
  ) async => body;

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    final clean = Uri.parse(path).path;
    if (clean == '/api/v1/namespaces') return super.post(path, body);
    final meta = Map<String, dynamic>.from(body['metadata'] as Map);
    final name = meta['name'] as String;
    meta['uid'] = 'uid-${++_seq}';
    meta['resourceVersion'] = '$_seq';
    final obj = {...body, 'metadata': meta};
    created['$clean/$name'] = obj;
    return obj;
  }
}

class _Cluster extends JointTestCluster {
  bool race = false;
  @override
  Future<Map<String, dynamic>> apply(
    String path,
    Map<String, dynamic> body,
  ) async => services['demo']!;

  @override
  Future<Map<String, dynamic>> post(
    String path,
    Map<String, dynamic> body,
  ) async {
    if (path == '/api/v1/namespaces') return super.post(path, body);
    if (race) throw const GcmException(GcmErrorCode.conflict, 'already exists');
    service('demo', 'created-uid');
    return services['demo']!;
  }
}
