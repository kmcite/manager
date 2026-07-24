import 'dart:developer' show log;

import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/material.dart';

sealed class ProviderEvents {}

class ProviderCreated<T> extends ProviderEvents {
  Type get type => T;
}

class ProviderRead extends ProviderEvents {}

class ProviderInvalidated extends ProviderEvents {}

class ProviderCyclicDependencyDetected extends ProviderEvents {}

class ControllerProviderInitialized extends ProviderEvents {}

class ProviderDisposed extends ProviderEvents {}

typedef ProviderEventHandler<E extends ProviderEvents> = void Function(E event);

/// implement [ProviderObserver] to observe provider events
/// and add [on<E>(handler)] to register event handlers for your inteneded event types
abstract class ProviderObserver {
  final handlers = <Type, List<ProviderEventHandler>>{};

  void on<E extends ProviderEvents>(ProviderEventHandler<E> handler) {
    handlers.putIfAbsent(E, () => []).add((e) => handler(e as E));
  }

  void call<E extends ProviderEvents>(E event) {
    final eventHandlers = handlers[event];
    if (eventHandlers != null) {
      for (final handler in eventHandlers) {
        handler(event);
      }
    }
  }
}

/// ===============================================================
/// 🌍 GLOBAL CONTAINER
/// ===============================================================

final ProviderContainer providerContainer = ProviderContainer();

final class ProviderContainer {
  ProviderObserver? observer;
  final Map<Provider<Object>, Object> _instances = {};

  late final ServiceRef service = _ServiceRef(this);
  late final RepositoryRef repository = _RepositoryRef(this);
  late final ControllerRef controller = _ControllerRef(this);

  T resolve<T extends Object>(Provider<T> provider) {
    final existing = _instances[provider as Provider<Object>];

    if (existing != null) {
      if (kDebugMode) {
        log('🟢 -> READING', name: '$T');
        observer?.call(ProviderRead());
      }
      return existing as T;
    }

    if (kDebugMode) {
      log('🟢 -> CREATED', name: '$T');
      observer?.call(ProviderCreated());
    }

    final created = provider._create(this);

    if (created is Controller) {
      created.init();
      observer?.call(ControllerProviderInitialized());
    }

    _instances[provider] = created;
    return created;
  }

  void dispose() {
    for (final instance in _instances.values) {
      switch (instance) {
        case Controller():
          observer?.call(ProviderDisposed());
          instance.dispose();
      }
    }
    _instances.clear();
  }
}

/// ===============================================================
/// 📦 PROVIDERS
/// ===============================================================

sealed class Provider<T extends Object> {
  const Provider();

  T _create(ProviderContainer container);
}

final class ServiceProvider<T extends Service> extends Provider<T> {
  const ServiceProvider(this._factory);

  final T Function() _factory;

  @override
  T _create(ProviderContainer _) => _factory();
}

final class RepositoryProvider<T extends Repository> extends Provider<T> {
  const RepositoryProvider(this._factory);

  final T Function(ServiceRef ref) _factory;

  @override
  T _create(ProviderContainer container) => _factory(container.service);
}

final class ControllerProvider<T extends Controller> extends Provider<T> {
  const ControllerProvider(this._factory);

  final T Function(RepositoryRef ref) _factory;

  @override
  T _create(ProviderContainer container) => _factory(container.repository);
}

/// ===============================================================
/// 🏭 FACTORIES
/// ===============================================================

ServiceProvider<T> serviceProvider<T extends Service>(
  T Function() create,
) => ServiceProvider(create);

RepositoryProvider<T> repositoryProvider<T extends Repository>(
  T Function(ServiceRef ref) create,
) => RepositoryProvider(create);
ControllerProvider<T> controllerProvider<T extends Controller>(
  T Function(RepositoryRef ref) create,
) => ControllerProvider(create);

/// ===============================================================
/// 🔗 REFERENCES
/// ===============================================================

abstract interface class ServiceRef {
  T call<T extends Service>(ServiceProvider<T> provider);
}

abstract interface class RepositoryRef {
  T call<T extends Repository>(RepositoryProvider<T> provider);
}

abstract interface class ControllerRef {
  T call<T extends Controller>(ControllerProvider<T> provider);
}

final class _ServiceRef implements ServiceRef {
  const _ServiceRef(this._container);

  final ProviderContainer _container;

  @override
  T call<T extends Service>(ServiceProvider<T> provider) => _container.resolve(provider);
}

final class _RepositoryRef implements RepositoryRef {
  const _RepositoryRef(this._container);

  final ProviderContainer _container;

  @override
  T call<T extends Repository>(RepositoryProvider<T> provider) => _container.resolve(provider);
}

final class _ControllerRef implements ControllerRef {
  const _ControllerRef(this._container);

  final ProviderContainer _container;

  @override
  T call<T extends Controller>(ControllerProvider<T> provider) => _container.resolve(provider);
}

/// ===============================================================
/// 🏗️ ARCHITECTURE
/// ===============================================================

abstract class Service {
  const Service();
}

abstract class Repository {
  const Repository();
}

abstract class Controller {
  const Controller();

  /// Called immediately after the controller is created.
  void init() {}

  /// Called when the container is disposed.
  void dispose() {}
}

/// ===============================================================
/// 🧩 WIDGET EXTENSION
/// ===============================================================

extension WidgetUse on Widget {
  T use<T extends Controller>(ControllerProvider<T> provider) =>
      providerContainer.controller(provider);
}
