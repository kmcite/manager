import 'package:flutter/widgets.dart';

// =============================================================================
// 1. EXCEPTIONS & OBSERVER
// =============================================================================

class CircularDependencyException implements Exception {
  final List<Provider<dynamic>> cyclePath;

  CircularDependencyException(this.cyclePath);

  @override
  String toString() {
    final pathString = cyclePath.map((p) => p.toString()).join(' -> ');
    return 'CircularDependencyException: Circular dependency detected!\n'
        '  Resolution Path: $pathString\n'
        '  Fix: Break the loop by using a callback or ref.get instead of ref.call inside creation body.';
  }
}

abstract class ProviderObserver {
  void didCreateProvider(Provider<dynamic> provider, Object? value) {}
  void didUpdateProvider(
    Provider<dynamic> provider,
    Object? previousValue,
    Object? newValue,
  ) {}
  void didDisposeProvider(Provider<dynamic> provider) {}
  void didTriggerListener(
    Provider<dynamic> provider,
    Object? previousValue,
    Object? newValue,
  ) {}
  void didFailWithCycle(
    Provider<dynamic> provider,
    CircularDependencyException exception,
  ) {}
}

// =============================================================================
// 2. CORE INTERFACES & PROVIDER DEFINITION
// =============================================================================

abstract class Ref {
  T get<T>(Provider<T> provider);
  T call<T>(Provider<T> provider);

  void Function() listen<T>(
    Provider<T> provider,
    void Function(T previous, T next) listener,
  );

  void onDispose(void Function() cb);
}

/// Single entry point for ALL providers — plain values and reactive
/// (Listenable) values alike. Reactivity is auto-detected at build time;
/// see `_ProviderElement._build()`. No separate factory needed.
Provider<T> provider<T>(T Function(Ref ref) create, {String? name}) =>
    Provider(create, name: name);

class Provider<T> {
  final T Function(Ref ref) _create;
  final String? name;

  Provider(this._create, {this.name});

  Type get type => T;

  @override
  String toString() => name ?? 'Provider<$T>#${identityHashCode(this)}';
}

// =============================================================================
// 3. INTERNAL ELEMENT & GRAPH LOGIC
// =============================================================================

class _ProviderElement<T> implements Ref {
  final Provider<T> provider;
  final ProviderContainer container;

  T? _state;
  bool _initialized = false;
  bool _isBuilding = false;

  final Set<_ProviderElement> _dependencies = {};
  final Set<_ProviderElement> _dependents = {};
  final List<void Function(dynamic previous, dynamic next)> _manualListeners =
      [];
  final List<void Function()> _disposeCallbacks = [];

  _ProviderElement(this.provider, this.container);

  T get value {
    if (!_initialized) {
      _build();
    }
    return _state as T;
  }

  void _build() {
    if (_isBuilding) {
      final cyclePath = [
        ...container._buildStack.map((e) => e.provider),
        provider,
      ];
      final exception = CircularDependencyException(cyclePath);
      container.observer?.didFailWithCycle(provider, exception);
      throw exception;
    }

    _isBuilding = true;
    container._buildStack.add(this);

    _cleanupDependencies();
    _runDisposeCallbacks();

    final previousActive = container._activeElement;
    container._activeElement = this;

    try {
      _state = provider._create(this);
      _initialized = true;

      // Auto-reactivity: if the created value happens to be Listenable
      // (ValueNotifier, ChangeNotifier, or any custom subclass), wire it
      // to notifyListenersOnly() automatically. This is a runtime
      // capability check, not a type-level branch — plain values (int,
      // String, a POJO, a service class, etc.) just skip this block and
      // behave exactly like a static, non-reactive provider.
      final state = _state;
      if (state is Listenable) {
        void listener() => notifyListenersOnly();
        state.addListener(listener);

        _disposeCallbacks.add(() {
          state.removeListener(listener);
          if (state is ChangeNotifier) {
            state.dispose();
          }
        });
      }

      container.observer?.didCreateProvider(provider, _state);
    } finally {
      container._activeElement = previousActive;
      container._buildStack.removeLast();
      _isBuilding = false;
    }
  }

  @override
  T get<T>(Provider<T> target) => container.get(target);

  @override
  T call<T>(Provider<T> target) {
    final targetElement = container._getElement(target);
    targetElement._dependents.add(this);
    _dependencies.add(targetElement);
    return targetElement.value;
  }

  @override
  void Function() listen<T>(
    Provider<T> target,
    void Function(T previous, T next) listener,
  ) {
    final targetElement = container._getElement(target);

    void wrappedListener(dynamic prev, dynamic next) {
      listener(prev as T, next as T);
      container.observer?.didTriggerListener(target, prev, next);
    }

    targetElement._manualListeners.add(wrappedListener);

    return () {
      targetElement._manualListeners.remove(wrappedListener);
    };
  }

  @override
  void onDispose(void Function() cb) {
    _disposeCallbacks.add(cb);
  }

