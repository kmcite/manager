/// Manager — reactive dependency injection with implicit tracking.
///
/// One concept: a [provider]. Inert singletons, mutable state, futures,
/// streams, and per-argument families. Widgets and providers are the same
/// kind of node: both are a [Ref], so inside a consumer's `build` the
/// `context` *is* the ref.
///
/// Reactivity has exactly one source: [StateProvider], written through
/// `ref.set` / `ref.mutate`. Nothing else notifies on its own.
///
/// No code generation, no reflection, no runtime registration.
library;

import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

// =============================================================================
// ASYNC VALUE
// =============================================================================

/// The state of an async provider: loading, data, or error.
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

  /// The current value, falling back to the previous value during a refetch
  /// or after an error. `null` if no value has ever been produced.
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
// REF — implemented by provider elements AND consumer widget elements
// =============================================================================

/// A node in the graph. Provider creation bodies get one; so does every
/// [ConsumerWidget] / [ProviderConsumer] / [ConsumerStatefulWidget] build,
/// where `context` *is* the ref.
abstract interface class Ref {
  /// The container this node resolves against.
  ProviderContainer get container;

  /// Watch [target]: returns its value and re-runs *this* node whenever it
  /// changes. Reads as a plain call: `ref(other)` / `context(other)`.
  T call<T>(ProviderBase<T> target);

  /// Read [target] once, without creating a dependency.
  T get<T>(ProviderBase<T> target);

  /// Watch [target]'s *build identity* and await its data. Re-runs this node
  /// when [target] is invalidated or refreshed — not on `loading -> data`.
  ///
  /// ```dart
  /// final user = await ref.future(userProvider);
  /// ```
  Future<T> future<T>(AsyncProviderBase<T> target);

  /// Write a [StateProvider]. Notifies watchers if the value differs by `==`.
  /// Untracked — writing never creates a dependency.
  void set<T>(StateProvider<T> target, T value);

  /// Read-modify-write on a [StateProvider]. Returns the new value.
  T mutate<T>(StateProvider<T> target, T Function(T current) transform);

  /// Manual subscription. Returns an unsubscribe function you own.
  VoidCallback listen<T>(
    ProviderBase<T> target,
    void Function(T previous, T next) listener,
  );

  /// Invalidate a provider or a whole family (see
  /// [ProviderContainer.invalidate]).
  void invalidate(Object target);

  /// Force re-creation now and return the new value.
  T refresh<T>(ProviderBase<T> target);

  /// Register cleanup. On a provider: before every re-creation and on
  /// dispose. On a widget: on unmount.
  void onDispose(VoidCallback callback);
}

/// Keys a subscription: the same provider can be watched by value or by
/// build-identity ([Ref.future]) independently.
typedef _Edge = (ProviderBase<Object?> target, bool byIdentity);

/// Shared tracking machinery for provider elements and widget elements.
/// Track during the body, prune everything not re-read afterwards.
mixin _RefNode implements Ref {
  final Map<_Edge, VoidCallback> _edges = {};
  Set<_Edge>? _tracked;

  @override
  ProviderContainer get container;

  /// Called when any watched dependency changes.
  void _onDependencyChanged();

  void _beginTracking() => _tracked = <_Edge>{};

  void _endTracking() {
    final tracked = _tracked;
    _tracked = null;
    if (tracked == null) return;
    _edges.removeWhere((edge, unsubscribe) {
      if (tracked.contains(edge)) return false;
      unsubscribe();
      return true;
    });
  }

  void _disposeTracking() {
    for (final unsubscribe in _edges.values) {
      unsubscribe();
    }
    _edges.clear();
    _tracked = null;
  }

  @override
  T call<T>(ProviderBase<T> target) {
    final edge = (target, false);
    _tracked?.add(edge);
    _edges.putIfAbsent(
      edge,
      () => container.listen<T>(target, (_, __) => _onDependencyChanged()),
    );
    return container.get(target);
  }

  @override
  T get<T>(ProviderBase<T> target) => container.get(target);

  @override
  Future<T> future<T>(AsyncProviderBase<T> target) {
    final edge = (target, true);
    _tracked?.add(edge);
    final element = container._element(target);
    _edges.putIfAbsent(
      edge,
      () => element._addRebuildListener(_onDependencyChanged),
    );
    element._ensureBuilt();
    return element._pending! as Future<T>;
  }

  @override
  void set<T>(StateProvider<T> target, T value) => container.set(target, value);

  @override
  T mutate<T>(StateProvider<T> target, T Function(T current) transform) =>
      container.mutate(target, transform);

  @override
  VoidCallback listen<T>(
    ProviderBase<T> target,
    void Function(T previous, T next) listener,
  ) => container.listen(target, listener);

  @override
  void invalidate(Object target) => container.invalidate(target);

  @override
  T refresh<T>(ProviderBase<T> target) => container.refresh(target);
}

