import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../bridge/container_bridge.dart';

final dockerVolumeName = RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9_.-]*$');
const composeVolumeRole = 'com.docker.compose.volume';

typedef DockerVolumeMount = ({String name, String source, String destination});

List<DockerVolumeMount> dockerVolumeMounts(Object? container) {
  final mounts = container is Map ? container['Mounts'] : null;
  if (mounts is! List) throw const FormatException('Docker mounts incomplete');
  return [
    for (final mount in mounts)
      if (mount
          case {
            'Type': 'volume',
            'Name': final String name,
            'Source': final String source,
            'Destination': final String destination,
          }
          when dockerVolumeName.hasMatch(name) &&
              source.startsWith('/') &&
              destination.startsWith('/'))
        (name: name, source: source, destination: destination)
      else if (mount is! Map ||
          !const {'bind', 'tmpfs', 'npipe', 'image'}.contains(mount['Type']))
        throw const FormatException('Docker mount identity incomplete'),
  ];
}

Future<Map<String, dynamic>?> readDockerVolume(
  Future<BridgeCommandResult> Function(List<String>) run,
  String name,
) async {
  if (!(await readDockerVolumeNames(run)).contains(name)) return null;
  return inspectDockerVolume(run, name);
}

Future<Set<String>> readDockerVolumeNames(
  Future<BridgeCommandResult> Function(List<String>) run,
) async {
  final inventory = await run(['volume', 'ls', '--quiet']);
  if (!inventory.ok || inventory.outputMayBeIncomplete) {
    throw const FormatException('Docker volume list incomplete');
  }
  final names = inventory.stdout.trim().split(RegExp(r'\s+'));
  if (names.length == 1 && names.single.isEmpty) return {};
  if (names.any((name) => !dockerVolumeName.hasMatch(name)) ||
      names.toSet().length != names.length) {
    throw const FormatException('Docker volume names incomplete');
  }
  return names.toSet();
}

Future<Map<String, dynamic>> inspectDockerVolume(
  Future<BridgeCommandResult> Function(List<String>) run,
  String name,
) async {
  final result = await run(['volume', 'inspect', name]);
  if (!result.ok || result.outputMayBeIncomplete) {
    throw const FormatException('Docker volume inspect incomplete');
  }
  final decoded = jsonDecode(result.stdout);
  if (decoded is! List ||
      decoded.length != 1 ||
      decoded.single is! Map<String, dynamic> ||
      (decoded.single as Map)['Name'] != name) {
    throw const FormatException('Docker volume inspect shape');
  }
  return decoded.single as Map<String, dynamic>;
}

String? dockerVolumeIdentity(Map<String, dynamic> row, String engine) {
  final created = row['CreatedAt'];
  final mountpoint = row['Mountpoint'];
  final labels = row['Labels'];
  final options = row['Options'];
  if (created is! String ||
      DateTime.tryParse(created) == null ||
      mountpoint is! String ||
      !mountpoint.startsWith('/') ||
      labels is! Map<String, dynamic> ||
      labels.values.any((value) => value is! String) ||
      row['Driver'] != 'local' ||
      row['Scope'] != 'local' ||
      !row.containsKey('Options') ||
      (options != null && (options is! Map || options.isNotEmpty))) {
    return null;
  }
  return sha256
      .convert(
        utf8.encode(
          jsonEncode([
            engine,
            row['Name'],
            created,
            mountpoint,
            for (final key in labels.keys.toList()..sort()) [key, labels[key]],
          ]),
        ),
      )
      .toString();
}