  /// Fires manual listeners + dependents WITHOUT re-running `_build()`.
  /// Triggered when an internal Listenable (auto-wired above) calls
  /// notifyListeners() — the object identity is preserved, only its
  /// internal state changed, so we skip a full rebuild.
  void notifyListenersOnly() {
    container.observer?.didUpdateProvider(provider, _state, _state);

    for (final listener in List.from(_manualListeners)) {
      listener(_state, _state);
    }

    for (final dependent in List.from(_dependents)) {
      dependent._rebuild();
    }
  }

  void _notify(T previous, T next) {
    container.observer?.didUpdateProvider(provider, previous, next);

    for (final listener in List.from(_manualListeners)) {
      listener(previous, next);
    }

    for (final dependent in List.from(_dependents)) {
      dependent._rebuild();
    }
  }

  void _rebuild() {
    final oldState = _state;
    _build();
    if (_initialized && oldState != _state) {
      _notify(oldState as T, _state as T);
    }
  }

  void _cleanupDependencies() {
    for (final dep in _dependencies) {
      dep._dependents.remove(this);
    }
    _dependencies.clear();
  }

  void _runDisposeCallbacks() {
    if (_initialized) {
      container.observer?.didDisposeProvider(provider);
    }
    for (final cb in List.from(_disposeCallbacks)) {
      cb();
    }
    _disposeCallbacks.clear();
  }

  void dispose() {
    _cleanupDependencies();
    _runDisposeCallbacks();
    _manualListeners.clear();
    _dependents.clear();
    _initialized = false;
  }
}

// =============================================================================
// 4. PROVIDER CONTAINER
// =============================================================================

class ProviderContainer {
  final Map<Provider, _ProviderElement> _elements = {};
  final ProviderObserver? observer;

  _ProviderElement? _activeElement;
  final List<_ProviderElement> _buildStack = [];

  ProviderContainer({this.observer});

  _ProviderElement<T> _getElement<T>(Provider<T> provider) {
    return _elements.putIfAbsent(
          provider,
          () => _ProviderElement<T>(provider, this),
        )
        as _ProviderElement<T>;
  }

  T get<T>(Provider<T> provider) => _getElement(provider).value;

  T call<T>(Provider<T> provider) => get(provider);

  void refresh<T>(Provider<T> provider) {
    final element = _elements[provider];
    if (element != null) {
      element._rebuild();
    }
  }

  void Function() listen<T>(
    Provider<T> target,
    void Function(T previous, T next) listener,
  ) {
    final element = _getElement(target);

    void wrappedListener(dynamic prev, dynamic next) {
      listener(prev as T, next as T);
      observer?.didTriggerListener(target, prev, next);
    }

    element._manualListeners.add(wrappedListener);

    return () {
      element._manualListeners.remove(wrappedListener);
    };
  }

  void dispose() {
    for (final element in _elements.values) {
      element.dispose();
    }
    _elements.clear();
  }
}

// =============================================================================
// 5. FLUTTER INTEGRATION (ProviderScope & BuildContext Extensions)
// =============================================================================

class _InheritedProviderScope extends InheritedWidget {
  final ProviderContainer container;

  const _InheritedProviderScope({
    required this.container,
    required super.child,
  });

  @override
  bool updateShouldNotify(_InheritedProviderScope oldWidget) {
    return container != oldWidget.container;
  }
}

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

  @override
  State<ProviderScope> createState() => _ProviderScopeState();

  static ProviderContainer containerOf(BuildContext context) {
    final scope = context
        .dependOnInheritedWidgetOfExactType<_InheritedProviderScope>();
    assert(
      scope != null,
      'No ProviderScope found in context. Ensure your app is wrapped with ProviderScope.',
    );
    return scope!.container;
  }
}

class _ProviderScopeState extends State<ProviderScope> {
  late final ProviderContainer _container;

  @override
  void initState() {
    super.initState();
    _container =
        widget.container ?? ProviderContainer(observer: widget.observer);
  }

  @override
  void dispose() {
    if (widget.container == null) {
      _container.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return _InheritedProviderScope(
      container: _container,
      child: widget.child,
    );
  }
}

final Expando<Map<Provider<dynamic>, void Function()>> _elementSubscriptions =
    Expando('ProviderElementSubscriptions');

extension BuildContextX on BuildContext {
  /// Reads [provider], subscribes this widget's Element to it exactly once
  /// (idempotent per Element), and calls `markNeedsBuild()` on any change —
  /// including internal notifyListeners() calls from a reactive provider.
  ///
  /// Single entry point for both plain and reactive providers:
  ///   final client = context.call(apiClientProvider);        // plain
  ///   final count  = context.call(counterProvider).value;    // reactive
  T call<T>(Provider<T> provider) {
    final container = ProviderScope.containerOf(this);
    final element = this as Element;

    var subs = _elementSubscriptions[element];
    if (subs == null) {
      subs = {};
      _elementSubscriptions[element] = subs;
    }

    if (!subs.containsKey(provider)) {
      final unsubscribe = container.listen<T>(provider, (prev, next) {
        if (element.mounted) {
          element.markNeedsBuild();
        }
      });
      subs[provider] = unsubscribe;
    }

    return container.get(provider);
  }

  /// One-shot read, no subscription, no rebuild on change.
  T get<T>(Provider<T> provider) {
    return ProviderScope.containerOf(this).get(provider);
  }
}
