part of 'directory_registry.dart';

const _imageHistoryKeyPrefix = 'image-history:';
String _imageHistoryKey(String path) => '$_imageHistoryKeyPrefix$path';

/// Effective policy for one verified canonical management directory.
class DirectoryCleanupPolicy {
  const DirectoryCleanupPolicy({
    required this.path,
    required this.directoryIdentity,
    required this.workspacePreauthorization,
    required this.treePreauthorization,
    required this.longTermRetention,
    required this.inheritedFrom,
    this.imageHistoryGlobalRevision = 0,
    this.imageHistoryRevision,
    this._workspaceRevision = 0,
    this._inheritedGrant,
  });

  final String path;
  final String directoryIdentity;
  final bool? workspacePreauthorization;
  final bool treePreauthorization;
  final bool longTermRetention;
  final String? inheritedFrom;
  final int imageHistoryGlobalRevision;
  final int? imageHistoryRevision;
  final int _workspaceRevision;
  final String? _inheritedGrant;

  bool sameWorkspaceAuthorization(DirectoryCleanupPolicy current) =>
      workspaceReleasePreauthorized &&
      current.workspaceReleasePreauthorized &&
      directoryIdentity == current.directoryIdentity &&
      _workspaceRevision == current._workspaceRevision &&
      (workspacePreauthorization == true ||
          _inheritedGrant == current._inheritedGrant);

  bool get imageHistoryGlobalEnabled => imageHistoryGlobalRevision.isEven;
  bool get imageHistorySupported => imageHistoryRevision != null;
  bool get imageHistoryDirectoryEnabled =>
      imageHistoryRevision?.isEven ?? false;
  bool get imageHistoryEnabled =>
      imageHistoryGlobalEnabled && imageHistoryDirectoryEnabled;

  bool get workspaceReleasePreauthorized =>
      !longTermRetention &&
      (workspacePreauthorization ?? (inheritedFrom != null));

  Map<String, Object?> toJson() => {
    'path': path,
    'workspaceReleasePreauthorized': workspaceReleasePreauthorized,
    'workspacePreauthorization': ?workspacePreauthorization,
    'treePreauthorization': treePreauthorization,
    'longTermRetention': longTermRetention,
    'inheritedFrom': ?inheritedFrom,
    'imageHistoryGlobalEnabled': imageHistoryGlobalEnabled,
    'imageHistorySupported': imageHistorySupported,
    'imageHistoryDirectoryEnabled': imageHistoryDirectoryEnabled,
    'imageHistoryEnabled': imageHistoryEnabled,
  };
}

class _StoredCleanupPolicy {
  _StoredCleanupPolicy(this.identity);

  final String identity;
  bool? workspacePreauthorization;
  int workspaceRevision = 0;
  bool longTermRetention = false;
  String? treeGrant;
  String? inheritedFrom;
  String? inheritedGrant;
  int? imageHistoryRevision;

  _StoredCleanupPolicy clone() => _StoredCleanupPolicy(identity)
    ..workspacePreauthorization = workspacePreauthorization
    ..workspaceRevision = workspaceRevision
    ..longTermRetention = longTermRetention
    ..treeGrant = treeGrant
    ..inheritedFrom = inheritedFrom
    ..inheritedGrant = inheritedGrant
    ..imageHistoryRevision = imageHistoryRevision;

  Map<String, Object?> toJson() => {
    'identity': identity,
    'workspacePreauthorization': ?workspacePreauthorization,
    'longTermRetention': longTermRetention,
    if (workspaceRevision != 0) 'workspaceRevision': workspaceRevision,
    'treeGrant': ?treeGrant,
    'inheritedFrom': ?inheritedFrom,
    'inheritedGrant': ?inheritedGrant,
    'imageHistoryRevision': ?imageHistoryRevision,
  };

  static _StoredCleanupPolicy fromJson(String path, Object? raw) {
    if (!path.startsWith('/') ||
        raw is! Map<String, dynamic> ||
        raw.keys.any(
          (key) => !const {
            'identity',
            'workspacePreauthorization',
            'longTermRetention',
            'treeGrant',
            'workspaceRevision',
            'inheritedFrom',
            'inheritedGrant',
            'imageHistoryRevision',
          }.contains(key),
        ) ||
        raw['identity'] is! String ||
        !DirectoryRegistry._identityPattern.hasMatch(
          raw['identity'] as String,
        ) ||
        raw['longTermRetention'] is! bool ||
        (raw.containsKey('imageHistoryRevision') &&
            (raw['imageHistoryRevision'] is! int ||
                (raw['imageHistoryRevision'] as int) < 0)) ||
        (raw.containsKey('workspacePreauthorization') &&
            raw['workspacePreauthorization'] is! bool) ||
        (raw.containsKey('workspaceRevision') &&
            (raw['workspaceRevision'] is! int ||
                (raw['workspaceRevision'] as int) < 0)) ||
        (raw.containsKey('treeGrant') && raw['treeGrant'] is! String) ||
        (raw.containsKey('inheritedGrant') &&
            raw['inheritedGrant'] is! String) ||
        (raw.containsKey('inheritedFrom') &&
            (raw['inheritedFrom'] is! String ||
                !_descendantOf(path, raw['inheritedFrom'] as String))) ||
        raw.containsKey('inheritedFrom') != raw.containsKey('inheritedGrant')) {
      throw const FormatException('Invalid directory cleanup policy');
    }
    return _StoredCleanupPolicy(raw['identity'] as String)
      ..workspacePreauthorization = raw['workspacePreauthorization'] as bool?
      ..workspaceRevision = raw['workspaceRevision'] as int? ?? 0
      ..longTermRetention = raw['longTermRetention'] as bool
      ..imageHistoryRevision = raw['imageHistoryRevision'] as int?
      ..treeGrant = raw['treeGrant'] as String?
      ..inheritedFrom = raw['inheritedFrom'] as String?
      ..inheritedGrant = raw['inheritedGrant'] as String?;
  }
}

