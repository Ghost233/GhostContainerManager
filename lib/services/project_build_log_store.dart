import 'dart:convert';
import 'dart:io';

abstract class ProjectBuildLogStore {
  Future<String> write({
    required String project,
    required String imageName,
    required String dockerfile,
    required String stage,
    required String reason,
    required String logTail,
  });

  Future<String?> readLatest({
    required String project,
    required String imageName,
  });
}

class FileProjectBuildLogStore implements ProjectBuildLogStore {
  FileProjectBuildLogStore({
    required this.directory,
    DateTime Function()? clock,
    this.maxFiles = defaultMaxFiles,
    this.maxLogBytes = defaultMaxLogBytes,
  }) : _clock = clock ?? DateTime.now;

  static const int defaultMaxFiles = 20;
  static const int defaultMaxLogBytes = 1024 * 1024;

  final String directory;
  final DateTime Function() _clock;
  final int maxFiles;
  final int maxLogBytes;
  int _sequence = 0;

  static String _sanitizeFilePart(String value) =>
      value.replaceAll(RegExp(r'[:/\\]|\.\.'), '-');

  static String _truncateTailUtf8(String input, int maxBytes) {
    if (maxBytes <= 0) return '';
    final bytes = utf8.encode(input);
    if (bytes.length <= maxBytes) return input;
    var start = bytes.length - maxBytes;
    // Advance past UTF-8 continuation bytes (10xxxxxx) to avoid splitting a rune.
    while (start < bytes.length && (bytes[start] & 0xC0) == 0x80) {
      start++;
    }
    return utf8.decode(bytes.sublist(start));
  }

  @override
  Future<String> write({
    required String project,
    required String imageName,
    required String dockerfile,
    required String stage,
    required String reason,
    required String logTail,
  }) async {
    final directory = Directory(this.directory);
    await directory.create(recursive: true);
    final now = _clock().toUtc();
    final sequence = (_sequence++).toString().padLeft(6, '0');
    final safeProject = _sanitizeFilePart(project);
    final safeImage = _sanitizeFilePart(imageName);
    final file = File(
      '${directory.path}/${now.microsecondsSinceEpoch}-$sequence-$safeProject-$safeImage.log',
    );
    final boundedTail = _truncateTailUtf8(logTail, maxLogBytes);
    final content = StringBuffer()
      ..writeln('project: $project')
      ..writeln('name: $imageName')
      ..writeln('dockerfile: $dockerfile')
      ..writeln('timestamp: ${now.toIso8601String()}')
      ..writeln('stage: $stage')
      ..writeln('reason: $reason')
      ..writeln('--- output tail (up to 1000 lines) ---')
      ..write(boundedTail);
    await file.writeAsString(content.toString(), flush: true);

    final logs = <File>[];
    await for (final entity in directory.list(followLinks: false)) {
      if (entity is File && entity.path.endsWith('.log')) logs.add(entity);
    }
    logs.sort((a, b) => a.path.compareTo(b.path));
    while (logs.length > maxFiles) {
      try {
        await logs.removeAt(0).delete();
      } on PathNotFoundException {
        // Ignore concurrent deletion by another build write.
      }
    }
    return file.path;
  }

  @override
  Future<String?> readLatest({
    required String project,
    required String imageName,
  }) async {
    final suffix =
        '-${_sanitizeFilePart(project)}-${_sanitizeFilePart(imageName)}.log';
    final logs = <File>[];
    try {
      await for (final entity in Directory(
        directory,
      ).list(followLinks: false)) {
        if (entity is File && entity.path.endsWith(suffix)) logs.add(entity);
      }
    } on FileSystemException {
      return null;
    }
    if (logs.isEmpty) return null;
    logs.sort((a, b) => a.path.compareTo(b.path));
    for (final file in logs.reversed) {
      try {
        final content = await file.readAsString();
        final lines = content.split('\n');
        if (lines.length >= 2 &&
            lines[0] == 'project: $project' &&
            lines[1] == 'name: $imageName') {
          return content;
        }
      } on FileSystemException {
        continue;
      }
    }
    return null;
  }
}
