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
