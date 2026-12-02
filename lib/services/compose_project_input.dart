import 'errors.dart';

/// Inputs shared by commands that evaluate a local Compose project.
class ComposeProjectInput {
  ComposeProjectInput({
    required List<String> files,
    List<String> envFiles = const [],
    List<String> profiles = const [],
    String? projectName,
  }) : files = List.unmodifiable(files),
       envFiles = List.unmodifiable(envFiles),
       profiles = List.unmodifiable(profiles),
       projectName = projectName {
    if (files.isEmpty) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Provide at least one local Compose file.',
      );
    }
    for (final path in [...files, ...envFiles]) {
      if (!path.startsWith('/') || path.contains('\x00')) {
        throw const GcmException(
          GcmErrorCode.invalidArgument,
          'Compose and env file paths must be absolute local paths.',
        );
      }
    }
    if ([
      ...profiles,
      ?projectName,
    ].any((value) => value.trim().isEmpty || value.contains('\x00'))) {
      throw const GcmException(
        GcmErrorCode.invalidArgument,
        'Compose profiles and project name must be non-empty.',
      );
    }
  }

  final List<String> files;
  final List<String> envFiles;
  final List<String> profiles;
  final String? projectName;

  /// Compose global options, preserving file precedence and input order.
  List<String> get arguments => [
    for (final file in files) ...['--file', file],
    for (final file in envFiles) ...['--env-file', file],
    for (final profile in profiles) ...['--profile', profile],
    if (projectName case final name?) ...['--project-name', name],
  ];
}
