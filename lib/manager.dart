/// Manager — reactive dependency injection with built-in caching.
///
/// One concept: a [provider]. Sync, async, parameterized (family), reactive
/// (any [Listenable] auto-wires), cached (TTL + stale-while-revalidate),
/// invalidatable. No code generation, no reflection, no runtime registration.
library;

import 'dart:async';

import 'package:flutter/widgets.dart';

// =============================================================================
// ASYNC VALUE
// =============================================================================

/// The state of an [AsyncProvider]: loading, data, or error.
///
/// Stale-while-revalidate and refetches carry the previous value, so
/// [valueOrNull] stays available while new data is in flight.
@immutable
sealed class AsyncValue<T> {
  const AsyncValue._();

  const factory AsyncValue.data(T value) = AsyncData<T>;

  const factory AsyncValue.loading() = AsyncLoading<T>;

  const factory AsyncValue.error(Object error, StackTrace stackTrace) =
      AsyncError<T>;

  /// The current value, falling back to the previous value during a
  /// refetch or after an error. `null` if no value has ever been produced.
  T? get valueOrNull;

  bool get isLoading => this is AsyncLoading<T>;

  bool get hasValue => this is AsyncData<T>;

  bool get hasError => this is AsyncError<T>;

  /// `true` while fresh data is being fetched in the background but a
  /// previous value is still being served (stale-while-revalidate).
  bool get isRefreshing;

  /// The value, or throws if none is available.
  T get requireValue {
    final self = this;
    if (self is AsyncData<T>) return self.value;
    if (self is AsyncError<T>) {
      Error.throwWithStackTrace(self.error, self.stackTrace);
    }
    final previous = valueOrNull;
    if (previous != null) return previous;
    throw StateError('AsyncValue<$T> has no value (still loading).');
  }

  /// Exhaustive pattern match on the state.
  R when<R>({
    required R Function(T value) data,
    required R Function(Object error, StackTrace stackTrace) error,
    required R Function() loading,
  }) {
    final self = this;
    return switch (self) {
      AsyncData<T>() => data(self.value),
      AsyncError<T>() => error(self.error, self.stackTrace),
      AsyncLoading<T>() => loading(),
    };
  }

  /// Like [when], but non-matched states fall through to [orElse].
  R maybeWhen<R>({
    R Function(T value)? data,
    R Function(Object error, StackTrace stackTrace)? error,
    R Function()? loading,
    required R Function() orElse,
  }) {
    final self = this;
    return switch (self) {
      AsyncData<T>() => data != null ? data(self.value) : orElse(),
      AsyncError<T>() =>
        error != null ? error(self.error, self.stackTrace) : orElse(),
      AsyncLoading<T>() => loading != null ? loading() : orElse(),
    };
  }
}

/// Successful state. [isRefreshing] is `true` while a background refetch
/// (stale-while-revalidate) is in progress.
final class AsyncData<T> extends AsyncValue<T> {
  final T value;

  @override
  final bool isRefreshing;

  const AsyncData(this.value, {this.isRefreshing = false}) : super._();

  @override
  T? get valueOrNull => value;

  @override
  bool operator ==(Object other) =>
      other is AsyncData<T> &&
      other.value == value &&
      other.isRefreshing == isRefreshing;

  @override
  int get hashCode => Object.hash(AsyncData, value, isRefreshing);

  @override
  String toString() =>
      'AsyncData<$T>($value${isRefreshing ? ', refreshing' : ''})';
}

/// Loading state. [previous] carries the last value during a refetch.
final class AsyncLoading<T> extends AsyncValue<T> {
  final T? previous;

  const AsyncLoading({this.previous}) : super._();

  @override
  T? get valueOrNull => previous;

  @override
  bool get isRefreshing => previous != null;

  @override
  bool operator ==(Object other) =>
      other is AsyncLoading<T> && other.previous == previous;

  @override
  int get hashCode => Object.hash(AsyncLoading, previous);

  @override
  String toString() => 'AsyncLoading<$T>()';
}

/// Error state. [previous] carries the last good value, if any.
final class AsyncError<T> extends AsyncValue<T> {
  final Object error;
  final StackTrace stackTrace;
  final T? previous;

