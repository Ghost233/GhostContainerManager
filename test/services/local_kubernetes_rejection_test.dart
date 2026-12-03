import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';

void main() {
  final enabled = Platform.environment['GCM_TEST_LOCAL_KUBERNETES'] == '1';
  test(
    'rejects a remote URL and an unverified local listener before API reads',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'gcm-kubeconfig-',
      );
      addTearDown(() => directory.delete(recursive: true));
      final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => listener.close(force: true));
      var requests = 0;
      listener.listen((request) async {
        requests++;
        await request.response.close();
      });
      final config = File('${directory.path}/config');
      final manifest = await File('${directory.path}/service.yaml')
          .writeAsString('''
apiVersion: v1
kind: Service
metadata: { name: gcm87-test, namespace: gcm87-test }
spec:
  ports: [{port: 8080}]
''');
      final ownership = File('${directory.path}/directory-registry.json');
      final service = KubernetesService(
        open: LocalKubernetes(kubeconfigPath: config.path).open,
        directoryRegistry: DirectoryRegistry(ownership),
      );
      for (final server in [
        'https://192.0.2.1:6443',
        'https://127.0.0.1:${listener.port}',
      ]) {
        await config.writeAsString(
          jsonEncode({
            'apiVersion': 'v1',
            'kind': 'Config',
            'current-context': 'fake',
            'contexts': [
              {
                'name': 'fake',
                'context': {'cluster': 'fake', 'user': 'fake'},
              },
            ],
            'clusters': [
              {
                'name': 'fake',
                'cluster': {'server': server},
              },
            ],
            'users': [
              {
                'name': 'fake',
                'user': {'token': 'synthetic'},
              },
            ],
          }),
        );
        await expectLater(
          LocalKubernetes(kubeconfigPath: config.path).open(),
          throwsA(
            isA<GcmException>()
                .having(
                  (error) => error.code,
                  'code',
                  GcmErrorCode.runtimeUnavailable,
                )
                .having(
                  (error) => error.message,
                  'message',
                  matches('远程或无法核实|无法核实当前'),
                ),
          ),
        );
        await expectLater(
          service.startWorkspaceServices(
            directory: directory.path,
            files: [manifest.path],
          ),
          throwsA(
            isA<GcmException>().having(
              (error) => error.code,
              'code',
              GcmErrorCode.runtimeUnavailable,
            ),
          ),
        );
      }
      expect(requests, 0);
      expect(await ownership.exists(), isFalse);
    },
    skip: enabled
        ? false
        : 'Set GCM_TEST_LOCAL_KUBERNETES=1 with kubectl installed.',
  );
}
