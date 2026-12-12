import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/kubernetes_service.dart';

import '../support/kubernetes_joint_fixture.dart';

void main() {
  test(
    'native inventory exposes active, init and prior container states',
    () async {
      final session = _InventorySession()..namespace('demo', 'namespace-uid');
      final service = KubernetesService(open: () async => session);
      addTearDown(service.dispose);
      final result = await service.listResources(
        'demo',
        expectedNamespaceUid: 'namespace-uid',
      );
      final pod = result.resources.single;
      final containers = pod.containers;
      expect(
        containers.map(
          (entry) => [
            entry.name,
            entry.id,
            entry.initializing,
            entry.historical,
            entry.abnormal,
          ],
        ),
        [
          ['setup', 'containerd://init-1', true, false, false],
          ['main', 'containerd://main-2', false, false, false],
          ['main', 'containerd://main-1', false, true, true],
        ],
      );
      expect(session.writes, 0);
    },
  );
}

class _InventorySession extends JointTestCluster {
  @override
  Future<Map<String, dynamic>> get(String path) async {
    if (!path.contains('?limit=') || path.startsWith('/api/v1/namespaces?')) {
      return super.get(path);
    }
    return {
      'metadata': <String, dynamic>{},
      'items': [
        if (path.contains('/pods?'))
          {
            'metadata': {'name': 'app', 'namespace': 'demo', 'uid': 'pod-uid'},
            'spec': {
              'initContainers': [
                {'name': 'setup', 'image': 'setup:1'},
              ],
              'containers': [
                {'name': 'main', 'image': 'main:1'},
              ],
            },
            'status': {
              'phase': 'Running',
              'initContainerStatuses': [
                {
                  'name': 'setup',
                  'containerID': 'containerd://init-1',
                  'state': {
                    'terminated': {'exitCode': 0, 'reason': 'Completed'},
                  },
                },
              ],
              'containerStatuses': [
                {
                  'name': 'main',
                  'containerID': 'containerd://main-2',
                  'ready': true,
                  'state': {'running': <String, dynamic>{}},
                  'lastState': {
                    'terminated': {
                      'containerID': 'containerd://main-1',
                      'exitCode': 137,
                      'reason': 'OOMKilled',
                    },
                  },
                },
              ],
            },
          },
      ],
    };
  }
}
