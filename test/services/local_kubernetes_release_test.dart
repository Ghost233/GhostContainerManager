import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/local_kubernetes.dart';

void main() {
  test('release delete permits scoped workloads and claims with both preconditions', () {
    const deployment = '/apis/apps/v1/namespaces/work/deployments/app';
    expect(kubernetesReleaseDeleteOptions(deployment, 'object-uid', '17'), {
      'apiVersion': 'v1',
      'kind': 'DeleteOptions',
      'propagationPolicy': 'Foreground',
      'preconditions': {'uid': 'object-uid', 'resourceVersion': '17'},
    });
    expect(
      kubernetesReleaseDeleteOptions(
        '/api/v1/namespaces/work/services/app',
        'uid',
        '1',
      )['propagationPolicy'],
      'Foreground',
    );
    expect(
      kubernetesReleaseDeleteOptions(
        '/api/v1/namespaces/work/persistentvolumeclaims/data',
        'claim-uid',
        '18',
      ),
      {
        'apiVersion': 'v1',
        'kind': 'DeleteOptions',
        'propagationPolicy': 'Foreground',
        'preconditions': {'uid': 'claim-uid', 'resourceVersion': '18'},
      },
    );
    for (final path in [
      '/api/v1/namespaces/work',
      '/api/v1/persistentvolumes/backing',
      '/api/v1/namespaces/work/persistentvolumeclaims',
      '/apis/apps/v1/namespaces/work/statefulsets/app',
      '/api/v1/namespaces/work/services/app?dryRun=All',
    ]) {
      expect(
        () => kubernetesReleaseDeleteOptions(path, 'uid', '1'),
        throwsA(isA<GcmException>()),
      );
    }
    expect(
      () => kubernetesReleaseDeleteOptions(deployment, '', '1'),
      throwsA(isA<GcmException>()),
    );
    expect(
      () => kubernetesReleaseDeleteOptions(deployment, 'uid', ''),
      throwsA(isA<GcmException>()),
    );
  });
}