  const AsyncError(this.error, this.stackTrace, {this.previous}) : super._();

  @override
  T? get valueOrNull => previous;

  @override
  bool get isRefreshing => false;

  @override
  bool operator ==(Object other) =>
      other is AsyncError<T> &&
      other.error == error &&
      other.previous == previous;

  @override
  int get hashCode => Object.hash(AsyncError, error, previous);

  @override
  String toString() => 'AsyncError<$T>($error)';
}

// =============================================================================
// EXCEPTIONS & OBSERVER
// =============================================================================

class CircularDependencyException implements Exception {
  final List<ProviderBase<dynamic>> cyclePath;

  CircularDependencyException(this.cyclePath);

  @override
  String toString() {
    final path = cyclePath.map((p) => p.toString()).join(' -> ');
    return 'CircularDependencyException: circular dependency detected!\n'
        '  Resolution path: $path\n'
        '  Fix: break the loop with ref.get (untracked read) or a callback\n'
        '  instead of ref(...) inside the creation body.';
  }
}

/// Observe the lifecycle of every provider in a container.
abstract class ProviderObserver {
  void didCreateProvider(ProviderBase<dynamic> provider, Object? value) {}

  void didUpdateProvider(
    ProviderBase<dynamic> provider,
    Object? previousValue,
    Object? newValue,
  ) {}

  void didDisposeProvider(ProviderBase<dynamic> provider) {}

  void didFailWithCycle(
    ProviderBase<dynamic> provider,
    CircularDependencyException exception,
  ) {}
}

// =============================================================================
// REF
// =============================================================================

/// Handle passed to a provider's creation body.
abstract interface class Ref {
  /// Watch [target]: returns its value and re-creates *this* provider
  /// whenever [target] changes. `ref(other)` reads as a plain call.
  T call<T>(ProviderBase<T> target);

  /// Read [target] once, without creating a dependency.
  T get<T>(ProviderBase<T> target);

  /// Watch an [AsyncProvider] and await its data:
  /// `final user = await ref.future(userProvider);`
  Future<T> future<T>(AsyncProvider<T> target);

  /// Listen to changes of [target]. Returns an unsubscribe function.
  VoidCallback listen<T>(
    ProviderBase<T> target,
    void Function(T previous, T next) listener,
  );

  /// Invalidate a provider or a whole family (see
  /// [ProviderContainer.invalidate]).
  void invalidate(Object target);

  /// Register cleanup, runs before every re-creation and on dispose.
  void onDispose(VoidCallback callback);
}

// =============================================================================
// PROVIDERS
// =============================================================================

/// Base of [Provider] and [AsyncProvider]. Identity is the object itself:
/// define providers as global `final` variables.
sealed class ProviderBase<T> {
  final String? name;

  /// How long a value stays fresh. When it expires the provider is
  /// re-created — immediately if watched, lazily on next read otherwise.
  final Duration? ttl;

  const ProviderBase._({this.name, this.ttl});

  T _init(_ManagerElement<T> element);

  @override
  String toString() => name ?? '$runtimeType#${identityHashCode(this)}';
}

/// A lazy singleton. If the created value is a [Listenable]
/// (ChangeNotifier, ValueNotifier, ...), watchers are notified on every
/// `notifyListeners()` automatically — no wrapper types.
final class Provider<T> extends ProviderBase<T> {
  final T Function(Ref ref) _create;

  const Provider._(this._create, {super.name, super.ttl}) : super._();

  @override
  T _init(_ManagerElement<T> element) {
    final value = _create(element);

    // Auto-reactivity: runtime capability check, not a type-level branch.
    // Plain values (services, repositories, ints...) skip this entirely.
    if (value is Listenable) {
      void onChange() => element._notifySelf();
      value.addListener(onChange);
      element._disposeCallbacks.add(() {
        value.removeListener(onChange);
        if (value is ChangeNotifier) value.dispose();
      });
    }
    return value;
  }
}

/// An async, cached data source. Exposes [AsyncValue] states to watchers.
///
/// With [staleWhileRevalidate] (default), an expired or invalidated value
/// keeps being served as `AsyncData(value, isRefreshing: true)` while the
/// refetch runs in the background — the UI never flashes a spinner over
/// data it already has.
final class AsyncProvider<T> extends ProviderBase<AsyncValue<T>> {
  final Future<T> Function(Ref ref) _fetch;
  final bool staleWhileRevalidate;

