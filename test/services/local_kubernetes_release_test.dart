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
    for (final path in const [
      '/api/v1/namespaces/work/services/app',
      '/api/v1/namespaces/work/configmaps/cfg',
      '/api/v1/namespaces/work/secrets/sec',
      '/api/v1/namespaces/work/persistentvolumeclaims/data',
      '/apis/apps/v1/namespaces/work/deployments/app',
      '/apis/apps/v1/namespaces/work/statefulsets/db',
      '/apis/apps/v1/namespaces/work/daemonsets/agent',
      '/apis/batch/v1/namespaces/work/cronjobs/nightly',
      '/apis/networking.k8s.io/v1/namespaces/work/ingresses/edge',
      '/apis/autoscaling/v2/namespaces/work/horizontalpodautoscalers/app-hpa',
    ]) {
      expect(kubernetesReleaseDeleteOptions(path, 'uid', '1'), {
        'apiVersion': 'v1',
        'kind': 'DeleteOptions',
        'propagationPolicy': 'Foreground',
        'preconditions': {'uid': 'uid', 'resourceVersion': '1'},
      });
    }
    for (final path in [
      '/api/v1/namespaces/work',
      '/api/v1/persistentvolumes/backing',
      '/api/v1/namespaces/work/persistentvolumeclaims',
      '/api/v1/namespaces/work/pods/app',
      '/apis/batch/v1/namespaces/work/jobs/run',
      '/apis/rbac.authorization.k8s.io/v1/namespaces/work/roles/admin',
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
