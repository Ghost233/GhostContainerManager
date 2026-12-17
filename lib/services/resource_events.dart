library;

import 'dart:async';

/// Resource domains tracked by [ResourceChangeBus] for cross-service
/// invalidation and UI synchronization.
enum ResourceDomain {
  containers,
  images,
  mounts,
  networks,
  compose,
  projects,
  directories,
  kubernetes,
  registry,
  system,
}

/// Broadcast event bus for notifying listeners when one or more
/// [ResourceDomain]s have mutated.
class ResourceChangeBus {
  final StreamController<Set<ResourceDomain>> _controller =
      StreamController<Set<ResourceDomain>>.broadcast();
  bool _disposed = false;

  /// Broadcast stream of mutated resource domain sets.
  Stream<Set<ResourceDomain>> get stream => _controller.stream;

  /// Emits a set of mutated [domains] to all active listeners.
  void emit(Set<ResourceDomain> domains) {
    if (_disposed || _controller.isClosed || domains.isEmpty) return;
    _controller.add(Set<ResourceDomain>.unmodifiable(domains));
  }

  /// Convenience helper to emit a single mutated [domain].
  void emitOne(ResourceDomain domain) => emit(<ResourceDomain>{domain});

  /// Closes the underlying broadcast stream. Safe to call multiple times.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    unawaited(_controller.close());
  }
}