  const AsyncProvider._(
    this._fetch, {
    super.name,
    super.ttl,
    this.staleWhileRevalidate = true,
  }) : super._();

  @override
  AsyncValue<T> _init(_ManagerElement<AsyncValue<T>> element) {
    final previous = element._stateOrNull?.valueOrNull;
    final buildId = element._buildId;
    final completer = Completer<T>();
    completer.future.ignore();
    element._pending = completer.future;

    Future<T>.sync(() => _fetch(element)).then(
      (value) {
        completer.complete(value);
        if (element._buildId != buildId || element._disposed) return;
        element._setState(AsyncData<T>(value));
      },
      onError: (Object error, StackTrace stackTrace) {
        completer.completeError(error, stackTrace);
        if (element._buildId != buildId || element._disposed) return;
        element._setState(
          AsyncError<T>(error, stackTrace, previous: previous),
        );
      },
    );

    if (previous != null) {
      return staleWhileRevalidate
          ? AsyncData<T>(previous, isRefreshing: true)
          : AsyncLoading<T>(previous: previous);
    }
    return AsyncLoading<T>();
  }
}

// =============================================================================
// FAMILIES (parameterized providers)
// =============================================================================

/// Common interface of [ProviderFamily] and [AsyncProviderFamily].
sealed class Family {
  Iterable<ProviderBase<Object?>> get _built;

  void _clear();
}

/// One definition, one cached instance per argument:
/// `final post = provider.family((ref, int id) => PostController(id));`
/// then `context(post(42))`. Arguments are compared with `==` — records
/// make great multi-value keys.
final class ProviderFamily<T, A> implements Family {
  final T Function(Ref ref, A arg) _create;
  final String? name;
  final Duration? ttl;
  final Map<A, Provider<T>> _instances = {};

  ProviderFamily._(this._create, {this.name, this.ttl});

  Provider<T> call(A arg) => _instances.putIfAbsent(
        arg,
        () => Provider<T>._(
          (ref) => _create(ref, arg),
          name: '${name ?? 'Family<$T, $A>'}($arg)',
          ttl: ttl,
        ),
      );

  @override
  Iterable<ProviderBase<Object?>> get _built => _instances.values;

  @override
  void _clear() => _instances.clear();
}

/// [ProviderFamily] for async data: one cache entry per argument.
final class AsyncProviderFamily<T, A> implements Family {
  final Future<T> Function(Ref ref, A arg) _fetch;
  final String? name;
  final Duration? ttl;
  final bool staleWhileRevalidate;
  final Map<A, AsyncProvider<T>> _instances = {};

  AsyncProviderFamily._(
    this._fetch, {
    this.name,
    this.ttl,
    this.staleWhileRevalidate = true,
  });

  AsyncProvider<T> call(A arg) => _instances.putIfAbsent(
        arg,
        () => AsyncProvider<T>._(
          (ref) => _fetch(ref, arg),
          name: '${name ?? 'AsyncFamily<$T, $A>'}($arg)',
          ttl: ttl,
          staleWhileRevalidate: staleWhileRevalidate,
        ),
      );

  @override
  Iterable<ProviderBase<Object?>> get _built => _instances.values;

  @override
  void _clear() => _instances.clear();
}

// =============================================================================
// PROVIDER FACTORY — the single entry point
// =============================================================================

/// The single way to declare anything:
///
/// ```dart
/// final api     = provider((ref) => Api());                     // singleton
/// final counter = provider((ref) => CounterController());       // reactive
/// final user    = provider.async((ref) => ref(api).me(),
///                     ttl: Duration(minutes: 5));               // cached
/// final post    = provider.asyncFamily((ref, int id) =>
///                     ref(api).post(id));                       // per-arg
/// ```
const provider = ProviderFactory._();

final class ProviderFactory {
  const ProviderFactory._();

  /// A lazy singleton. Reactive automatically if it's a [Listenable].
  Provider<T> call<T>(
    T Function(Ref ref) create, {
    String? name,
    Duration? ttl,
  }) =>
      Provider<T>._(create, name: name, ttl: ttl);