// =============================================================================
// PROVIDERS
// =============================================================================

/// Base of every provider. Identity is the object itself: declare providers
/// as global `final` variables.
sealed class ProviderBase<T> {
  final String? name;

  const ProviderBase._({this.name});

  T _init(_ProviderElement<T> element);

  /// Watch this provider from [context]: `provider(context)` is the mirror
  /// of `context(provider)`. Same semantics — rebuilds on every change.
  T call(BuildContext context) => context(this);

  @override
  String toString() => name ?? '$runtimeType#${identityHashCode(this)}';
}

/// A lazy singleton. Created once, inert: it never notifies on its own.
/// Watchers re-run only if it is invalidated or one of its own dependencies
/// changes. Use [Ref.onDispose] for cleanup — nothing is disposed for you.
///
/// For services, repositories, clients, config.
final class Provider<T> extends ProviderBase<T> {
  final T Function(Ref ref) _create;

  const Provider._(this._create, {super.name}) : super._();

  @override
  T _init(_ProviderElement<T> element) => _create(element);
}

/// The only reactive primitive. Holds a value; writing it with [Ref.set] or
/// [Ref.mutate] notifies watchers *without* re-running the creation body.
///
/// Invalidating a [StateProvider] re-runs the body and therefore resets it
/// to its initial value.
final class StateProvider<T> extends ProviderBase<T> {
  final T Function(Ref ref) _create;

  const StateProvider._(this._create, {super.name}) : super._();

  @override
  T _init(_ProviderElement<T> element) => _create(element);
}

/// Common base of [FutureProvider] and [StreamProvider].
sealed class AsyncProviderBase<T> extends ProviderBase<AsyncValue<T>> {
  /// Keep serving the previous value as `AsyncData(v, isRefreshing: true)`
  /// while a refetch runs, instead of flashing a spinner over data the UI
  /// already has.
  final bool staleWhileRevalidate;

  const AsyncProviderBase._({super.name, this.staleWhileRevalidate = true})
    : super._();

  AsyncValue<T> _seed(T? previous) {
    if (previous == null) return AsyncLoading<T>();
    return staleWhileRevalidate
        ? AsyncData<T>(previous, isRefreshing: true)
        : AsyncLoading<T>(previous: previous);
  }
}

/// A one-shot async value exposed as [AsyncValue].
final class FutureProvider<T> extends AsyncProviderBase<T> {
  final Future<T> Function(Ref ref) _fetch;

  const FutureProvider._(
    this._fetch, {
    super.name,
    super.staleWhileRevalidate,
  }) : super._();

  @override
  AsyncValue<T> _init(_ProviderElement<AsyncValue<T>> element) {
    final previous = element._stateOrNull?.valueOrNull;
    final buildId = element._buildId;
    final completer = Completer<T>();
    completer.future.ignore();
    element._pending = completer.future;

    Future<T>.sync(() => _fetch(element)).then(
      (value) {
        if (!completer.isCompleted) completer.complete(value);
        if (element._buildId != buildId || element._disposed) return;
        element._setState(AsyncData<T>(value));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
        if (element._buildId != buildId || element._disposed) return;
        element._setState(AsyncError<T>(error, stackTrace, previous: previous));
      },
    );

    return _seed(previous);
  }
}

