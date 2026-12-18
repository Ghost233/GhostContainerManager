library;

import 'errors.dart';

final _fullImageId = RegExp(r'^sha256:[0-9a-f]{64}$');

bool isFullImageId(String value) => _fullImageId.hasMatch(value);

/// Validates a user-supplied image reference and returns the normalized
/// `name:tag` form (tag-less input defaults to `:latest`, matching upstream
/// CLI behaviour).
///
/// Immutable Docker references and image IDs are accepted.
({String reference, bool defaultedTag}) validateImageReference(String raw) {
  final input = raw.trim();
  if (input.isEmpty) {
    throw GcmException(GcmErrorCode.invalidArgument, '镜像引用不能为空');
  }
  if (raw.contains('\u0000') || RegExp(r'[\x00-\x1f\x7f]').hasMatch(raw)) {
    throw GcmException(GcmErrorCode.invalidArgument, '非法镜像引用：$input');
  }
  if (RegExp(r'^(sha256:)?[0-9a-f]{12,64}$').hasMatch(input) ||
      RegExp(r'^[^-@\s][^@\s]*@sha256:[0-9a-f]{64}$').hasMatch(input)) {
    return (reference: input, defaultedTag: false);
  }
  if (input.contains('@') ||
      input.startsWith('-') ||
      RegExp(r'\s').hasMatch(input)) {
    throw GcmException(GcmErrorCode.invalidArgument, '非法镜像引用：$input');
  }
  final split = splitImageReference(input);
  if (split.name.isEmpty || (split.tag != null && split.tag!.isEmpty)) {
    throw GcmException(
      GcmErrorCode.invalidArgument,
      '非法的镜像引用：$input',
      hint: '期望 name:tag 形式（如 docker.io/library/alpine:3.19）。',
    );
  }
  if (split.tag == null) {
    return (reference: '${split.name}:latest', defaultedTag: true);
  }
  return (reference: input, defaultedTag: false);
}

/// Splits a reference into name and tag. A colon BEFORE the last slash is a
/// registry port (registry:5056/name) and does not count as a tag separator.
/// [tag] is null for untagged (dangling) references as reported by the
/// runtime after a same-name rebuild.
({String name, String? tag}) splitImageReference(String reference) {
  if (reference.contains('@') ||
      RegExp(r'^(sha256:)?[0-9a-f]{12,64}$').hasMatch(reference)) {
    return (name: reference, tag: null);
  }
  final lastSlash = reference.lastIndexOf('/');
  final lastColon = reference.lastIndexOf(':');
  if (lastColon > lastSlash) {
    return (
      name: reference.substring(0, lastColon),
      tag: reference.substring(lastColon + 1),
    );
  }
  return (name: reference, tag: null);
}

class ImageInfo {
  const ImageInfo({
    required this.reference,
    required this.name,
    required this.tag,
    this.digest,
    this.repoDigests = const [],
    this.mediaType,
    this.sizeBytes,
    this.createdAt,
  });

  /// Parses a bridge payload: {reference, digest?, mediaType?, sizeBytes?,
  /// createdAt?}. Untagged images (dangling) arrive with a tag-less
  /// reference; the UI renders them as `<none>` like the upstream CLI.
  factory ImageInfo.fromMap(Map<String, Object?> map) {
    final reference = (map['reference'] as String?) ?? '';
    final split = splitImageReference(reference);
    final createdRaw = map['createdAt'] as String?;
    return ImageInfo(
      reference: reference,
      name: split.name,
      tag: split.tag,
      digest: map['digest'] as String?,
      repoDigests: (map['repoDigests'] as List? ?? const []).cast<String>(),
      mediaType: map['mediaType'] as String?,
      sizeBytes: (map['sizeBytes'] as num?)?.toInt(),
      createdAt: createdRaw == null ? null : DateTime.tryParse(createdRaw),
    );
  }

  /// Full normalized reference (e.g. docker.io/library/alpine:3.19).
  final String reference;
  final String name;

  /// Null when the image is untagged (dangling).
  final String? tag;

  /// Index descriptor digest (sha256:…).
  final String? digest;
  final List<String> repoDigests;
  final String? mediaType;

  final int? sizeBytes;
  final DateTime? createdAt;

  bool get isDangling => tag == null;

  /// CLI-style display: `<none>` for the tag of dangling images.
  String get displayReference => isDangling ? '$name:<none>' : reference;

  /// Nulls are omitted so the map passes the MCP outputSchema validation
  /// (JsonString entries are non-nullable).
  Map<String, Object?> toJson() => <String, Object?>{
    'reference': reference,
    'name': name,
    'tag': ?tag,
    'digest': ?digest,
    'mediaType': ?mediaType,
    'sizeBytes': ?sizeBytes,
    'createdAt': ?createdAt?.toIso8601String(),
    'dangling': isDangling,
  };
}

class ImageInspection {
  const ImageInspection({
    required this.reference,
    this.digest,
    this.sizeBytes,
    this.layers = 0,
    this.platforms = const <String>[],
    this.env = const <String>[],
    this.entrypoint = const <String>[],
    this.cmd = const <String>[],
    this.exposedPorts = const <String>[],
    this.labels = const <String, String>{},
  });

