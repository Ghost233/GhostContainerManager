enum ResourceProtectionGroup {
  builtin('内置资源'),
  inUse('使用中'),
  retained('已保留'),
  pending('待确认'),
  reclaimable('可回收');

  const ResourceProtectionGroup(this.label);
  final String label;
}

/// Display evidence only. The action service still owns authorization.
class ResourceProtection {
  const ResourceProtection({
    this.builtin = false,
    this.inUse = false,
    this.retained = false,
    this.eligible = false,
    this.incomplete = false,
    this.directoryKnown = true,
    this.directories = const {},
    this.references = const {},
    this.reasons = const {},
  });

  final bool builtin, inUse, retained, eligible, incomplete;
  final bool directoryKnown;
  final Set<String> directories, references, reasons;

  ResourceProtectionGroup get group => switch ((builtin, inUse, retained)) {
    (true, _, _) => ResourceProtectionGroup.builtin,
    (_, true, _) => ResourceProtectionGroup.inUse,
    (_, _, true) => ResourceProtectionGroup.retained,
    _ when eligible && !incomplete => ResourceProtectionGroup.reclaimable,
    _ => ResourceProtectionGroup.pending,
  };
}

typedef ResourceKey = ({String kind, String identity});
typedef ReadResourceProtection =
    Future<Map<ResourceKey, ResourceProtection>> Function(String kind);
