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
  setUp(LocalKubernetes.clearCache);
  tearDown(LocalKubernetes.clearCache);

  test(
    'LocalKubernetes.open distinguishes unconfigured from configured/broken',
    () async {
      final home = await Directory.systemTemp.createTemp('gcm-k8s-home-');
      addTearDown(() => home.delete(recursive: true));

      // Unset or empty KUBECONFIG with no default kubeconfig files -> unconfigured.
      for (final env in [
        {'HOME': home.path},
        {'HOME': home.path, 'KUBECONFIG': ''},
      ]) {
        await expectLater(
          LocalKubernetes(environment: env).open(),
          throwsA(isA<LocalKubernetesUnconfiguredException>()),
        );
      }

      // Whitespace-only KUBECONFIG -> fail-closed (plain GcmException).
      await expectLater(
        LocalKubernetes(environment: {'HOME': home.path, 'KUBECONFIG': '   '})
            .open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );

      // Missing HOME -> fail-closed (plain GcmException, not unconfigured).
      await expectLater(
        const LocalKubernetes(environment: {}).open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );

      // KUBECONFIG set to missing file -> fail-closed.
      await expectLater(
        LocalKubernetes(
          environment: {'HOME': home.path, 'KUBECONFIG': '${home.path}/nope'},
        ).open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );

      // Explicit kubeconfigPath to missing file -> fail-closed.
      await expectLater(
        LocalKubernetes(
          kubeconfigPath: '${home.path}/explicit-missing',
          environment: {'HOME': home.path},
        ).open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );

      // Broken ~/.orbstack/k8s/config.yml -> fail-closed.
      final orbFile = File('${home.path}/.orbstack/k8s/config.yml');
      await orbFile.parent.create(recursive: true);
      await orbFile.writeAsString('not: [valid: yaml');
      await expectLater(
        LocalKubernetes(environment: {'HOME': home.path}).open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );
      await orbFile.delete();

      // Broken symlink at ~/.kube/config -> fail-closed.
      final kubeDir = await Directory('${home.path}/.kube').create();
      final link = await Link('${kubeDir.path}/config')
          .create('${home.path}/dangling');
      await expectLater(
        LocalKubernetes(environment: {'HOME': home.path}).open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );
      await link.delete();

      // Directory at ~/.kube/config -> fail-closed.
      final dirConfig = await Directory('${kubeDir.path}/config').create();
      await expectLater(
        LocalKubernetes(environment: {'HOME': home.path}).open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );
      await dirConfig.delete();

      // Regular file at ~/.kube/config pointing to an unreachable listener -> fail-closed.
      final defaultConfig = File('${kubeDir.path}/config');
      await defaultConfig.writeAsString('current-context: missing\n');
      await expectLater(
        LocalKubernetes(environment: {'HOME': home.path}).open(),
        throwsA(
          allOf(
            isA<GcmException>(),
            isNot(isA<LocalKubernetesUnconfiguredException>()),
          ),
        ),
      );
    },
  );

  test('unconfigured K8s avoids false kubernetesImageInventoryIncomplete while remaining fail-closed when configured or registered', () async {
    final root = await Directory.systemTemp.createTemp('gcm-k8s-unconf-');
    addTearDown(() => root.delete(recursive: true));
    final home = await Directory('${root.path}/home').create();
    final work = await Directory('${root.path}/work').create();
    final workPath = await work.resolveSymbolicLinks();
    final registryFile = File('${root.path}/registry.json');
    final registry = DirectoryRegistry(registryFile);
    final imageId = 'sha256:${'a' * 64}';

    final bridge = FakeContainerBridge()
      ..statusResult = BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode({'ID': 'fixture-engine'}),
        stderr: '',
      )
      ..images = [
        {
          'reference': 'docker.io/library/app:v1',
          'digest': imageId,
          'mediaType': 'application/vnd.oci.image.index.v1+json',
          'sizeBytes': 1024,
          'createdAt': '2026-12-01T00:00:00Z',
        },
      ];
    final containers = ContainerService(bridge: bridge);
    addTearDown(containers.dispose);
    final images = ImageService(bridge: bridge);
    final cleanup = ProjectCleanup(containers: containers, images: images);
    final projects = ProjectService(
      cli: FakeProjectCli(),
      containerService: containers,
      imageService: images,
      cleanup: cleanup,
      directoryRegistry: registry,
    );
    await projects.registerDirectory(workPath);

    KubernetesService makeKube(
      Map<String, String> env, {
      bool attachRegistry = true,
    }) => KubernetesService(
      open: LocalKubernetes(environment: env).open,
      directoryRegistry: attachRegistry ? registry : null,
    );

    // 1. Fully unconfigured (no KUBECONFIG, no default file, no registered K8s namespaces).
    final unconfiguredKube = makeKube({'HOME': home.path});
    final refs = await unconfiguredKube.readImageReferences();
    expect(refs.complete, isTrue);
    expect(refs.configured, isFalse);

    final protection = await projects.readResourceProtection(
      'image',
      kubernetes: unconfiguredKube,
    );
    expect(
      protection[(kind: 'image', identity: imageId)]?.reasons,
      isNot(contains('kubernetesImageInventoryIncomplete')),
    );

    // Even if KubernetesService lacks directoryRegistry, readResourceProtection passes its own registry.
    final detachedKube = makeKube({'HOME': home.path}, attachRegistry: false);
    final detachedProtection = await projects.readResourceProtection(
      'image',
      kubernetes: detachedKube,
    );
    expect(
      detachedProtection[(kind: 'image', identity: imageId)]?.reasons,
      isNot(contains('kubernetesImageInventoryIncomplete')),
    );
    // Direct readImageReferences() without any registry stays fail-closed.
    await expectLater(
      detachedKube.readImageReferences(),
      throwsA(isA<LocalKubernetesUnconfiguredException>()),
    );

    // Directory cleanup preview (history) does not emit kubernetesImageInventoryIncomplete.
    final preview = await projects.previewDirectoryCleanup(
      path: workPath,
      mode: CleanupPreviewMode.history,
      kubernetes: unconfiguredKube,
    );
    expect(
      (preview['unavailable'] as List).where(
        (row) => (row as Map)['reason'] == 'kubernetesImageInventoryIncomplete',
      ),
      isEmpty,
    );
    final previewImage = (preview['unassociated'] as List)
        .cast<Map<Object?, Object?>>()
        .singleWhere((row) => row['identity'] == imageId);
    expect(
      previewImage['reasons'],
      isNot(contains('kubernetesImageInventoryIncomplete')),
    );

    // 2. KUBECONFIG set to a missing path -> still incomplete.
    final missingEnvKube = makeKube({
      'HOME': home.path,
      'KUBECONFIG': '${home.path}/missing-kubeconfig',
    });
    await expectLater(
      missingEnvKube.readImageReferences(),
      throwsA(isA<GcmException>()),
    );
    final missingEnvProtection = await projects.readResourceProtection(
      'image',
      kubernetes: missingEnvKube,
    );
    expect(
      missingEnvProtection[(kind: 'image', identity: imageId)]?.reasons,
      contains('kubernetesImageInventoryIncomplete'),
    );

    // 2b. Whitespace-only KUBECONFIG is treated as explicit (fail-closed).
    final wsEnvKube = makeKube({'HOME': home.path, 'KUBECONFIG': '   '});
    await expectLater(
      () => wsEnvKube.readImageReferences(registry: registry),
      throwsA(isA<GcmException>()),
    );

    // 2c. Explicit empty kubeconfigPath is treated as explicit (fail-closed).
    final emptyExplicitKube = KubernetesService(
      open: LocalKubernetes(
        kubeconfigPath: '',
        environment: {'HOME': home.path},
      ).open,
      directoryRegistry: registry,
    );
    await expectLater(
      () => emptyExplicitKube.readImageReferences(registry: registry),
      throwsA(isA<GcmException>()),
    );

    // 3. Default ~/.kube/config exists but is invalid -> still incomplete.
    final defaultConfig = File('${home.path}/.kube/config');
    await defaultConfig.parent.create(recursive: true);
    await defaultConfig.writeAsString('current-context: broken\n');
    final brokenDefaultProtection = await projects.readResourceProtection(
      'image',
      kubernetes: unconfiguredKube,
    );
    expect(
      brokenDefaultProtection[(kind: 'image', identity: imageId)]?.reasons,
      contains('kubernetesImageInventoryIncomplete'),
    );
    await defaultConfig.delete();

    // 4. Default kubeconfig absent, but registry has a registered workspace namespace -> fail-closed.
    await registry.registerKubernetesNamespace(
      workPath,
      'cluster-1',
      'ns-uid-1',
      name: 'work',
    );
    final registeredProtection = await projects.readResourceProtection(
      'image',
      kubernetes: unconfiguredKube,
    );
    expect(
      registeredProtection[(kind: 'image', identity: imageId)]?.reasons,
      contains('kubernetesImageInventoryIncomplete'),
    );
    final registeredPreview = await projects.previewDirectoryCleanup(
      path: workPath,
      mode: CleanupPreviewMode.history,
      kubernetes: unconfiguredKube,
    );
    expect(
      registeredPreview['unavailable'],
      contains(containsPair('reason', 'kubernetesImageInventoryIncomplete')),
    );

    // 5. Removing workspace namespace and registering a public namespace -> still fail-closed.
    await registry.unregisterStaleKubernetesNamespace(workPath);
    await registry.registerKubernetesPublicNamespace(
      'cluster-1',
      'pub-uid-1',
      'shared',
      verify: () async {},
    );
    final publicProtection = await projects.readResourceProtection(
      'image',
      kubernetes: unconfiguredKube,
    );
    expect(
      publicProtection[(kind: 'image', identity: imageId)]?.reasons,
      contains('kubernetesImageInventoryIncomplete'),
    );
  });
}