  /// An async cached value with [AsyncValue] states.
  AsyncProvider<T> async<T>(
    Future<T> Function(Ref ref) fetch, {
    String? name,
    Duration? ttl,
    bool staleWhileRevalidate = true,
  }) =>
      AsyncProvider<T>._(
        fetch,
        name: name,
        ttl: ttl,
        staleWhileRevalidate: staleWhileRevalidate,
      );

  /// A parameterized provider: one instance cached per argument.
  ProviderFamily<T, A> family<T, A>(
    T Function(Ref ref, A arg) create, {
    String? name,
    Duration? ttl,
  }) =>
      ProviderFamily<T, A>._(create, name: name, ttl: ttl);

  /// A parameterized async provider: one cache entry per argument.
  AsyncProviderFamily<T, A> asyncFamily<T, A>(
    Future<T> Function(Ref ref, A arg) fetch, {
    String? name,
    Duration? ttl,
    bool staleWhileRevalidate = true,
  }) =>
      AsyncProviderFamily<T, A>._(
        fetch,
        name: name,
        ttl: ttl,
        staleWhileRevalidate: staleWhileRevalidate,
      );
}

// =============================================================================
// INTERNAL ELEMENT
// =============================================================================

class _ManagerElement<T> implements Ref {
  final ProviderBase<T> providerBase;
  final ProviderContainer container;

  T? _state;
  bool _initialized = false;
  bool _isBuilding = false;
  bool _stale = false;
  bool _disposed = false;
  int _buildId = 0;
  Future<dynamic>? _pending;
  Timer? _ttlTimer;

  final Set<_ManagerElement<Object?>> _dependencies = {};
  final Set<_ManagerElement<Object?>> _dependents = {};
  final List<void Function(dynamic previous, dynamic next)> _manualListeners =
      [];
  final List<VoidCallback> _disposeCallbacks = [];

  _ManagerElement(this.providerBase, this.container);

  T? get _stateOrNull => _initialized ? _state : null;

  bool get _isWatched => _manualListeners.isNotEmpty || _dependents.isNotEmpty;

  void _ensureBuilt() {
    if (!_initialized || _stale) _build();
  }

  T get value {
    _ensureBuilt();
    return _state as T;
  }

  // ---- build ---------------------------------------------------------------

  void _build() {
    if (_isBuilding) {
      final cycle = CircularDependencyException([
        ...container._buildStack.map((e) => e.providerBase),
        providerBase,
      ]);
      container.observer?.didFailWithCycle(providerBase, cycle);
      throw cycle;
    }

    _isBuilding = true;
    container._buildStack.add(this);
    _buildId++;
    _stale = false;
    _ttlTimer?.cancel();
    _cleanupDependencies();
    _runDisposeCallbacks();

    try {
      _state = providerBase._init(this);
      _initialized = true;
      container.observer?.didCreateProvider(providerBase, _state);
      _scheduleTtl();
    } finally {
      container._buildStack.removeLast();
      _isBuilding = false;
    }
  }

  void _rebuild() {
    if (_disposed) return;
    final wasInitialized = _initialized;
    final old = _state;
    _build();
    if (wasInitialized && old != _state) {
      _notify(old as T, _state as T);
    }
  }

  void _invalidate() {
    if (_disposed || !_initialized) return;
    if (_isWatched) {
      _rebuild();
    } else {
      _stale = true;
    }
  }

  // ---- state & notification --------------------------------------------

  /// Async data/error arrived for the current build.
  void _setState(T next) {
    final old = _state;
    _state = next;
    _scheduleTtl();
    if (old != next) _notify(old as T, next);
  }

  /// A wired [Listenable] called notifyListeners(): same instance, new
  /// internal state. Skip re-creation, just propagate.
  void _notifySelf() {
    if (_disposed) return;
    container.observer?.didUpdateProvider(providerBase, _state, _state);
    for (final listener in List.of(_manualListeners)) {
      listener(_state, _state);
    }
    for (final dependent in List.of(_dependents)) {
      dependent._rebuild();
    }
  }

