import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:manager/manager.dart';

class Counter extends ChangeNotifier {
  int count = 0;

  void increment() {
    count++;
    notifyListeners();
  }
}

void main() {
  group('sync providers', () {
    test('lazy singleton: same instance on every read', () {
      final container = ProviderContainer();
      final p = provider((ref) => Object());
      expect(container(p), same(container(p)));
      container.dispose();
    });

    test('constructor injection through ref', () {
      final container = ProviderContainer();
      final a = provider((ref) => 'A');
      final b = provider((ref) => '${ref(a)}B');
      expect(container(b), 'AB');
      container.dispose();
    });

    test('refresh re-creates and notifies dependents', () {
      final container = ProviderContainer();
      var builds = 0;
      final a = provider((ref) => ++builds);
      final b = provider((ref) => ref(a) * 10);
      expect(container(b), 10);
      container.refresh(a);
      expect(container(b), 20);
      container.dispose();
    });

    test('ref.get does not create a dependency', () {
      final container = ProviderContainer();
      var builds = 0;
      final a = provider((ref) => 1);
      final b = provider((ref) {
        builds++;
        return ref.get(a);
      });
      container(b);
      container.refresh(a);
      expect(builds, 1); // b not rebuilt
      container.dispose();
    });

    test('circular dependency throws with path', () {
      final container = ProviderContainer();
      late final Provider<int> a;
      late final Provider<int> b;
      a = provider((ref) => ref(b), name: 'a');
      b = provider((ref) => ref(a), name: 'b');
      expect(
        () => container(a),
        throwsA(isA<CircularDependencyException>()),
      );
      container.dispose();
    });
  });

  group('reactivity', () {
    test('Listenable auto-wires: notifyListeners reaches listeners', () {
      final container = ProviderContainer();
      final p = provider((ref) => Counter());
      var notified = 0;
      container.listen(p, (prev, next) => notified++);
      container(p).increment();
      expect(notified, 1);
      expect(container(p).count, 1);
      container.dispose();
    });

    test('ChangeNotifier is disposed with the container', () {
      final container = ProviderContainer();
      final p = provider((ref) => Counter());
      final counter = container(p);
      container.dispose();
      expect(counter.increment, throwsFlutterError); // used after dispose
    });

    test('onDispose runs before re-creation', () {
      final container = ProviderContainer();
      var disposed = 0;
      final p = provider((ref) {
        ref.onDispose(() => disposed++);
        return Object();
      });
      container(p);
      container.refresh(p);
      expect(disposed, 1);
      container.dispose();
      expect(disposed, 2);
    });
  });

  group('async providers', () {
    test('loading then data', () async {
      final container = ProviderContainer();
      final p = provider.async((ref) async => 42);
      expect(container(p), isA<AsyncLoading<int>>());
      expect(await container.future(p), 42);
      expect(container(p), const AsyncData(42));
      container.dispose();
    });

    test('error state carries previous value', () async {
      final container = ProviderContainer();
      var fail = false;
      final p = provider.async((ref) async {
        if (fail) throw StateError('boom');
        return 1;
      });
      await container.future(p);
      fail = true;
      container.refresh(p);
      await expectLater(container.future(p), throwsStateError);
      final state = container(p);
      expect(state, isA<AsyncError<int>>());
      expect(state.valueOrNull, 1); // previous data kept
      container.dispose();
    });

    test('stale-while-revalidate on invalidate', () async {
      final container = ProviderContainer();
      var value = 1;
      final p = provider.async((ref) async => value);
      container.listen(p, (prev, next) {}); // watched
      await container.future(p);
      value = 2;
      container.invalidate(p);
      final stale = container(p);
      expect(stale, const AsyncData(1, isRefreshing: true));
      await container.future(p);
      expect(container(p), const AsyncData(2));
      container.dispose();
    });

    test('swr disabled -> AsyncLoading with previous', () async {
      final container = ProviderContainer();
      final p = provider.async(
        (ref) async => 7,
        staleWhileRevalidate: false,
      );
      container.listen(p, (prev, next) {});
      await container.future(p);
      container.invalidate(p);
      final state = container(p);
      expect(state, isA<AsyncLoading<int>>());
      expect(state.valueOrNull, 7);
      expect(state.isRefreshing, isTrue);
      container.dispose();
    });

    test('unwatched invalidate refetches lazily on next read', () async {
      final container = ProviderContainer();
      var fetches = 0;
      final p = provider.async((ref) async => ++fetches);
      await container.future(p);
      container.invalidate(p);
      expect(fetches, 1); // nothing refetched yet
      container(p); // read triggers refetch
      expect(fetches, 2);
      container.dispose();
    });

    test('ttl expires an unwatched provider lazily', () async {
      final container = ProviderContainer();
      var fetches = 0;
      final p = provider.async(
        (ref) async => ++fetches,
        ttl: const Duration(milliseconds: 20),
      );
      await container.future(p);
      expect(fetches, 1);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      container(p);
      expect(fetches, 2);
      container.dispose();
    });

    test('ttl refreshes a watched provider automatically', () async {
      final container = ProviderContainer();
      var fetches = 0;
      final p = provider.async(
        (ref) async => ++fetches,
        ttl: const Duration(milliseconds: 20),
      );
      container.listen(p, (prev, next) {});
      await container.future(p);
      await Future<void>.delayed(const Duration(milliseconds: 60));
      expect(fetches, greaterThan(1));
      container.dispose();
    });

    test('ref.future awaits and tracks async dependencies', () async {
      final container = ProviderContainer();
      final user = provider.async((ref) async => 'ada');
      final greeting = provider.async((ref) async {
        final name = await ref.future(user);
        return 'hello $name';
      });
      expect(await container.future(greeting), 'hello ada');
      container.dispose();
    });
  });

  group('families', () {
    test('one instance per argument', () {
      final container = ProviderContainer();
      final f = provider.family((ref, int id) => 'item $id');
      expect(f(1), same(f(1)));
      expect(f(1), isNot(same(f(2))));
      expect(container(f(2)), 'item 2');
      container.dispose();
    });

    test('async family caches per argument', () async {
      final container = ProviderContainer();
      var fetches = 0;
      final f = provider.asyncFamily((ref, int id) async {
        fetches++;
        return id * 10;
      });
      expect(await container.future(f(1)), 10);
      expect(await container.future(f(2)), 20);
      expect(await container.future(f(1)), 10); // cached
      expect(fetches, 2);
      container.dispose();
    });

    test('invalidate(family) expires every built instance', () async {
      final container = ProviderContainer();
      var fetches = 0;
      final f = provider.asyncFamily((ref, int id) async => ++fetches);
      await container.future(f(1));
      await container.future(f(2));
      container.invalidate(f);
      container(f(1));
      container(f(2));
      expect(fetches, 4);
      container.dispose();
    });

    test('evict(family) disposes and forgets', () {
      final container = ProviderContainer();
      var disposed = 0;
      final f = provider.family((ref, int id) {
        ref.onDispose(() => disposed++);
        return id;
      });
      container(f(1));
      container(f(2));
      container.evict(f);
      expect(disposed, 2);
      container.dispose();
    });
  });

  group('AsyncValue', () {
    test('when is exhaustive', () {
      expect(
        const AsyncData<int>(1).when(
          data: (v) => 'd$v',
          error: (e, s) => 'e',
          loading: () => 'l',
        ),
        'd1',
      );
      expect(
        const AsyncLoading<int>().when(
          data: (v) => 'd',
          error: (e, s) => 'e',
          loading: () => 'l',
        ),
        'l',
      );
    });

    test('requireValue throws while loading, rethrows errors', () {
      expect(() => const AsyncLoading<int>().requireValue, throwsStateError);
      expect(
        () => AsyncError<int>(StateError('x'), StackTrace.current)
            .requireValue,
        throwsStateError,
      );
      expect(const AsyncData(3).requireValue, 3);
    });
  });
}
