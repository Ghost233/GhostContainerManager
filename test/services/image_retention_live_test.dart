import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/docker_container_bridge.dart';
import 'package:ghost_container_manager/bridge/project_cli_adapter.dart';
import 'package:ghost_container_manager/services/container_service.dart';
import 'package:ghost_container_manager/services/errors.dart';
import 'package:ghost_container_manager/services/image_deletion_audit.dart';
import 'package:ghost_container_manager/services/image_service.dart';
import 'package:ghost_container_manager/services/project_service.dart';

void main() {
  final verifyAudit =
      Platform.environment['GCM_TEST_IMAGE_DELETION_AUDIT'] == '1';
  final live =
      verifyAudit || Platform.environment['GCM_TEST_IMAGE_RETENTION'] == '1';
  test(
    'retention protects isolated Docker images across deletion entry points',
    () async {
      final prefix = verifyAudit ? 'gcm75' : 'gcm74';
      final project = '$prefix-${DateTime.now().microsecondsSinceEpoch}';
      final owner = '$project-owner';
      final archive = '$project-archive';
      final source = '$archive-image:latest';
      final alias = '$project:keep';
      final target = '$localRegistryPrefix/$source';
      final reclaim = '$owner-image:latest';
      final registry = '$project-registry';
      final temp = await Directory.systemTemp.createTemp('$prefix-');
      final auditFile = File('${temp.path}/audit.sqlite3');
      final audit = verifyAudit ? ImageDeletionAudit(auditFile) : null;
      final bridge = DockerContainerBridge(
        processStarter: (args) => Process.start('docker', [
          ...args,
          if (args case ['image', 'ls', ...]) ...[
            '--filter',
            'reference=$project*',
            '--filter',
            'reference=$localRegistryPrefix/$project*',
          ],
          if (args case ['container', 'ls', ...]) ...[
            '--filter',
            'name=$project',
          ],
        ]),
      );
      final containers = ContainerService(bridge: bridge);
      final images = ImageService(
        bridge: bridge,
        containerService: containers,
        deletionAudit: audit,
      );
      final projects = ProjectService(
        cli: _IsolatedProjectCli(bridge),
        containerService: containers,
        imageService: images,
        resourceDirectory: '${temp.path}/records',
      );
      var registryAttempted = false;
      String? digestReference;

      Future<String> docker(List<String> args) async {
        final result = await bridge.cliRun(args);
        expect(result.exitCode, 0, reason: '$args: ${result.combinedOutput}');
        return result.combinedOutput;
      }

      final kept = isA<ImageDeletionBlocked>().having(
        (error) => error.reason,
        'reason',
        'keep',
      );
      final missing = isA<GcmException>().having(
        (error) => error.code,
        'code',
        GcmErrorCode.notFound,
      );

      try {
        // Refuse to use an existing registry. This test owns its entire fixture.
        final registryUri = Uri.parse('http://$localRegistryPrefix/v2/');
        try {
          final socket = await Socket.connect(
            registryUri.host,
            registryUri.port,
          );
          await socket.close();
          fail('$localRegistryPrefix must be free for the isolated registry.');
        } on SocketException {
          // The failed-push scenarios run while no registry is listening.
        }
        final archivePath = '${temp.path}/root.tar';
        await File('${temp.path}/sample').writeAsString(project);
        final tar = await Process.run('tar', [
          '-cf',
          archivePath,
          '-C',
          temp.path,
          'sample',
        ]);
        expect(tar.exitCode, 0, reason: tar.stderr.toString());
        await docker(['image', 'import', archivePath, source]);
        final imageId = images.requireImageId(await images.inspect(source));
        await docker(['image', 'tag', source, alias]);
        final candidate = await projects.recordProjectResource(
          project: archive,
          kind: 'image',
          reference: source,
          purpose: 'isolated collected result',
          temporary: true,
          resultsCollected: true,
        );
        final plan = await projects.planProjectCleanup(project: archive);
        if (audit != null) expect(audit.query(limit: 1, offset: 0).total, 0);
        final candidateId = candidate['id'] as String;
        expect(
          (plan['candidates'] as List).map((row) => (row as Map)['id']),
          contains(candidateId),
        );
        final retained = await projects.recordProjectResource(
          project: project,
          kind: 'image',
          reference: alias,
          purpose: 'cross-project keep',
          keep: true,
        );
        final cleanup = await projects.executeProjectCleanup(
          project: archive,
          planId: plan['planId'] as String,
          approved: [candidateId],
        );
        expect(cleanup['skipped'], [
          {'id': candidateId, 'reason': 'keep'},
        ]);
        for (final reference in [source, alias, imageId]) {
          await expectLater(
            images.delete(reference, source: ImageDeletionSource.ui),
            throwsA(kept),
          );
        }
        await expectLater(
          projects.publishProject(project: archive, name: 'image'),
          throwsA(
            isA<GcmException>().having(
              (error) => error.hint,
              'hint',
              contains('keep'),
            ),
          ),
        );
        expect(images.requireImageId(await images.inspect(target)), imageId);
        await projects.releaseProjectResourceKeep(
          project: project,
          recordId: retained['id'] as String,
        );
        if (audit != null) {
          // Docker refuses rm by ID while several named references exist.
          await expectLater(
            images.delete(imageId, source: ImageDeletionSource.mcp),
            throwsA(isA<GcmException>()),
          );
        }
        await expectLater(
          projects.publishProject(project: archive, name: 'image'),
          throwsA(isA<GcmException>()),
        );
        expect(images.requireImageId(await images.inspect(target)), imageId);
        await images.delete(target);
        await expectLater(
          projects.publishProject(project: archive, name: 'image'),
          throwsA(isA<GcmException>()),
        );
        await expectLater(images.inspect(target), throwsA(missing));
        expect(images.requireImageId(await images.inspect(source)), imageId);

        final stalePlan = await projects.planProjectCleanup(project: archive);
        await docker([
          'image',
          'import',
          '--change',
          'LABEL com.ghost233.project=$owner',
          archivePath,
          reclaim,
        ]);
        final replacementId = images.requireImageId(
          await images.inspect(reclaim),
        );
        await docker(['image', 'tag', reclaim, source]);
        final staleCleanup = await projects.executeProjectCleanup(
          project: archive,
          planId: stalePlan['planId'] as String,
          approved: [candidateId],
        );
        expect(staleCleanup['skipped'], [
          {'id': candidateId, 'reason': 'identityChanged'},
        ], reason: '$staleCleanup');
        expect(
          images.requireImageId(await images.inspect(source)),
          replacementId,
        );
        await docker(['image', 'tag', imageId, source]);
        final currentPlan = await projects.planProjectCleanup(project: archive);
        final allowedCleanup = await projects.executeProjectCleanup(
          project: archive,
          planId: currentPlan['planId'] as String,
          approved: [candidateId],
        );
        expect(allowedCleanup['deleted'], [candidateId]);
        await expectLater(images.inspect(source), throwsA(missing));
        await docker(['image', 'tag', imageId, source]);

        registryAttempted = true;
        await docker([
          'run',
          '-d',
          '--pull=never',
          '--name',
          registry,
          '-p',
          '$localRegistryPrefix:5000',
          'registry:2',
        ]);
        final http = HttpClient()
          ..connectionTimeout = const Duration(seconds: 2);
        try {
          final ready = DateTime.now().add(const Duration(seconds: 20));
          while (true) {
            try {
              final response = await (await http.getUrl(registryUri)).close();
              await response.drain<void>();
              if (response.statusCode == 200) break;
            } on SocketException {
              if (DateTime.now().isAfter(ready)) rethrow;
            } on HttpException {
              if (DateTime.now().isAfter(ready)) rethrow;
            }
            if (DateTime.now().isAfter(ready)) {
              fail('Registry did not become ready');
            }
            await Future<void>.delayed(const Duration(milliseconds: 100));
          }
        } finally {
          http.close(force: true);
        }
        final archiveKeep = await projects.recordProjectResource(
          project: project,
          kind: 'image',
          reference: alias,
          purpose: 'protect archived content',
          keep: true,
        );
        final published = await projects.publishProject(
          project: archive,
          name: 'image',
          deleteLocal: true,
          expectedImageId: imageId,
        );
        expect(published.retainedLocal.map((row) => row.reason), [
          'keep',
          'keep',
        ]);
        final push = await docker(['image', 'push', target]);
        final digest = RegExp(r'digest: (sha256:[0-9a-f]{64})')
            .firstMatch(push)!
            .group(1);
        digestReference = '$localRegistryPrefix/$archive-image@$digest';
        await docker(['image', 'pull', digestReference]);
        expect(
          images.requireImageId(await images.inspect(digestReference)),
          imageId,
        );
        await expectLater(images.delete(digestReference), throwsA(kept));
        await projects.releaseProjectResourceKeep(
          project: project,
          recordId: archiveKeep['id'] as String,
        );
        final allowed = await projects.publishProject(
          project: archive,
          name: 'image',
          deleteLocal: true,
          expectedImageId: imageId,
        );
        expect(allowed.retainedLocal, isEmpty);
        await expectLater(images.inspect(source), throwsA(missing));
        await expectLater(images.inspect(target), throwsA(missing));

        final beforePreview = audit?.query(limit: 1, offset: 0).total;
        final preview = await projects.reclaimProject(
          project: owner,
          dryRun: true,
        );
        expect(audit?.query(limit: 1, offset: 0).total, beforePreview);
        expect(preview.imageCandidates.keys, [reclaim]);
        final reclaimKeep = await projects.recordProjectResource(
          project: owner,
          kind: 'image',
          reference: reclaim,
          purpose: 'keep added after reclaim preview',
          keep: true,
        );
        final blocked = await projects.reclaimProject(
          project: owner,
          approvedImages: preview.imageCandidates,
        );
        expect(blocked.retainedImages.single.reason, 'keep');
        await projects.releaseProjectResourceKeep(
          project: owner,
          recordId: reclaimKeep['id'] as String,
        );
        final reclaimed = await projects.reclaimProject(
          project: owner,
          approvedImages: preview.imageCandidates,
        );
        expect(reclaimed.deletedImages, [reclaim]);
        await expectLater(images.inspect(reclaim), throwsA(missing));
        if (audit != null) {
          final reopened = ImageDeletionAudit(auditFile);
          final entries = reopened.query(limit: 50, offset: 0).entries;
          List<({Object? result, Object? reason})> outcomes(String source) => [
            for (final e in entries)
              if (e['source'] == source)
                (result: e['result'], reason: e['reason']),
          ];
          expect(outcomes('approvedCleanup'), [
            (result: 'deleted', reason: 'eligible'),
            (result: 'retained', reason: 'identityChanged'),
            (result: 'retained', reason: 'keep'),
          ]);
          expect(outcomes('publishRollback'), [
            (result: 'deleted', reason: 'eligible'),
            (result: 'retained', reason: 'keep'),
          ]);
          expect(outcomes('publishDeleteLocal'), [
            (result: 'deleted', reason: 'eligible'),
            (result: 'deleted', reason: 'eligible'),
            (result: 'retained', reason: 'keep'),
            (result: 'retained', reason: 'keep'),
          ]);
          expect(outcomes('projectReclaim'), [
            (result: 'deleted', reason: 'eligible'),
            (result: 'retained', reason: 'keep'),
          ]);
          expect(
            outcomes('ui'),
            List.filled(3, (result: 'retained', reason: 'keep')),
          );
          expect(outcomes('mcp').single.result, 'failed');
          expect(
            reopened
                .query(
                  project: owner,
                  reference: reclaim,
                  result: 'deleted',
                  limit: 1,
                  offset: 0,
                )
                .total,
            1,
          );
        }
      } finally {
        if (registryAttempted) {
          await bridge.cliRun(['container', 'rm', '-f', '-v', registry]);
        }
        for (final reference in [
          ?digestReference,
          target,
          source,
          alias,
          reclaim,
        ]) {
          await bridge.cliRun(['image', 'rm', reference]);
        }
        await temp.delete(recursive: true);
      }
    },
    skip: live ? false : 'Set GCM_TEST_IMAGE_RETENTION=1 with registry:2 cached locally and port 5056 free.',
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

class _IsolatedProjectCli extends BridgeProjectCli {
  _IsolatedProjectCli(super.bridge);

  @override
  Future<BridgeCommandResult> run(List<String> args, {Duration? timeout}) {
    // Disk accounting is global, unrelated to the isolated image writes.
    if (args case ['system', 'df', ...]) {
      return Future.value(
        const BridgeCommandResult(
          exitCode: 0,
          stdout: '{"Size":"0B"}',
          stderr: '',
        ),
      );
    }
    return super.run(args, timeout: timeout);
  }
}
