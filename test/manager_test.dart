import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:manager/manager.dart';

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

  group('StateProvider', () {
    test('set writes without re-running the creation body', () {
      final container = ProviderContainer();
      var builds = 0;
      final s = provider.state((ref) {
        builds++;
        return 0;
      });
      expect(container(s), 0);
      container.set(s, 5);
      expect(container(s), 5);
      expect(builds, 1);
      container.dispose();
    });

    test('mutate does a read-modify-write and returns the new value', () {
      final container = ProviderContainer();
      final s = provider.state((ref) => 1);
      container(s); // build it first
      final next = container.mutate(s, (current) => current + 1);
      expect(next, 2);
      expect(container(s), 2);
      container.dispose();
    });

    test('set notifies watchers only when the value differs', () {
      final container = ProviderContainer();
      final s = provider.state((ref) => 0);
      var notified = 0;
      container.listen(s, (prev, next) => notified++);
      container(s);
      container.set(s, 0); // same value
      expect(notified, 0);
      container.set(s, 1);
      expect(notified, 1);
      container.dispose();
    });

    test('invalidate resets a StateProvider to its initial value', () {
      final container = ProviderContainer();
      final s = provider.state((ref) => 10);
      container(s);
      container.set(s, 20);
      expect(container(s), 20);
      container.invalidate(s);
      expect(container(s), 10);
      container.dispose();
    });
  });

  group('reactivity', () {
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
      final p = provider.future((ref) async => 42);
      expect(container(p), isA<AsyncLoading<int>>());
      expect(await container.future(p), 42);
      expect(container(p), const AsyncData(42));
      container.dispose();
    });

    test('error state carries previous value', () async {
      final container = ProviderContainer();
      var fail = false;
      final p = provider.future((ref) async {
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
      final p = provider.future((ref) async => value);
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
      final p = provider.future(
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
      final p = provider.future((ref) async => ++fetches);
      await container.future(p);
      container.invalidate(p);
      expect(fetches, 1); // nothing refetched yet
      container(p); // read triggers refetch
      expect(fetches, 2);
      container.dispose();
    });

    test('ref.future awaits and tracks async dependencies', () async {
      final container = ProviderContainer();
      final user = provider.future((ref) async => 'ada');
      final greeting = provider.future((ref) async {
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

    test('stateFamily gives one writable cell per argument', () {
      final container = ProviderContainer();
      final f = provider.stateFamily((ref, int id) => id * 100);
      expect(container(f(1)), 100);
      container.set(f(1), 999);
      expect(container(f(1)), 999);
      expect(container(f(2)), 200); // untouched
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

  group('Flutter integration', () {
    testWidgets('ProviderConsumer rebuilds when a watched value changes', (
      tester,
    ) async {
      final counter = provider.state((ref) => 0);
      await tester.pumpWidget(
        MaterialApp(
          home: ProviderScope(
            child: ProviderConsumer(
              builder: (context) => Text('${context(counter)}'),
            ),
          ),
        ),
      );

      expect(find.text('0'), findsOneWidget);

      final element = tester.element(find.byType(ProviderConsumer));
      (element as BuildContext).mutate<int>(counter, (c) => c + 1);
      await tester.pump();

      expect(find.text('1'), findsOneWidget);
    });

    testWidgets('unread providers are unsubscribed on the next build', (
      tester,
    ) async {
      final a = provider.state((ref) => 'a');
      final b = provider.state((ref) => 'b');
      var readA = true;

      late StateSetter setState;
      await tester.pumpWidget(
        MaterialApp(
          home: ProviderScope(
            child: StatefulBuilder(
              builder: (context, setter) {
                setState = setter;
                return ProviderConsumer(
                  builder: (context) => Text(context(readA ? a : b)),
                );
              },
            ),
          ),
        ),
      );

      expect(find.text('a'), findsOneWidget);

      setState(() => readA = false);
      await tester.pump();
      expect(find.text('b'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.byType(ProviderConsumer)),
      );

      // a is no longer watched: mutating it must not trigger a rebuild.
      var rebuilds = 0;
      container.listen(a, (prev, next) => rebuilds++);
      container.set(a, 'a2');
      await tester.pump();
      expect(rebuilds, 1); // the raw listener still fires...
      expect(find.text('b'), findsOneWidget); // ...but the widget didn't rebuild
    });

    testWidgets('ConsumerStatefulWidget exposes ref and rebuilds on watch', (
      tester,
    ) async {
      final counter = provider.state((ref) => 0);
      await tester.pumpWidget(
        MaterialApp(
          home: ProviderScope(
            child: _CounterView(counter: counter),
          ),
        ),
      );

      expect(find.text('0'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.add));
      await tester.pump();
      expect(find.text('1'), findsOneWidget);
    });
  });
}

class _CounterView extends ConsumerStatefulWidget {
  final StateProvider<int> counter;

  const _CounterView({required this.counter});

  @override
  ConsumerState<_CounterView> createState() => _CounterViewState();
}

class _CounterViewState extends ConsumerState<_CounterView> {
  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        Text('${ref(widget.counter)}'),
        IconButton(
          icon: const Icon(Icons.add),
          onPressed: () => ref.mutate<int>(widget.counter, (c) => c + 1),
        ),
      ],
    );
  }
}