/// A live async value exposed as [AsyncValue]. Every emission becomes
/// [AsyncData]; the subscription is cancelled on re-creation and on dispose.
final class StreamProvider<T> extends AsyncProviderBase<T> {
  final Stream<T> Function(Ref ref) _open;

  const StreamProvider._(
    this._open, {
    super.name,
    super.staleWhileRevalidate,
  }) : super._();

  @override
  AsyncValue<T> _init(_ProviderElement<AsyncValue<T>> element) {
    final previous = element._stateOrNull?.valueOrNull;
    final buildId = element._buildId;
    final completer = Completer<T>();
    completer.future.ignore();
    element._pending = completer.future;

    final subscription = _open(element).listen(
      (value) {
        if (!completer.isCompleted) completer.complete(value);
        if (element._buildId != buildId || element._disposed) return;
        element._setState(AsyncData<T>(value));
      },
      onError: (Object error, StackTrace stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
        if (element._buildId != buildId || element._disposed) return;
        element._setState(
          AsyncError<T>(
            error,
            stackTrace,
            previous: element._stateOrNull?.valueOrNull,
          ),
        );
      },
      onDone: () {
        if (!completer.isCompleted) {
          completer.completeError(
            StateError('Stream for $this closed before emitting.'),
            StackTrace.current,
          );
        }
      },
    );
    element.onDispose(subscription.cancel);

    return _seed(previous);
  }
}

// =============================================================================
// FAMILIES (parameterized providers)
// =============================================================================

/// Common interface of every family.
sealed class Family {
  Iterable<ProviderBase<Object?>> get _built;

  void _clear();
}

/// One definition, one cached instance per argument:
/// `final post = provider.family((ref, int id) => PostRepo(id));`
/// then `context(post(42))`. Arguments are compared with `==` — records make
/// good multi-value keys.
final class ProviderFamily<T, A> implements Family {
  final T Function(Ref ref, A arg) _create;
  final String? name;
  final Map<A, Provider<T>> _instances = {};

  ProviderFamily._(this._create, {this.name});

  Provider<T> call(A arg) => _instances.putIfAbsent(
    arg,
    () => Provider<T>._(
      (ref) => _create(ref, arg),
      name: '${name ?? 'Family<$T, $A>'}($arg)',
    ),
  );

  @override
  Iterable<ProviderBase<Object?>> get _built => _instances.values;

  @override
  void _clear() => _instances.clear();
}

/// [StateProvider] parameterized by argument: one writable cell per key.
final class StateProviderFamily<T, A> implements Family {
  final T Function(Ref ref, A arg) _create;
  final String? name;
  final Map<A, StateProvider<T>> _instances = {};

  StateProviderFamily._(this._create, {this.name});

  StateProvider<T> call(A arg) => _instances.putIfAbsent(
    arg,
    () => StateProvider<T>._(
      (ref) => _create(ref, arg),
      name: '${name ?? 'StateFamily<$T, $A>'}($arg)',
    ),
  );

  @override
  Iterable<ProviderBase<Object?>> get _built => _instances.values;

  @override
  void _clear() => _instances.clear();
}

/// [FutureProvider] parameterized by argument.
final class FutureProviderFamily<T, A> implements Family {
  final Future<T> Function(Ref ref, A arg) _fetch;
  final String? name;
  final bool staleWhileRevalidate;
  final Map<A, FutureProvider<T>> _instances = {};

  FutureProviderFamily._(
    this._fetch, {
    this.name,
    this.staleWhileRevalidate = true,
  });