  void _notify(T previous, T next) {
    container.observer?.didUpdateProvider(providerBase, previous, next);
    for (final listener in List.of(_manualListeners)) {
      listener(previous, next);
    }
    for (final dependent in List.of(_dependents)) {
      dependent._rebuild();
    }
  }

  // ---- ttl -------------------------------------------------------------

  void _scheduleTtl() {
    _ttlTimer?.cancel();
    final ttl = providerBase.ttl;
    if (ttl == null || _disposed) return;

    final state = _state;
    // For async providers the clock starts when data lands, not while a
    // fetch is in flight.
    if (state is AsyncValue<Object?> &&
        (state is! AsyncData<Object?> || state.isRefreshing)) {
      return;
    }
    _ttlTimer = Timer(ttl, () {
      if (_disposed) return;
      if (_isWatched) {
        _rebuild(); // watched: refresh now (SWR keeps serving stale data)
      } else {
        _stale = true; // unwatched: refresh lazily on next read
      }
    });
  }

  // ---- Ref ---------------------------------------------------------------

  @override
  R call<R>(ProviderBase<R> target) {
    final element = container._element(target);
    element._dependents.add(this);
    _dependencies.add(element);
    return element.value;
  }

  @override
  R get<R>(ProviderBase<R> target) => container.get(target);

  @override
  Future<R> future<R>(AsyncProvider<R> target) {
    final element = container._element(target);
    element._dependents.add(this);
    _dependencies.add(element);
    element._ensureBuilt();
    return element._pending! as Future<R>;
  }

  @override
  VoidCallback listen<R>(
    ProviderBase<R> target,
    void Function(R previous, R next) listener,
  ) =>
      container.listen(target, listener);

  @override
  void invalidate(Object target) => container.invalidate(target);

  @override
  void onDispose(VoidCallback callback) => _disposeCallbacks.add(callback);

  // ---- teardown ----------------------------------------------------------

  void _cleanupDependencies() {
    for (final dependency in _dependencies) {
      dependency._dependents.remove(this);
    }
    _dependencies.clear();
  }

  void _runDisposeCallbacks() {
    if (_initialized) {
      container.observer?.didDisposeProvider(providerBase);
    }
    for (final callback in List.of(_disposeCallbacks)) {
      callback();
    }
    _disposeCallbacks.clear();
  }

  void dispose() {
    if (_disposed) return;
    _ttlTimer?.cancel();
    _cleanupDependencies();
    _runDisposeCallbacks();
    _manualListeners.clear();
    _dependents.clear();
    _initialized = false;
    _disposed = true;
  }
}

// =============================================================================
// CONTAINER
// =============================================================================

/// Owns every provider's state. Usually created for you by [ProviderScope];
/// create one manually in tests: `final container = ProviderContainer();`.
class ProviderContainer {
  final Map<ProviderBase<Object?>, _ManagerElement<Object?>> _elements = {};
  final ProviderObserver? observer;
  final List<_ManagerElement<Object?>> _buildStack = [];
  bool _disposed = false;

  ProviderContainer({this.observer});

  _ManagerElement<T> _element<T>(ProviderBase<T> providerBase) {
    assert(!_disposed, 'ProviderContainer was already disposed.');
    return _elements.putIfAbsent(
      providerBase,
      () => _ManagerElement<T>(providerBase, this),
    ) as _ManagerElement<T>;
  }

  /// Read a provider (creates it lazily). `container(p)` also works.
  T get<T>(ProviderBase<T> providerBase) => _element(providerBase).value;

  T call<T>(ProviderBase<T> providerBase) => get(providerBase);

  /// Await an [AsyncProvider]'s data, bypassing [AsyncValue] states.
  Future<T> future<T>(AsyncProvider<T> providerBase) {
    final element = _element(providerBase);
    element._ensureBuilt();
    return element._pending! as Future<T>;
  }

  /// Force re-creation now and return the new value.
  T refresh<T>(ProviderBase<T> providerBase) {
    final element = _element(providerBase);
    element._rebuild();
    return element.value;
  }

  /// Mark a provider — or every built instance of a family — as expired.
  /// Watched providers re-create immediately (async ones refetch with
  /// stale-while-revalidate); unwatched ones re-create on next read.
  void invalidate(Object target) {
    switch (target) {
      case ProviderBase<Object?>():
        _elements[target]?._invalidate();
      case Family():
        for (final p in target._built) {
          _elements[p]?._invalidate();
        }
      default:
        throw ArgumentError.value(
          target,
          'target',
          'Expected a provider or a family.',
        );
    }
  }