bool _descendantOf(String path, String parent) =>
    parent.startsWith('/') &&
    path != parent &&
    path.startsWith(parent == '/' ? parent : '$parent/');

extension DirectoryCleanupPolicies on DirectoryRegistry {
  Future<DirectoryCleanupPolicy> cleanupPolicy(String path) async {
    final canonical = await canonicalPath(path);
    final data = await _read();
    final identity = await _requireIdentity(canonical);
    return _effectivePolicy(data, canonical, identity);
  }

  /// Used by the local desktop, which can grant as well as revoke policy.
  Future<DirectoryCleanupPolicy> setCleanupPolicy(
    String path, {
    bool? workspacePreauthorization,
    bool? treePreauthorization,
    bool? longTermRetention,
    bool clearWorkspaceOverride = false,
    bool? imageHistoryOverride,
    String? expectedIdentity,
  }) => _setCleanupPolicy(
    path,
    workspacePreauthorization: workspacePreauthorization,
    treePreauthorization: treePreauthorization,
    longTermRetention: longTermRetention,
    clearWorkspaceOverride: clearWorkspaceOverride,
    imageHistoryOverride: imageHistoryOverride,
    expectedIdentity: expectedIdentity,
  );

  Future<DirectoryCleanupPolicy> tightenCleanupPolicy(
    String path,
    DirectoryPolicyRestriction restriction,
  ) => _setCleanupPolicy(
    path,
    workspacePreauthorization:
        restriction ==
            DirectoryPolicyRestriction.disableWorkspacePreauthorization
        ? false
        : null,
    longTermRetention:
        restriction == DirectoryPolicyRestriction.enableLongTermRetention
        ? true
        : null,
    imageHistoryOverride:
        restriction == DirectoryPolicyRestriction.disableImageHistory
        ? false
        : null,
    requireRegistered: true,
  );

  Future<DirectoryCleanupPolicy> _setCleanupPolicy(
    String path, {
    bool? workspacePreauthorization,
    bool? treePreauthorization,
    bool? longTermRetention,
    bool clearWorkspaceOverride = false,
    bool? imageHistoryOverride,
    String? expectedIdentity,
    bool requireRegistered = false,
  }) async {
    final canonical = await canonicalPath(path);
    final selection = await _requireIdentity(canonical, expectedIdentity);
    return _locked('.lock', () async {
      final data = await _read();
      final current = await _requireIdentity(canonical, selection);
      final prior = data.cleanupPolicies[canonical];
      if (requireRegistered &&
          !DirectoryRegistry._directoryRegistrationKeys(data, canonical).any(
            (key) => DirectoryRegistry._matchesIdentity(data, key, current),
          )) {
        throw const GcmException(GcmErrorCode.conflict, '目录没有可核实的当前登记。');
      }
      final policy = prior?.identity == current
          ? prior!
          : _StoredCleanupPolicy(current);
      final before = (
        policy.workspacePreauthorization,
        policy.treeGrant,
        policy.longTermRetention,
        policy.imageHistoryRevision,
        data.directoryIdentities[_imageHistoryKey(canonical)],
      );
      final revision =
          data.directoryIdentities[_imageHistoryKey(canonical)] == current
          ? policy.imageHistoryRevision
          : null;
      if (imageHistoryOverride != null) {
        if (revision == null) {
          policy.imageHistoryRevision = imageHistoryOverride ? 0 : 1;
          data.directoryIdentities[_imageHistoryKey(canonical)] = current;
        } else if (revision.isEven != imageHistoryOverride) {
          policy.imageHistoryRevision = revision + 1;
        }
      }
      if (clearWorkspaceOverride || workspacePreauthorization != null) {
        policy.workspacePreauthorization = workspacePreauthorization;
      }
      if (treePreauthorization != null) {
        policy.treeGrant = treePreauthorization
            ? policy.treeGrant ?? _newTreeGrant()
            : null;
      }
      if (longTermRetention != null) {
        policy.longTermRetention = longTermRetention;
      }
      if (before.$1 != policy.workspacePreauthorization ||
          before.$3 != policy.longTermRetention) {
        policy.workspaceRevision++;
      }
      if (before !=
          (
            policy.workspacePreauthorization,
            policy.treeGrant,
            policy.longTermRetention,
            policy.imageHistoryRevision,
            data.directoryIdentities[_imageHistoryKey(canonical)],
          )) {
        data.cleanupPolicies[canonical] = policy;
        await _write(data);
      }
      return _effectivePolicy(data, canonical, current);
    });
  }