  FutureProvider<T> call(A arg) => _instances.putIfAbsent(
    arg,
    () => FutureProvider<T>._(
      (ref) => _fetch(ref, arg),
      name: '${name ?? 'AsyncFamily<$T, $A>'}($arg)',
      staleWhileRevalidate: staleWhileRevalidate,
    ),
  );

  @override
  Iterable<ProviderBase<Object?>> get _built => _instances.values;

  @override
  void _clear() => _instances.clear();
}

/// [StreamProvider] parameterized by argument.
final class StreamProviderFamily<T, A> implements Family {
  final Stream<T> Function(Ref ref, A arg) _open;
  final String? name;
  final bool staleWhileRevalidate;
  final Map<A, StreamProvider<T>> _instances = {};

  StreamProviderFamily._(
    this._open, {
    this.name,
    this.staleWhileRevalidate = true,
  });

  StreamProvider<T> call(A arg) => _instances.putIfAbsent(
    arg,
    () => StreamProvider<T>._(
      (ref) => _open(ref, arg),
      name: '${name ?? 'StreamFamily<$T, $A>'}($arg)',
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
/// final api    = provider((ref) => Api());                        // inert
/// final filter = provider.state((ref) => Filter.today());         // reactive
/// final me     = provider.future((ref) => ref(api).me());         // async
/// final ticks  = provider.stream((ref) => ref(api).events());     // live
/// final post   = provider.asyncFamily((ref, int id) =>
///                    ref(api).post(id));                          // per-arg
/// ```
const provider = ProviderFactory._();

final class ProviderFactory {
  const ProviderFactory._();

  /// A lazy singleton. Inert — never notifies on its own.
  Provider<T> call<T>(T Function(Ref ref) create, {String? name}) =>
      Provider<T>._(create, name: name);

  /// A mutable reactive value. The only thing that notifies on write.
  StateProvider<T> state<T>(T Function(Ref ref) create, {String? name}) =>
      StateProvider<T>._(create, name: name);

  /// An async value with [AsyncValue] states.
  FutureProvider<T> future<T>(
    Future<T> Function(Ref ref) fetch, {
    String? name,
    bool staleWhileRevalidate = true,
  }) => FutureProvider<T>._(
    fetch,
    name: name,
    staleWhileRevalidate: staleWhileRevalidate,
  );

  /// A live async value with [AsyncValue] states.
  StreamProvider<T> stream<T>(
    Stream<T> Function(Ref ref) open, {
    String? name,
    bool staleWhileRevalidate = true,
  }) => StreamProvider<T>._(
    open,
    name: name,
    staleWhileRevalidate: staleWhileRevalidate,
  );

  /// A parameterized provider: one instance cached per argument.
  ProviderFamily<T, A> family<T, A>(
    T Function(Ref ref, A arg) create, {
    String? name,
  }) => ProviderFamily<T, A>._(create, name: name);

  /// A parameterized [StateProvider]: one writable cell per argument.
  StateProviderFamily<T, A> stateFamily<T, A>(
    T Function(Ref ref, A arg) create, {
    String? name,
  }) => StateProviderFamily<T, A>._(create, name: name);

  /// A parameterized async provider: one cache entry per argument.
  FutureProviderFamily<T, A> asyncFamily<T, A>(
    Future<T> Function(Ref ref, A arg) fetch, {
    String? name,
    bool staleWhileRevalidate = true,
  }) => FutureProviderFamily<T, A>._(
    fetch,
    name: name,
    staleWhileRevalidate: staleWhileRevalidate,
  );

  /// A parameterized stream provider: one subscription per argument.
  StreamProviderFamily<T, A> streamFamily<T, A>(
    Stream<T> Function(Ref ref, A arg) open, {
    String? name,
    bool staleWhileRevalidate = true,
  }) => StreamProviderFamily<T, A>._(
    open,
    name: name,
    staleWhileRevalidate: staleWhileRevalidate,
  );
}

// =============================================================================
// INTERNAL ELEMENT
// =============================================================================

class _ProviderElement<T> with _RefNode {
  final ProviderBase<T> provider;

  @override
  final ProviderContainer container;

  T? _state;
  bool _initialized = false;
  bool _isBuilding = false;
  bool _stale = false;
  bool _disposed = false;
  int _buildId = 0;
  Future<Object?>? _pending;

  final List<void Function(Object? previous, Object? next)> _listeners = [];
  final List<VoidCallback> _rebuildListeners = [];
  final List<VoidCallback> _disposeCallbacks = [];

  _ProviderElement(this.provider, this.container);

  T? get _stateOrNull => _initialized ? _state : null;

  bool get _isWatched => _listeners.isNotEmpty || _rebuildListeners.isNotEmpty;

  T get value {
    _ensureBuilt();
    return _state as T;
  }

  void _ensureBuilt() {
    if (!_initialized || _stale) _build();
  }

  // ---- build ---------------------------------------------------------------

  void _build() {
    if (_isBuilding) {
      final cycle = CircularDependencyException([
        ...container._buildStack.map((e) => e.provider),
        provider,
      ]);
      container.observer?.didFailWithCycle(provider, cycle);
      throw cycle;
    }

    _isBuilding = true;
    container._buildStack.add(this);
    _buildId++;
    _stale = false;
    _runDisposeCallbacks();
    _beginTracking();

    try {
      _state = provider._init(this);
      _initialized = true;
      container.observer?.didCreateProvider(provider, _state);
    } finally {
      _endTracking();
      container._buildStack.removeLast();
      _isBuilding = false;
    }
  }

  void _rebuild() {
    if (_disposed) return;
    final wasInitialized = _initialized;
    final old = _state;
    _build();
    if (wasInitialized) {
      for (final listener in List.of(_rebuildListeners)) {
        listener();
      }
      if (old != _state) _notify(old as T, _state as T);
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

  @override
  void _onDependencyChanged() => _rebuild();

  // ---- state & notification ------------------------------------------------

  /// New value for the *current* build: an async emission, or a write to a
  /// [StateProvider]. Does not re-run the creation body.
  void _setState(T next) {
    if (_disposed) return;
    final old = _state;
    if (_initialized && old == next) return;
    _state = next;
    _initialized = true;
    _notify(old as T, next);
  }

  void _notify(T previous, T next) {
    container.observer?.didUpdateProvider(provider, previous, next);
    for (final listener in List.of(_listeners)) {
      listener(previous, next);
    }
  }

  /// Subscribe to *re-creation* (build identity), not to value changes.
  VoidCallback _addRebuildListener(VoidCallback listener) {
    _rebuildListeners.add(listener);
    return () => _rebuildListeners.remove(listener);
  }

  // ---- Ref -----------------------------------------------------------------

  @override
  void onDispose(VoidCallback callback) => _disposeCallbacks.add(callback);

  // ---- teardown ------------------------------------------------------------

  void _runDisposeCallbacks() {
    if (_initialized) container.observer?.didDisposeProvider(provider);
    for (final callback in List.of(_disposeCallbacks)) {
      callback();
    }
    _disposeCallbacks.clear();
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _disposeTracking();
    _runDisposeCallbacks();
    _listeners.clear();
    _rebuildListeners.clear();
    _initialized = false;
  }
}

// =============================================================================
// CONTAINER
// =============================================================================

/// Owns every provider's state. Usually created for you by [ProviderScope];
/// create one manually in tests: `final container = ProviderContainer();`.
class ProviderContainer {
  final Map<ProviderBase<Object?>, _ProviderElement<Object?>> _elements = {};
  final ProviderObserver? observer;
  final List<_ProviderElement<Object?>> _buildStack = [];
  bool _disposed = false;

  ProviderContainer({this.observer});

  _ProviderElement<T> _element<T>(ProviderBase<T> provider) {
    assert(!_disposed, 'ProviderContainer was already disposed.');
    return _elements.putIfAbsent(
          provider,
          () => _ProviderElement<T>(provider, this),
        )
        as _ProviderElement<T>;
  }

  /// Read a provider (creates it lazily). `container(p)` also works.
  T get<T>(ProviderBase<T> provider) => _element(provider).value;

  T call<T>(ProviderBase<T> provider) => get(provider);

  /// Write a [StateProvider] without re-running its creation body.
  void set<T>(StateProvider<T> target, T value) {
    final element = _element(target);
    element._ensureBuilt();
    element._setState(value);
  }

  /// Read-modify-write on a [StateProvider]. Returns the new value.
  T mutate<T>(StateProvider<T> target, T Function(T current) transform) {
    final element = _element(target);
    final next = transform(element.value);
    element._setState(next);
    return next;
  }

  /// Await an async provider's data, bypassing [AsyncValue] states.
  Future<T> future<T>(AsyncProviderBase<T> provider) {
    final element = _element(provider);
    element._ensureBuilt();
    return element._pending! as Future<T>;
  }

  /// Force re-creation now and return the new value.
  T refresh<T>(ProviderBase<T> provider) {
    final element = _element(provider);
    element._ensureBuilt();
    element._rebuild();
    return element.value;
  }

  /// Mark a provider — or every built instance of a family — as expired.
  /// Watched providers re-create immediately (async ones refetch with
  /// stale-while-revalidate; [StateProvider]s reset); unwatched ones
  /// re-create on next read.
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

  /// Listen to value changes. Returns an unsubscribe function.
  VoidCallback listen<T>(
    ProviderBase<T> target,
    void Function(T previous, T next) listener,
  ) {
    final element = _element(target);

    void wrapped(Object? previous, Object? next) =>
        listener(previous as T, next as T);

    element._listeners.add(wrapped);
    return () => element._listeners.remove(wrapped);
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
    final scope = context
        .dependOnInheritedWidgetOfExactType<_InheritedProviderScope>();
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

/// Marks an element dirty, deferring to the next frame if we are already
/// inside the build phase (e.g. a write fired from a creation body).
void _markDirty(Element element) {
  if (!element.mounted) return;
  if (SchedulerBinding.instance.schedulerPhase ==
      SchedulerPhase.persistentCallbacks) {
    SchedulerBinding.instance.addPostFrameCallback((_) {
      if (element.mounted) element.markNeedsBuild();
    });
  } else {
    element.markNeedsBuild();
  }
}

// ---- stateless consumer ----------------------------------------------------

/// A widget whose element *is* a [Ref]. Everything read with `context(p)`
/// during [build] is watched implicitly; anything not read again on the next
/// build is unsubscribed automatically.
abstract class ConsumerWidget extends Widget {
  const ConsumerWidget({super.key});

  Widget build(BuildContext context);

  @override
  Element createElement() => _ConsumerElement(this);
}

/// Inline form: `ProviderConsumer(builder: (context) => ...)`.
class ProviderConsumer extends ConsumerWidget {
  final Widget Function(BuildContext context) builder;

  const ProviderConsumer({super.key, required this.builder});

  @override
  Widget build(BuildContext context) => builder(context);
}

class _ConsumerElement extends ComponentElement with _RefNode {
  _ConsumerElement(ConsumerWidget super.widget);

  ProviderContainer? _container;
  final List<VoidCallback> _disposeCallbacks = [];

  @override
  ProviderContainer get container =>
      _container ??= ProviderScope.containerOf(this);

  @override
  void _onDependencyChanged() => _markDirty(this);

  @override
  void onDispose(VoidCallback callback) => _disposeCallbacks.add(callback);

  @override
  Widget build() {
    _container = ProviderScope.containerOf(this);
    _beginTracking();
    try {
      return (widget as ConsumerWidget).build(this);
    } finally {
      _endTracking();
    }
  }

  @override
  void update(covariant ConsumerWidget newWidget) {
    super.update(newWidget);
    rebuild(force: true);
  }

  @override
  void unmount() {
    _disposeTracking();
    for (final callback in List.of(_disposeCallbacks)) {
      callback();
    }
    _disposeCallbacks.clear();
    super.unmount();
  }
}

// ---- stateful consumer -----------------------------------------------------

/// [StatefulWidget] whose element is a [Ref]. Pair with [ConsumerState].
abstract class ConsumerStatefulWidget extends StatefulWidget {
  const ConsumerStatefulWidget({super.key});

  @override
  StatefulElement createElement() => _ConsumerStatefulElement(this);
}

abstract class ConsumerState<W extends ConsumerStatefulWidget>
    extends State<W> {
  /// The element, typed as a [Ref]. `context(p)` works too.
  Ref get ref => context as Ref;
}

class _ConsumerStatefulElement extends StatefulElement with _RefNode {
  _ConsumerStatefulElement(ConsumerStatefulWidget super.widget);

  ProviderContainer? _container;
  final List<VoidCallback> _disposeCallbacks = [];

  @override
  ProviderContainer get container =>
      _container ??= ProviderScope.containerOf(this);

  @override
  void _onDependencyChanged() => _markDirty(this);

  @override
  void onDispose(VoidCallback callback) => _disposeCallbacks.add(callback);

  @override
  Widget build() {
    _container = ProviderScope.containerOf(this);
    _beginTracking();
    try {
      return super.build();
    } finally {
      _endTracking();
    }
  }

  @override
  void unmount() {
    _disposeTracking();
    for (final callback in List.of(_disposeCallbacks)) {
      callback();
    }
    _disposeCallbacks.clear();
    super.unmount();
  }
}

// ---- BuildContext == Ref ---------------------------------------------------

extension ManagerBuildContext on BuildContext {
  /// This context as a [Ref]. Only consumer elements qualify.
  Ref get ref {
    final self = this;
    assert(
      self is Ref,
      'context is not a Ref. Watching requires ProviderConsumer, '
      'ConsumerWidget or ConsumerStatefulWidget. '
      'For a one-shot read use context.get(provider).',
    );
    return self as Ref;
  }

  /// Watch: read the value and rebuild this widget on every change —
  /// [StateProvider] writes and [AsyncValue] transitions included.
  ///
  /// ```dart
  /// final mode = context(themeProvider);   // reactive value
  /// final user = context(userProvider);    // AsyncValue<User>
  /// ```
  T call<T>(ProviderBase<T> target) => ref(target);

  /// One-shot read: no subscription, no rebuilds. Works on any context.
  T get<T>(ProviderBase<T> target) =>
      ProviderScope.containerOf(this).get(target);

  /// Write a [StateProvider]. Untracked — safe inside callbacks and builds.
  void set<T>(StateProvider<T> target, T value) =>
      ProviderScope.containerOf(this).set(target, value);

  /// Read-modify-write on a [StateProvider]. Returns the new value.
  T mutate<T>(StateProvider<T> target, T Function(T current) transform) =>
      ProviderScope.containerOf(this).mutate(target, transform);

  /// Await an async provider's data. For callbacks; does not subscribe.
  Future<T> future<T>(AsyncProviderBase<T> target) =>
      ProviderScope.containerOf(this).future(target);

  /// Mark a provider or family as expired (refetch / re-create / reset).
  void invalidate(Object target) =>
      ProviderScope.containerOf(this).invalidate(target);

  /// Force re-creation now and return the new value.
  T refresh<T>(ProviderBase<T> target) =>
      ProviderScope.containerOf(this).refresh(target);

  /// Manual subscription you own and must cancel.
  VoidCallback listen<T>(
    ProviderBase<T> target,
    void Function(T previous, T next) listener,
  ) => ProviderScope.containerOf(this).listen(target, listener);
}
