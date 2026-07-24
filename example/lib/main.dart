import 'package:flutter/material.dart';
import 'package:manager/manager.dart';

void main() {
  providerContainer.observer = LoggingObserver();
  runApp(const MyApp());
}

final countProvider = controllerProvider((ref) => CountController());

class CountController extends Controller with ChangeNotifier {
  int _count = 0;

  int get count => _count;

  void increment() {
    _count++;
    notifyListeners();
  }

  @override
  void init() {
    print('HELLO FROM COUNT CONTROLLER');
  }
}

class LoggingObserver extends ProviderObserver {
  LoggingObserver() {
    on<ProviderCreated>((event) {
      print('ProviderCreated: ${event.type}');
    });
    on<ControllerProviderInitialized>((event) {
      print('ControllerProviderInitialized');
    });
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData(colorScheme: .fromSeed(seedColor: Colors.deepPurple)),
      home: MyHomePage(listenable: use(countProvider)),
    );
  }
}

class MyHomePage extends AnimatedWidget {
  @override
  final CountController listenable;
  const MyHomePage({super.key, required this.listenable}) : super(listenable: listenable);

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        title: Text('counter: manager/di'),
      ),
      body: Center(
        child: Column(
          mainAxisAlignment: .center,
          children: [
            const Text('You have pushed the button this many times:'),
            Text('${listenable.count}', style: Theme.of(context).textTheme.headlineMedium),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: listenable.increment,
        tooltip: 'Increment',
        child: const Icon(Icons.add),
      ),
    );
  }
}
