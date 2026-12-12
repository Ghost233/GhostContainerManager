import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/services/directory_registry.dart';

void main() {
  test('A defaults only for new registrations and honors global and local switches', () async {
    final fixture = await Directory.systemTemp.createTemp(
      'gcm-history-policy-',
    );
    addTearDown(() => fixture.delete(recursive: true));
    final legacy = await Directory('${fixture.path}/legacy').create();
    final fresh = await Directory('${fixture.path}/fresh').create();
    final file = File('${fixture.path}/registry.json');
    final legacyPath = await legacy.resolveSymbolicLinks();
    await file.writeAsString('{"$legacyPath":["legacy"]}');
    final registry = DirectoryRegistry(file);
    await registry.register(legacy.path, 'next');
    await registry.register(fresh.path, 'created');
    expect(
      (await registry.cleanupPolicy(legacy.path)).imageHistoryEnabled,
      isFalse,
    );
    expect(
      (await registry.cleanupPolicy(fresh.path)).imageHistoryEnabled,
      isTrue,
    );
    await registry.setImageHistoryGlobalEnabled(false);
    await registry.setCleanupPolicy(fresh.path, imageHistoryOverride: true);
    expect(
      (await registry.cleanupPolicy(fresh.path)).imageHistoryEnabled,
      isFalse,
    );
    await registry.setImageHistoryGlobalEnabled(true);
    await registry.setCleanupPolicy(legacy.path, imageHistoryOverride: true);
    expect(
      (await registry.cleanupPolicy(legacy.path)).imageHistoryEnabled,
      isFalse,
    );
    await registry.tightenCleanupPolicy(
      fresh.path,
      DirectoryPolicyRestriction.disableImageHistory,
    );
    expect(
      (await DirectoryRegistry(file).cleanupPolicy(fresh.path))
          .imageHistoryEnabled,
      isFalse,
    );
    await registry.setCleanupPolicy(fresh.path, imageHistoryOverride: true);
    expect(
      (await registry.cleanupPolicy(fresh.path)).imageHistoryEnabled,
      isTrue,
    );
  });
  test(
    'tree preauthorization only applies to newly registered real descendants',
    () async {
      final fixture = await Directory.systemTemp.createTemp('gcm-policy-');
      addTearDown(() => fixture.delete(recursive: true));
      final root = await Directory('${fixture.path}/tree').create();
      final legacy = await Directory('${root.path}/legacy').create();
      final child = await Directory('${root.path}/child').create();
      final outside = await Directory('${fixture.path}/tree-other').create();
      final alias = await Link('${root.path}/alias').create(outside.path);
      final registry = DirectoryRegistry(File('${fixture.path}/registry.json'));

      await registry.register(legacy.path, 'legacy');
      await registry.setCleanupPolicy(root.path, treePreauthorization: true);
      expect(
        (await registry.cleanupPolicy(child.path))
            .workspaceReleasePreauthorized,
        isFalse,
      );
      await registry.register(legacy.path, 'second');
      await registry.register(child.path, 'child');
      await registry.register(alias.path, 'outside');

      expect(
        (await registry.cleanupPolicy(root.path)).workspaceReleasePreauthorized,
        isFalse,
      );
      expect(
        (await registry.cleanupPolicy(legacy.path))
            .workspaceReleasePreauthorized,
        isFalse,
      );
      expect(
        (await registry.cleanupPolicy(alias.path))
            .workspaceReleasePreauthorized,
        isFalse,
      );
      expect(
        (await registry.cleanupPolicy(child.path))
            .workspaceReleasePreauthorized,
        isTrue,
      );
      await registry.setCleanupPolicy(
        child.path,
        workspacePreauthorization: false,
      );
      expect(
        (await registry.cleanupPolicy(child.path))
            .workspaceReleasePreauthorized,
        isFalse,
      );
    },
  );

  test(
    'revoking and reopening a tree never restores previous inherited grants',
    () async {
      final fixture = await Directory.systemTemp.createTemp(
        'gcm-policy-revoke-',
      );
      addTearDown(() => fixture.delete(recursive: true));
      final root = await Directory('${fixture.path}/tree').create();
      final first = await Directory('${root.path}/first').create();
      final second = await Directory('${root.path}/second').create();
      final registry = DirectoryRegistry(File('${fixture.path}/registry.json'));
      await registry.setCleanupPolicy(root.path, treePreauthorization: true);
      await registry.registerKubernetesNamespace(
        await first.resolveSymbolicLinks(),
        'local',
        'uid',
      );
      await registry.register(second.path, 'original');
      expect(
        (await registry.cleanupPolicy(first.path))
            .workspaceReleasePreauthorized,
        isTrue,
      );

      await registry.setCleanupPolicy(root.path, treePreauthorization: false);
      expect(
        (await registry.cleanupPolicy(first.path))
            .workspaceReleasePreauthorized,
        isFalse,
      );
      await registry.setCleanupPolicy(root.path, treePreauthorization: true);
      expect(
        (await registry.cleanupPolicy(first.path))
            .workspaceReleasePreauthorized,
        isFalse,
      );

      await registry.setCleanupPolicy(
        second.path,
        workspacePreauthorization: true,
        longTermRetention: true,
      );
      await second.rename('${fixture.path}/old-second');
      await second.create();
      await registry.register(second.path, 'replacement');
      final replacement = await registry.cleanupPolicy(second.path);
      expect(replacement.workspaceReleasePreauthorized, isFalse);
      expect(replacement.longTermRetention, isFalse);
      expect(replacement.workspacePreauthorization, isNull);
      expect(await registry.query(second.path), ['replacement']);
      final fresh = await Directory('${root.path}/fresh').create();
      await registry.register(fresh.path, 'new');
      expect(
        (await registry.cleanupPolicy(fresh.path))
            .workspaceReleasePreauthorized,
        isTrue,
      );
    },
  );
}