  factory ImageInspection.fromMap(Map<String, Object?> map) {
    final config =
        (map['config'] as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};
    return ImageInspection(
      reference: (map['reference'] as String?) ?? '',
      digest: map['digest'] as String?,
      sizeBytes: (map['sizeBytes'] as num?)?.toInt(),
      layers: (map['layers'] as num?)?.toInt() ?? 0,
      platforms: _stringList(map['platforms']),
      env: _stringList(config['env']),
      entrypoint: _stringList(config['entrypoint']),
      cmd: _stringList(config['cmd']),
      exposedPorts: _stringList(config['exposedPorts']),
      labels:
          (config['labels'] as Map?)?.map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          ) ??
          const <String, String>{},
    );
  }

  final String reference;
  final String? digest;

  /// Full on-disk size (ClientImage.getFullImageSize), unlike the
  /// descriptor size on [ImageInfo].
  final int? sizeBytes;
  final int layers;
  final List<String> platforms;
  final List<String> env;
  final List<String> entrypoint;
  final List<String> cmd;
  final List<String> exposedPorts;
  final Map<String, String> labels;

  Map<String, Object?> toJson() => <String, Object?>{
    'reference': reference,
    'digest': digest,
    'sizeBytes': sizeBytes,
    'layers': layers,
    'platforms': platforms,
    'config': <String, Object?>{
      'env': env,
      'entrypoint': entrypoint,
      'cmd': cmd,
      'exposedPorts': exposedPorts,
      'labels': labels,
    },
  };

  static List<String> _stringList(Object? value) =>
      (value as List?)?.map((e) => e.toString()).toList(growable: false) ??
      const <String>[];
}

class ImagePullProgress {
  const ImagePullProgress({
    required this.pullId,
    this.description,
    this.completedBytes = 0,
    this.totalBytes,
    this.itemsDone,
    this.itemsTotal,
  });

  final String pullId;

  /// Current phase text from the runtime (e.g. 下载中/解包中 equivalents).
  final String? description;
  final int completedBytes;
  final int? totalBytes;
  final int? itemsDone;
  final int? itemsTotal;

  /// 0..1, or null while the total is unknown.
  double? get fraction => totalBytes != null && totalBytes! > 0
      ? completedBytes / totalBytes!
      : null;
}

/// Terminal outcome of a pull: completed with the pulled image, or
/// cancelled client-side (v1 semantics: there is no server-side cancel
/// route; cancelling drops the local wait).
sealed class ImagePullOutcome {
  const ImagePullOutcome();
}

class ImagePullCompleted extends ImagePullOutcome {
  const ImagePullCompleted(this.image);
  final ImageInfo image;
}

class ImagePullCancelled extends ImagePullOutcome {
  const ImagePullCancelled();
}

/// Result of a standalone `docker build` invocation.
class ImageBuildResult {
  const ImageBuildResult({
    this.tag,
    required this.exitCode,
    required this.output,
    this.truncated = false,
  });

  final String? tag;
  final int exitCode;
  final String output;
  final bool truncated;

  Map<String, Object?> toJson() => <String, Object?>{
    'tag': ?tag,
    'exitCode': exitCode,
    'output': output,
    'truncated': truncated,
  };
}

/// Result of a standalone `docker image push` invocation.
class ImagePushResult {
  const ImagePushResult({
    required this.reference,
    required this.exitCode,
    required this.output,
    this.truncated = false,
  });

  final String reference;
  final int exitCode;
  final String output;
  final bool truncated;

  Map<String, Object?> toJson() => <String, Object?>{
    'reference': reference,
    'exitCode': exitCode,
    'output': output,
    'truncated': truncated,
  };
}

/// One layer entry returned by `docker image history`.
class ImageHistoryLayer {
  const ImageHistoryLayer({
    required this.id,
    this.createdAt,
    this.createdSince,
    required this.createdBy,
    this.sizeBytes,
    required this.sizeLabel,
    this.comment = '',
    this.tags = const <String>[],
  });

  final String id;
  final String? createdAt;
  final String? createdSince;
  final String createdBy;
  final int? sizeBytes;
  final String sizeLabel;
  final String comment;
  final List<String> tags;

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'createdAt': ?createdAt,
    'createdSince': ?createdSince,
    'createdBy': createdBy,
    'sizeBytes': ?sizeBytes,
    'sizeLabel': sizeLabel,
    if (comment.isNotEmpty) 'comment': comment,
    if (tags.isNotEmpty) 'tags': tags,
  };
}

/// Result of `docker image prune --force`.
class ImagePruneResult {
  const ImagePruneResult({
    required this.untagged,
    required this.deleted,
    this.reclaimedBytes,
    required this.rawOutput,
  });

  final List<String> untagged;
  final List<String> deleted;
  final int? reclaimedBytes;
  final String rawOutput;

  Map<String, Object?> toJson() => <String, Object?>{
    'untagged': untagged,
    'deleted': deleted,
    'reclaimedBytes': ?reclaimedBytes,
    'rawOutput': rawOutput,
  };
}