  /// Dispose and forget a provider — or a whole family — entirely.
  void evict(Object target) {
    switch (target) {
      case ProviderBase<Object?>():
        _elements.remove(target)?.dispose();
      case Family():
        for (final p in target._built) {
          _elements.remove(p)?.dispose();
        }
        target._clear();
      default:
        throw ArgumentError.value(
          target,
          'target',
          'Expected a provider or a family.',
        );
    }
  }

  /// Listen to changes. Returns an unsubscribe function.
  VoidCallback listen<T>(
    ProviderBase<T> target,
    void Function(T previous, T next) listener,
  ) {
    final element = _element(target);

    void wrapped(dynamic previous, dynamic next) =>
        listener(previous as T, next as T);

    element._manualListeners.add(wrapped);
    return () => element._manualListeners.remove(wrapped);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final element in _elements.values) {
      element.dispose();
    }
    _elements.clear();
  }
}

// =============================================================================
// FLUTTER INTEGRATION
// =============================================================================

class _InheritedProviderScope extends InheritedWidget {
  final ProviderContainer container;

  const _InheritedProviderScope({
    required this.container,
    required super.child,
  });

  @override
  bool updateShouldNotify(_InheritedProviderScope oldWidget) =>
      container != oldWidget.container;
}

/// Wrap your app once. Pass a [container] to share one between tests and
/// widgets, or an [observer] for logging.
class ProviderScope extends StatefulWidget {
  final Widget child;
  final ProviderObserver? observer;
  final ProviderContainer? container;

  const ProviderScope({
    super.key,
    required this.child,
    this.observer,
    this.container,
  });

  static ProviderContainer containerOf(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<_InheritedProviderScope>();
    assert(
      scope != null,
      'No ProviderScope found. Wrap your app with ProviderScope.',
    );
    return scope!.container;
  }

  @override
  State<ProviderScope> createState() => _ProviderScopeState();
}

class _ProviderScopeState extends State<ProviderScope> {
  late final ProviderContainer _container =
      widget.container ?? ProviderContainer(observer: widget.observer);

  @override
  void dispose() {
    if (widget.container == null) _container.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      _InheritedProviderScope(container: _container, child: widget.child);
}

final Expando<Map<ProviderBase<Object?>, VoidCallback>> _subscriptions =
    Expando('managerSubscriptions');

extension ManagerBuildContext on BuildContext {
  /// Watch: read the value and rebuild this widget on every change —
  /// including `notifyListeners()` from reactive providers and
  /// [AsyncValue] transitions. Reads as a plain call: `context(p)`.
  ///
  /// ```dart
  /// final counter = context(counterProvider);          // reactive object
  /// final user    = context(userProvider);             // AsyncValue<User>
  /// ```
  T call<T>(ProviderBase<T> target) {
    final container = ProviderScope.containerOf(this);
    final element = this as Element;

    final subs = _subscriptions[element] ??= {};
    if (!subs.containsKey(target)) {
      late final VoidCallback unsubscribe;
      unsubscribe = container.listen<T>(target, (previous, next) {
        if (element.mounted) {
          element.markNeedsBuild();
        } else {
          unsubscribe();
          _subscriptions[element]?.remove(target);
        }
      });
      subs[target] = unsubscribe;
    }
    return container.get(target);
  }

  /// One-shot read: no subscription, no rebuilds. For callbacks.
  T get<T>(ProviderBase<T> target) =>
      ProviderScope.containerOf(this).get(target);

  /// Await an [AsyncProvider]'s data. For callbacks and event handlers.
  Future<T> future<T>(AsyncProvider<T> target) =>
      ProviderScope.containerOf(this).future(target);

  /// Mark a provider or family as expired (refetch/re-create).
  void invalidate(Object target) =>
      ProviderScope.containerOf(this).invalidate(target);

  /// Force re-creation now and return the new value.
  T refresh<T>(ProviderBase<T> target) =>
      ProviderScope.containerOf(this).refresh(target);
}
