/// Per-domain refresh bus and [InheritedWidget] scope driving cross-page
/// invalidation and `Cmd+R` reloads across lazily cached [AppShell] routes.
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import '../services/resource_events.dart';

/// Tracks monotonic per-[ResourceDomain] refresh counters plus a generic
/// counter for legacy [Listenable] `refreshSignal` callers.
class ResourceRefreshBus {
  final Map<ResourceDomain, ValueNotifier<int>> _domains = {
    for (final domain in ResourceDomain.values) domain: ValueNotifier<int>(0),
  };
  final ValueNotifier<int> _generic = ValueNotifier<int>(0);
  final List<_RefreshSubscription> _subscriptions = <_RefreshSubscription>[];
  bool _disposed = false;

  /// Counter notifier for a specific [domain].
  ValueListenable<int> counterFor(ResourceDomain domain) => _domains[domain]!;

  /// Counter notifier incremented for unscoped/generic refreshes.
  ValueListenable<int> get generic => _generic;

  /// Increments [domain] and notifies matching subscribers once.
  void bump(ResourceDomain domain) => bumpAll(<ResourceDomain>{domain});

  /// Increments each unique domain in [domains] and notifies every matching
  /// subscriber at most once with the unmodifiable set of bumped domains.
  void bumpAll(Iterable<ResourceDomain> domains) {
    if (_disposed) return;
    final unique = Set<ResourceDomain>.unmodifiable(domains);
    if (unique.isEmpty) return;
    for (final domain in unique) {
      _domains[domain]!.value++;
    }
    _notify(unique);
  }

  /// Increments the generic counter and notifies all subscribers once with an
  /// empty domain set (meaning "any/all domains").
  void bumpGeneric() {
    if (_disposed) return;
    _generic.value++;
    _notify(const <ResourceDomain>{});
  }

  /// Registers [onRefresh] for future refreshes matching any domain in [domains]
  /// (or a generic refresh). Never invokes [onRefresh] synchronously on attach.
  /// Returns an idempotent unsubscribe callback.
  VoidCallback subscribe(
    Set<ResourceDomain> domains,
    void Function(Set<ResourceDomain> domains) onRefresh,
  ) {
    if (_disposed) return () {};
    final entry = _RefreshSubscription(
      Set<ResourceDomain>.unmodifiable(domains),
      onRefresh,
    );
    _subscriptions.add(entry);
    return () {
      if (!entry.active) return;
      entry.active = false;
      _subscriptions.remove(entry);
    };
  }

  void _notify(Set<ResourceDomain> domains) {
    final snapshot = List<_RefreshSubscription>.of(_subscriptions);
    for (final entry in snapshot) {
      if (_disposed) return;
      if (!entry.active) continue;
      if (domains.isEmpty || entry.domains.any(domains.contains)) {
        entry.callback(domains);
      }
    }
  }

  /// Releases all underlying [ValueNotifier]s and drops active subscriptions.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final entry in _subscriptions) {
      entry.active = false;
    }
    _subscriptions.clear();
    for (final notifier in _domains.values) {
      notifier.dispose();
    }
    _generic.dispose();
  }
}

class _RefreshSubscription {
  _RefreshSubscription(this.domains, this.callback);

  final Set<ResourceDomain> domains;
  final void Function(Set<ResourceDomain> domains) callback;
  bool active = true;
}

/// Exposes a [ResourceRefreshBus] to descendant routes without triggering
/// unnecessary widget rebuilds when individual domain counters tick.
class AppRefreshScope extends InheritedWidget {
  const AppRefreshScope({super.key, required this.bus, required super.child});

  final ResourceRefreshBus bus;

  /// Returns the nearest ancestor [ResourceRefreshBus], or `null` when a page
  /// is mounted standalone (e.g. in focused widget tests).
  static ResourceRefreshBus? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<AppRefreshScope>()?.bus;
  }

  @override
  bool updateShouldNotify(covariant AppRefreshScope oldWidget) =>
      !identical(bus, oldWidget.bus);
}

/// Mixin for cached route [State] classes subscribing to [AppRefreshScope].
///
/// Attaches cleanly in [didChangeDependencies] without firing on initial mount
/// and detaches in [dispose].
mixin AppRefreshSubscriber<T extends StatefulWidget> on State<T> {
  ResourceRefreshBus? _refreshBus;
  VoidCallback? _unsubscribeRefresh;

  /// Domains that should trigger [onAppRefresh] for this widget.
  Set<ResourceDomain> get refreshDomains;

  /// Called when any domain in [refreshDomains] changes, or with an empty set
  /// on a generic refresh signal.
  void onAppRefresh(Set<ResourceDomain> domains);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final bus = AppRefreshScope.maybeOf(context);
    if (identical(bus, _refreshBus)) return;
    _unsubscribeRefresh?.call();
    _refreshBus = bus;
    _unsubscribeRefresh = bus?.subscribe(refreshDomains, _handleAppRefresh);
  }

  void _handleAppRefresh(Set<ResourceDomain> domains) {
    if (!mounted) return;
    onAppRefresh(domains);
  }

  @override
  void dispose() {
    _unsubscribeRefresh?.call();
    _unsubscribeRefresh = null;
    _refreshBus = null;
    super.dispose();
  }
}