  Future<DirectoryCleanupPolicy> _effectivePolicy(
    _RegistryData data,
    String path,
    String identity,
  ) async {
    final stored = data.cleanupPolicies[path];
    final policy = stored?.identity == identity ? stored : null;
    final source = policy?.inheritedFrom;
    final parent = data.cleanupPolicies[source];
    final inherited =
        source != null &&
        parent?.treeGrant != null &&
        parent!.treeGrant == policy!.inheritedGrant &&
        parent.identity == await directoryIdentity(source);
    return DirectoryCleanupPolicy(
      path: path,
      directoryIdentity: identity,
      workspacePreauthorization: policy?.workspacePreauthorization,
      treePreauthorization: policy?.treeGrant != null,
      longTermRetention: policy?.longTermRetention ?? false,
      inheritedFrom: inherited ? source : null,
      inheritedGrant: inherited ? policy.inheritedGrant : null,
      workspaceRevision: policy?.workspaceRevision ?? 0,
      imageHistoryGlobalRevision: data.imageHistoryRevision,
      imageHistoryRevision:
          data.directoryIdentities[_imageHistoryKey(path)] == identity
          ? policy?.imageHistoryRevision
          : null,
    );
  }

  Future<void> _recordCleanupRegistration(
    _RegistryData data,
    String path,
    String identity,
  ) async {
    final previous = data.cleanupPolicies[path];
    if (previous != null && previous.identity != identity) return;
    if (DirectoryRegistry._registeredPaths(data).contains(path)) return;
    final policy = previous ?? _StoredCleanupPolicy(identity);
    policy.imageHistoryRevision = 0;
    data.directoryIdentities[_imageHistoryKey(path)] = identity;
    data.cleanupPolicies[path] = policy;
    final ancestors =
        data.cleanupPolicies.entries
            .where(
              (entry) =>
                  entry.value.treeGrant != null &&
                  _descendantOf(path, entry.key),
            )
            .toList()
          ..sort((a, b) => b.key.length.compareTo(a.key.length));
    for (final ancestor in ancestors) {
      final parent = ancestor.value;
      if (parent.identity != await directoryIdentity(ancestor.key)) continue;
      policy.inheritedFrom = ancestor.key;
      policy.inheritedGrant = parent.treeGrant;
      return;
    }
  }

  Future<void> setImageHistoryGlobalEnabled(bool enabled) =>
      _locked('.lock', () async {
        final data = await _read();
        if (data.imageHistoryRevision.isEven == enabled) return;
        data.imageHistoryRevision++;
        await _write(data);
      });

  Future<void> registerImageHistoryDirectory(String path, String identity) =>
      _locked('.lock', () async {
        final data = await _read();
        await _requireIdentity(path, identity);
        final policy = data.cleanupPolicies[path];
        if (DirectoryRegistry._registeredPaths(data).contains(path) ||
            (policy != null && policy.identity != identity)) {
          return;
        }
        await _recordCleanupRegistration(data, path, identity);
        await _write(data);
      });

  /// Only hold the registry lock until the destructive request is submitted.
  Future<void> submitImageHistoryDeletion(
    DirectoryCleanupPolicy selection,
    Future<void> Function() submit,
  ) async {
    final request = await _locked('.lock', () async {
      final data = await _read();
      final identity = await directoryIdentity(selection.path);
      final revision =
          data.cleanupPolicies[selection.path]?.imageHistoryRevision;
      if (identity != selection.directoryIdentity ||
          data.directoryIdentities[_imageHistoryKey(selection.path)] !=
              identity ||
          !selection.imageHistoryEnabled ||
          data.imageHistoryRevision != selection.imageHistoryGlobalRevision ||
          revision != selection.imageHistoryRevision) {
        return null;
      }
      return (response: _submitAndCapture(submit));
    });
    if (request == null) {
      throw const GcmException(
        GcmErrorCode.permissionDenied,
        '镜像历史回收策略已变更，请重新预览。',
      );
    }
    if (await request.response case (final error, final stack)) {
      Error.throwWithStackTrace(error, stack);
    }
  }

  static Future<(Object, StackTrace)?> _submitAndCapture(
    Future<void> Function() submit,
  ) async {
    try {
      await submit();
      return null;
    } catch (error, stack) {
      return (error, stack);
    }
  }
}

enum DirectoryPolicyRestriction {
  disableImageHistory,
  disableWorkspacePreauthorization,
  enableLongTermRetention,
}

String _newTreeGrant() {
  final random = Random.secure();
  return List.generate(
    16,
    (_) => random.nextInt(256),
  ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
}
