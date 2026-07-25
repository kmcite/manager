import 'dart:developer';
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

class ManagerApp extends StatelessWidget {
  const ManagerApp({super.key});

  @override
  Widget build(BuildContext context) {
    final counter = context(counterProvider);
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: Scaffold(
        body: Center(
          child: Text(
            'Count: ${counter.count}',
            style: const TextStyle(fontSize: 28),
          ),
        ),
        floatingActionButton: counter.loading
            ? CircularProgressIndicator()
            : FloatingActionButton(
                onPressed: () => counter.increment(),
                child: const Icon(Icons.add),
              ),
      ),
    );
  }
}

final databaseProvider = provider((ref) => Database());

final class Database {
  int value = 0;
  int get() => value;
  void set(int value) => this.value = value;
}

final counterRepositoryProvider = provider(
  (ref) => CounterRepository(ref(databaseProvider)),
);

class Live {}

class Loading extends Live {}

class Count extends Live {}

final class CounterRepository {
  final Database database;
  const CounterRepository(this.database);
  int getCounter() => database.get();
  void setCounter(int value) => database.set(value);
}

final counterProvider = provider(
  (ref) => CounterProvider(ref(counterRepositoryProvider)),
);

class CounterProvider extends ChangeNotifier {
  int count = 50;
  bool loading = false;
  final CounterRepository counterRepository;

  CounterProvider(this.counterRepository) {}

  watch<T>(Stream<T> listenTo) {}

  void increment() {
    count++;
    counterRepository.setCounter(count);
    notifyListeners(); // Safe notification without disposal!
  }
}

class LoggingObserver extends ProviderObserver {
  @override
  void didCreateProvider(Provider provider, Object? value) {
    log('[Provider][Create][${provider.type}][$value]');
  }

  @override
  void didDisposeProvider(Provider<dynamic> provider) {
    log('[P][Dispose][${provider.type}]');
  }

  @override
  void didUpdateProvider(
    Provider<dynamic> provider,
    Object? previousValue,
    Object? newValue,
  ) {
    log('[P][Update][${provider.type}] -> [$newValue]');
  }
}
