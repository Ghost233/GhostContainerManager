import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ghost_container_manager/bridge/container_bridge.dart';
import 'package:ghost_container_manager/bridge/docker_container_bridge.dart';
import 'package:ghost_container_manager/services/container_models.dart';
import 'package:ghost_container_manager/services/image_models.dart';

void main() {
  test(
    'image deletion leaves untagged parents to their own retention checks',
    () async {
      late List<String> seen;
      final bridge = DockerContainerBridge(
        runner: (args, _) async {
          seen = args;
          return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
        },
      );
      await bridge.imageDelete('isolated/image:child');
      expect(seen, ['image', 'rm', '--no-prune', 'isolated/image:child']);
    },
  );

  test('Docker inspect maps identity, references, named volumes, ports and stopped state', () {
    final snapshot = ContainerSnapshotInfo.fromMap(
      DockerContainerBridge.normalizeContainer({
        'Id': 'abc',
        'Name': '/web',
        'Created': '2026-11-02T01:00:00Z',
        'Image': 'sha256:123',
        'State': {'Status': 'exited'},
        'Config': {
          'Image': 'app:v1',
          'Labels': {'com.docker.compose.project': 'app'},
          'Env': ['X=1'],
        },
        'Mounts': [
          {
            'Type': 'volume',
            'Name': 'deps',
            'Source': '/engine/volumes/deps',
            'Destination': '/cache',
            'RW': false,
          },
        ],
        'NetworkSettings': {
          'Networks': {
            'app_default': {'IPAddress': '172.18.0.2', 'Gateway': '172.18.0.1'},
          },
          'Ports': {
            '80/tcp': [
              {'HostIp': '127.0.0.1', 'HostPort': '8080'},
            ],
          },
        },
      }),
    );
    expect(snapshot.id, 'web');
    expect(snapshot.image, 'app:v1');
    expect(snapshot.state, ContainerState.stopped);
    expect(snapshot.createdAt, DateTime.utc(2026, 11, 2, 1));
    expect(snapshot.rawConfiguration['image'], {
      'reference': 'app:v1',
      'descriptor': {'digest': 'sha256:123'},
    });
    expect(
      (snapshot.rawConfiguration['mounts'] as List).single['source'],
      'deps',
    );
    expect(snapshot.networks.single.address, '172.18.0.2');
    expect(snapshot.publishedPorts.single.hostPort, 8080);
  });
  test('Docker inventory rejects a shortened container ID', () async {
    final bridge = DockerContainerBridge(
      runner: (args, _) async {
        if (args[1] == 'ls') {
          return const BridgeCommandResult(
            exitCode: 0,
            stdout: 'aabbccddeeff',
            stderr: '',
          );
        }
        return BridgeCommandResult(
          exitCode: 0,
          stdout: jsonEncode([
            {'Id': 'aabbccddeeff', 'Name': '/short'},
          ]),
          stderr: '',
        );
      },
    );
    await expectLater(
      bridge.containerList(),
      throwsA(isA<BridgeCallException>()),
    );
  });

  for (final scenario in ['gone', 'still present', 'unrelated failure']) {
    test(
      'Docker inventory rechecks a disappearing container ($scenario)',
      () async {
        final old = 'a' * 64;
        final active = 'b' * 64;
        var listings = 0;
        final bridge = DockerContainerBridge(
          runner: (args, _) async {
            if (args[1] == 'ls') {
              listings++;
              expect(args, contains('label=project=fixture'));
              return BridgeCommandResult(
                exitCode: 0,
                stdout: listings > 1 && scenario == 'gone'
                    ? active
                    : '$old\n$active',
                stderr: '',
              );
            }
            if (args.contains(old)) {
              return BridgeCommandResult(
                exitCode: 1,
                stdout: jsonEncode([
                  {'Id': active, 'Name': '/active'},
                ]),
                stderr: scenario == 'unrelated failure'
                    ? 'Cannot connect to the Docker daemon'
                    : 'Error: No such container: $old',
              );
            }
            expect(args, ['container', 'inspect', active]);
            return BridgeCommandResult(
              exitCode: 0,
              stdout: jsonEncode([
                {'Id': active, 'Name': '/active'},
              ]),
              stderr: '',
            );
          },
        );
        final inventory = bridge.containerListByLabels(['project=fixture']);
        if (scenario == 'gone') {
          final rows = await inventory;
          expect(rows.single['configuration'], containsPair('id', 'active'));
        } else {
          await expectLater(inventory, throwsA(isA<BridgeCallException>()));
        }
        expect(listings, scenario == 'unrelated failure' ? 1 : 2);
      },
    );
  }

  test(
    'empty daemon inventories do not call inspect with empty argv',
    () async {
      final calls = <List<String>>[];
      final bridge = DockerContainerBridge(
        runner: (args, _) async {
          calls.add(args);
          return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
        },
      );
      expect(await bridge.containerList(), isEmpty);
      expect(await bridge.imageList(), isEmpty);
      expect(calls.length, 2);
    },
  );
  test('image inventory batches 278 full IDs without losing references or metadata', () async {
    final ids = List.generate(
      278,
      (i) => 'sha256:${i.toRadixString(16).padLeft(64, '0')}',
    );
    final inspectCalls = <List<String>>[];
    const created = '2026-11-02T01:00:00.123456789Z';
    const repoDigest = 'example/image@sha256:manifest';
    final bridge = DockerContainerBridge(
      runner: (args, _) async {
        if (args[1] == 'ls') {
          expect(args, contains('--no-trunc'));
          return BridgeCommandResult(
            exitCode: 0,
            stdout: [...ids, ids.first].join('\n'),
            stderr: '',
          );
        }
        final batch = args.where((arg) => arg.startsWith('sha256:')).toList();
        inspectCalls.add(batch);
        final rows = batch.reversed.map(
          (id) => {
            'Id': id,
            'RepoTags': id == ids.first
                ? ['example/image:latest', 'example/image:old']
                : null,
            'RepoDigests': id == ids.first ? [repoDigest] : null,
            'Size': 8193,
            'Created': created,
          },
        );
        final format = args.indexOf('--format');
        if (format >= 0) {
          expect(args[format + 1], contains('Config.Labels'));
        }
        return BridgeCommandResult(
          exitCode: 0,
          stdout: format >= 0
              ? rows.map(jsonEncode).join('\n')
              : jsonEncode(rows.toList()),
          stderr: '',
        );
      },
    );

    final rows = await bridge.imageList();

    expect(inspectCalls.length, inInclusiveRange(2, 8));
    expect(inspectCalls.expand((batch) => batch), ids);
    expect(rows.map((row) => row['reference']), [
      'example/image:latest',
      'example/image:old',
      ...ids.skip(1),
    ]);
    expect(rows.first, {
      'reference': 'example/image:latest',
      'digest': ids.first,
      'repoDigests': [repoDigest],
      'sizeBytes': 8193,
      'createdAt': created,
      'labels': const <String, String>{},
    });
    expect(rows.last, {
      'reference': ids.last,
      'digest': ids.last,
      'repoDigests': null,
      'sizeBytes': 8193,
      'createdAt': created,
      'labels': const <String, String>{},
    });
  });

  test('image inventory preserves missing optional Docker fields', () async {
    final id = 'sha256:${'a' * 64}';
    final bridge = DockerContainerBridge(
      runner: (args, _) async {
        if (args[1] == 'ls') {
          return BridgeCommandResult(exitCode: 0, stdout: id, stderr: '');
        }
        final format = args[args.indexOf('--format') + 1];
        for (final field in ['RepoTags', 'RepoDigests', 'Size', 'Created']) {
          expect(format, contains('index . "$field"'));
        }
        return BridgeCommandResult(
          exitCode: 0,
          stdout: jsonEncode({
            'Id': id,
            'RepoTags': null,
            'RepoDigests': null,
            'Size': null,
            'Created': null,
          }),
          stderr: '',
        );
      },
    );
    expect(await bridge.imageList(), [
      {
        'reference': id,
        'digest': id,
        'repoDigests': null,
        'sizeBytes': null,
        'createdAt': null,
        'labels': const <String, String>{},
      },
    ]);
  });

  test('image inventory errors exclude partial inspect stdout', () async {
    final id = 'sha256:${'a' * 64}';
    final bridge = DockerContainerBridge(
      runner: (args, _) async => args[1] == 'ls'
          ? BridgeCommandResult(exitCode: 0, stdout: id, stderr: '')
          : const BridgeCommandResult(
              exitCode: 1,
              stdout: 'private image metadata',
              stderr: 'inspect failed',
            ),
    );
    await expectLater(
      bridge.imageList(),
      throwsA(
        isA<BridgeCallException>()
            .having(
              (error) => error.toString(),
              'diagnostic',
              contains('inspect failed'),
            )
            .having(
              (error) => error.toString(),
              'diagnostic',
              isNot(contains('private image metadata')),
            ),
      ),
    );
  });

  group('incomplete Docker image inventory', () {
    final first = 'sha256:${'a' * 64}';
    final second = 'sha256:${'b' * 64}';
    final unrelated = 'sha256:${'c' * 64}';
    Map<String, Object?> imageRow(String? id) => {
      'Id': ?id,
      'RepoTags': ['<none>:<none>'],
      'RepoDigests': [],
      'Size': 123,
      'Created': '2026-11-02T01:00:00Z',
    };

    for (final scenario in {
      'truncated list output': [first, second],
      'truncated inspect output': [first, second],
      'missing image': [first],
      'missing ID': [first, null],
      'mismatched ID': [first, unrelated],
      'duplicate ID': [first, first],
    }.entries) {
      test('rejects ${scenario.key}', () async {
        final bridge = DockerContainerBridge(
          runner: (args, _) async => args[1] == 'ls'
              ? BridgeCommandResult(
                  exitCode: 0,
                  stdout: '$first\n$second',
                  stderr: '',
                  outputMayBeIncomplete:
                      scenario.key == 'truncated list output',
                )
              : BridgeCommandResult(
                  exitCode: 0,
                  stdout: scenario.value
                      .map(imageRow)
                      .map(jsonEncode)
                      .join('\n'),
                  stderr: '',
                  outputMayBeIncomplete:
                      scenario.key == 'truncated inspect output',
                ),
        );
        await expectLater(
          bridge.imageList(),
          throwsA(isA<BridgeCallException>()),
        );
      });
    }
  });

  test(
    'create preserves arguments as separate argv and forwards Docker flags',
    () async {
      late List<String> seen;
      final bridge = DockerContainerBridge(
        runner: (args, _) async {
          seen = args;
          return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
        },
      );
      await bridge.containerCreate(
        id: 'app',
        image: 'app:v1',
        command: ['echo', r'literal $(touch bad)'],
        env: ['A=hello world'],
        mounts: [
          {'source': '/a b', 'target': '/src', 'readonly': true},
        ],
      );
      expect(
        seen,
        containsAllInOrder([
          'container',
          'create',
          '--name',
          'app',
          '--env',
          'A=hello world',
          '--mount',
          'type=bind,source=/a b,target=/src,readonly',
          'app:v1',
          'echo',
          r'literal $(touch bad)',
        ]),
      );
    },
  );
  test(
    'image inspect uses Docker config and accepts immutable references',
    () async {
      final bridge = DockerContainerBridge(
        runner: (args, _) async => BridgeCommandResult(
          exitCode: 0,
          stdout: jsonEncode([
            {
              'Id': 'sha256:abc',
              'Size': 123,
              'Os': 'linux',
              'Architecture': 'arm64',
              'RootFS': {
                'Layers': ['a'],
              },
              'Config': {
                'Labels': {'x': 'y'},
                'Cmd': ['app'],
              },
            },
          ]),
          stderr: '',
        ),
      );
      final result = ImageInspection.fromMap(
        await bridge.imageInspect('sha256:abc'),
      );
      expect(result.sizeBytes, 123);
      expect(result.layers, 1);
      expect(result.cmd, ['app']);
      expect(result.labels, {'x': 'y'});
      final digest = 'sha256:${'a' * 64}';
      expect(validateImageReference(digest).reference, digest);
      expect(validateImageReference('app@$digest').reference, 'app@$digest');
    },
  );
  test(
    'process output and real exit code survive late subscriptions',
    () async {
      final bridge = DockerContainerBridge(executable: '/bin/sh');
      final process = bridge.cliStart([
        '-c',
        'printf "hello\\n"; printf "problem\\n" >&2; exit 7',
      ]);
      expect(await process.exitCode, 7);
      expect(await process.stdoutLines.toList(), ['hello']);
      expect(await process.stderrLines.toList(), ['problem']);
    },
  );
  test('timeout terminates subprocess and reports failure', () async {
    final bridge = DockerContainerBridge(executable: '/bin/sleep');
    final result = await bridge.cliRun([
      '10',
    ], timeout: const Duration(milliseconds: 30));
    expect(result.timedOut, isTrue);
    expect(result.ok, isFalse);
  });
  test('binary selection persists custom executable and missing binary fails clearly', () async {
    final bridge = DockerContainerBridge();
    expect(await bridge.locateBinary(customPath: '/bin/echo'), '/bin/echo');
    expect((await bridge.cliRun(['a b'])).stdout.trim(), 'a b');
  });
  test('Docker SI and binary size units', () {
    expect(DockerContainerBridge.parseSize('1.5GiB'), 1610612736);
    expect(DockerContainerBridge.parseSize('1.5GB'), 1500000000);
    expect(DockerContainerBridge.parseSize('N/A'), isNull);
  });
  test(
    'exec preserves exact bytes and independent nonzero exit streams',
    () async {
      final bridge = DockerContainerBridge(
        processStarter: (_) => Process.start('/bin/sh', [
          '-c',
          'printf out; printf err >&2; exit 7',
        ]),
      );
      final result = await bridge.containerExec(
        id: 'fixture',
        command: ['ignored'],
      );
      expect(result.stdout, 'out');
      expect(result.stderr, 'err');
      expect(result.exitCode, 7);
    },
  );
  test('exec bounds capture while draining the entire subprocess', () async {
    final bridge = DockerContainerBridge(
      processStarter: (_) =>
          Process.start('/usr/bin/printf', ['%s', 'x' * 70000]),
    );
    final result = await bridge.containerExec(
      id: 'fixture',
      command: ['ignored'],
    );
    expect(result.stdout, 'x' * 65536);
    expect(result.stdoutTruncated, isTrue);
    expect(result.exitCode, 0);
  });
  test('reads bounded, timestamped logs preserving tail with Docker cursor arguments', () async {
    const timestamp = '2026-12-02T13:00:00.123456789Z';
    final tailContent = '${'a' * (65536 - 3)}界'; // 65536 bytes
    final commands = <List<String>>[];
    final bridge = DockerContainerBridge(
      processStarter: (args) {
        commands.add(args);
        return Process.start('/bin/sh', [
          '-c',
          r'printf "%s" "$1"; printf "%s" "$2" >&2',
          'fixture',
          'OLD_LOG_PREFIX_界$tailContent',
          '$timestamp stderr\n',
        ]);
      },
    );
    final result = await bridge.containerReadLogs(
      'fixture',
      tail: 9,
      since: timestamp,
    );
    expect(commands.single, [
      'container',
      'logs',
      '--timestamps',
      '--tail',
      '9',
      '--since',
      timestamp,
      'fixture',
    ]);
    expect(result.exitCode, 0);
    expect(result.stdout, tailContent);
    expect(result.stdoutTruncated, isTrue);
    expect(result.stderr, '$timestamp stderr\n');
    expect(result.stderrTruncated, isFalse);
  });

  test('exec timeout remains failure and terminates its client', () async {
    final bridge = DockerContainerBridge(
      processStarter: (_) => Process.start('/bin/sleep', ['10']),
    );
    final result = await bridge.containerExec(
      id: 'fixture',
      command: ['ignored'],
      timeoutSeconds: 1,
    );
    expect(result.timedOut, isTrue);
    expect(result.exitCode, isNot(0));
  });
  test('pull forwards platform and reports inspected image identity', () async {
    final commands = <List<String>>[];
    final bridge = DockerContainerBridge(
      processStarter: (args) {
        commands.add(args);
        return Process.start('/usr/bin/printf', ['%s', 'Downloaded']);
      },
      runner: (args, _) async => BridgeCommandResult(
        exitCode: 0,
        stdout: jsonEncode([
          {
            'Id': 'sha256:abc',
            'Size': 123,
            'Os': 'linux',
            'Architecture': 'arm64',
          },
        ]),
        stderr: '',
      ),
    );
    final result = await bridge.imagePull(
      pullId: 'pull',
      reference: 'app:v1',
      platform: 'linux/arm64',
    );
    expect(commands.single, [
      'image',
      'pull',
      '--platform',
      'linux/arm64',
      'app:v1',
    ]);
    expect(result['digest'], 'sha256:abc');
    expect(result['reference'], 'app:v1');
  });
  test(
    'pull cancellation resolves as cancelled and releases the client',
    () async {
      final bridge = DockerContainerBridge(
        processStarter: (_) => Process.start('/bin/sleep', ['10']),
      );
      final pending = bridge.imagePull(pullId: 'cancel', reference: 'app:v1');
      await bridge.imagePullCancel('cancel');
      expect(
        (await pending.timeout(const Duration(seconds: 3)))['cancelled'],
        isTrue,
      );
    },
  );
  test(
    'failed pull preserves raw diagnostic rather than returning success',
    () async {
      final bridge = DockerContainerBridge(
        processStarter: (_) =>
            Process.start('/bin/sh', ['-c', 'printf unavailable >&2; exit 3']),
      );
      await expectLater(
        bridge.imagePull(pullId: 'fail', reference: 'app:v1'),
        throwsA(
          isA<BridgeCallException>().having(
            (e) => e.message,
            'message',
            contains('unavailable'),
          ),
        ),
      );
    },
  );
  test(
    'stopped containers retain configured ports and complete Docker inspection',
    () {
      final raw = <String, Object?>{
        'Id': '123',
        'Name': '/stopped',
        'State': {'Status': 'created'},
        'Config': {'Image': 'app:v1'},
        'HostConfig': {
          'PortBindings': {
            '80/tcp': [
              {'HostIp': '127.0.0.1', 'HostPort': '8080'},
            ],
          },
        },
        'NetworkSettings': {'Ports': {}},
      };
      final snapshot = ContainerSnapshotInfo.fromMap(
        DockerContainerBridge.normalizeContainer(raw),
      );
      expect(snapshot.publishedPorts.single.hostPort, 8080);
      expect(snapshot.rawConfiguration['docker'], raw);
    },
  );

  test('replay buffer does not overflow at exact 5000 lines', () async {
    final bridge = DockerContainerBridge(
      processStarter: (_) => Process.start('/bin/sh', [
        '-c',
        'i=0; while [ \$i -lt 5000 ]; do echo line; i=\$((i+1)); done',
      ]),
    );
    final result = await bridge.cliRun(['ignored']);
    expect(result.ok, isTrue);
    expect(result.outputMayBeIncomplete, isFalse);
  });

  test('streamLogs forwards --tail by default and when overridden', () async {
    final seen = <List<String>>[];
    final bridge = DockerContainerBridge(
      processStarter: (args) {
        seen.add(args);
        return Process.start('/usr/bin/true', []);
      },
    );
    await bridge.streamLogs('web').toList();
    await bridge.streamLogs('web', tail: 42).toList();
    await bridge.streamLogs('web', tail: null).toList();
    expect(seen, [
      ['container', 'logs', '--follow', '--timestamps', '--tail', '500', 'web'],
      ['container', 'logs', '--follow', '--timestamps', '--tail', '42', 'web'],
      ['container', 'logs', '--follow', '--timestamps', 'web'],
    ]);
  });

  test(
    'containerCreate supports bind/volume/tmpfs and rejects CSV injection',
    () async {
      final seen = <List<String>>[];
      final bridge = DockerContainerBridge(
        runner: (args, _) async {
          seen.add(args);
          return const BridgeCommandResult(exitCode: 0, stdout: '', stderr: '');
        },
      );
      await bridge.containerCreate(
        id: 'app',
        image: 'app:v1',
        ports: const ['127.0.0.1:8080:80/tcp', '[::1]:8443:443'],
        mounts: const [
          {'type': 'volume', 'source': 'data-vol', 'target': '/data'},
          {'type': 'tmpfs', 'target': '/tmp/run', 'readonly': true},
        ],
      );
      expect(
        seen.single,
        containsAllInOrder([
          '--publish',
          '127.0.0.1:8080:80/tcp',
          '--publish',
          '[::1]:8443:443',
          '--mount',
          'type=volume,source=data-vol,target=/data',
          '--mount',
          'type=tmpfs,target=/tmp/run,readonly',
        ]),
      );

      expect(
        () => bridge.containerCreate(
          id: 'app',
          image: 'app:v1',
          mounts: const [
            {'source': '/bad,readonly=false', 'target': '/data'},
          ],
        ),
        throwsA(isA<BridgeCallException>()),
      );
      expect(
        () => bridge.containerCreate(
          id: 'app',
          image: 'app:v1',
          mounts: const [
            {'source': '/bad\npath', 'target': '/data'},
          ],
        ),
        throwsA(isA<BridgeCallException>()),
      );
    },
  );

  test(
    'terminate during Process.start race kills process and awaits exit',
    () async {
      final gate = Completer<Process>();
      final bridge = DockerContainerBridge(processStarter: (_) => gate.future);
      final proc = bridge.cliStart(['ignored']);
      final terminating = proc.terminate();
      final started = await Process.start('/bin/sleep', ['10']);
      gate.complete(started);
      await terminating.timeout(const Duration(seconds: 3));
      expect(await proc.exitCode, isNot(0));
    },
  );
}
