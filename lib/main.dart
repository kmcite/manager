import 'dart:developer';
import 'dart:math' show Random;

import 'package:flutter/material.dart';
import 'package:manager/manager.dart';

void main() {
  runApp(
    ProviderScope(
      observer: LoggingObserver(),
      child: const ManagerApp(),
    ),
  );
}

// =============================================================================
// PROVIDERS — the whole app graph, four flavors, one API
// =============================================================================

// 1. Plain singleton (DI only, nothing reactive).
final apiProvider = provider((ref) => FakeApi());

// 2. Reactive controller — any Listenable auto-wires, no wrapper types.
final counterProvider = provider((ref) => CounterController(ref(apiProvider)));

// 3. Async + cache: TTL 10s, stale-while-revalidate on by default.
final quoteProvider = provider.async(
  (ref) => ref(apiProvider).fetchQuote(),
  ttl: const Duration(seconds: 10),
  name: 'quote',
);

// 4. Async family: one cache entry per argument.
final userProvider = provider.asyncFamily(
  (ref, int id) => ref(apiProvider).fetchUser(id),
  ttl: const Duration(minutes: 1),
  name: 'user',
);

// =============================================================================
// SERVICES & CONTROLLERS
// =============================================================================

final class FakeApi {
  final _random = Random();

  static const _quotes = [
    'Simplicity is the ultimate sophistication.',
    'Make it work, make it right, make it fast.',
    'Talk is cheap. Show me the code.',
    'Deleted code is debugged code.',
  ];

  Future<String> fetchQuote() async {
    await Future<void>.delayed(const Duration(milliseconds: 800));
    return _quotes[_random.nextInt(_quotes.length)];
  }

  Future<String> fetchUser(int id) async {
    await Future<void>.delayed(const Duration(milliseconds: 500));
    return 'User #$id';
  }
}

final class CounterController extends ChangeNotifier {
  final FakeApi api;
  int count = 0;

  CounterController(this.api);

  void increment() {
    count++;
    notifyListeners();
  }
}

// =============================================================================
// UI
// =============================================================================

class ManagerApp extends StatelessWidget {
  const ManagerApp({super.key});

  @override
  Widget build(BuildContext context) {
    final counter = context(counterProvider); // reactive controller
    final quote = context(quoteProvider); // AsyncValue<String>
    final user = context(userProvider(counter.count % 3)); // family

    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        appBar: AppBar(title: const Text('manager — DI + cache demo')),
        body: Center(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                'Count: ${counter.count}',
                style: const TextStyle(fontSize: 28),
              ),
              const SizedBox(height: 24),
              quote.when(
                data: (text) => Column(
                  children: [
                    Text(text, textAlign: TextAlign.center),
                    if (quote.isRefreshing)
                      const Padding(
                        padding: EdgeInsets.only(top: 8),
                        child: SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                      ),
                  ],
                ),
                loading: () => const CircularProgressIndicator(),
                error: (e, _) => Text('Oops: $e'),
              ),
              const SizedBox(height: 24),
              Text(user.valueOrNull ?? 'loading user...'),
              const SizedBox(height: 24),
              TextButton(
                onPressed: () => context.invalidate(quoteProvider),
                child: const Text('Refresh quote'),
              ),
            ],
          ),
        ),
        floatingActionButton: FloatingActionButton(
          onPressed: () => context.get(counterProvider).increment(),
          child: const Icon(Icons.add),
        ),
      ),
    );
  }
}

// =============================================================================
// OBSERVER
// =============================================================================

class LoggingObserver extends ProviderObserver {
  @override
  void didCreateProvider(ProviderBase<dynamic> provider, Object? value) {
    log('[create] $provider -> $value');
  }

  @override
  void didUpdateProvider(
    ProviderBase<dynamic> provider,
    Object? previousValue,
    Object? newValue,
  ) {
    log('[update] $provider -> $newValue');
  }

  @override
  void didDisposeProvider(ProviderBase<dynamic> provider) {
    log('[dispose] $provider');
  }
}
