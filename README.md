# Manager

Reactive dependency injection with built-in caching for Flutter.

One concept — a `provider` — covers your entire object graph:

```dart
final api     = provider((ref) => Api());                    // singleton
final counter = provider((ref) => CounterController());      // reactive
final user    = provider.async((ref) => ref(api).me(),
                    ttl: Duration(minutes: 5));              // cached async
final post    = provider.asyncFamily((ref, int id) =>
                    ref(api).post(id));                      // per-argument
```

No code generation. No reflection. No runtime registration. No wrapper
types. One file.

---

## Why Manager?

Most Flutter stacks glue together three packages: a DI container, a state
management layer, and a query/cache client. Manager is one small library
that does the intersection elegantly:

- **DI**: lazy singletons, constructor injection, cycle detection with a
  readable resolution path, observer hooks.
- **Reactivity without wrappers**: if a provider creates a `Listenable`
  (`ChangeNotifier`, `ValueNotifier`, your own), every `notifyListeners()`
  reaches its watchers automatically. Plain values stay plain.
- **Caching built in**: TTL expiry, stale-while-revalidate, per-argument
  families, manual `invalidate`/`refresh`/`evict` — no separate query
  package.
- **Sync and async, same API**: `context(p)` gives you the value; for async
  providers it gives an `AsyncValue<T>` with `loading / data / error`
  states that carry the previous value across refetches.

---

## Install

```yaml
dependencies:
  manager:
```

Wrap your app once:

```dart
void main() {
  runApp(ProviderScope(child: const MyApp()));
}
```

---

## Reading providers

Everything is callable — the API reads like plain function application.

```dart
// In widgets
final counter = context(counterProvider);   // watch: rebuilds on change
final api     = context.get(apiProvider);   // read once, no rebuilds

// In other providers
final repo = provider((ref) => Repo(ref(api)));     // watch dependency
final peek = provider((ref) => ref.get(other));     // untracked read

// In tests — no widgets needed
final container = ProviderContainer();
expect(container(counterProvider).count, 0);
```

`context(p)` subscribes the widget exactly once (idempotent per build) and
rebuilds it on every change — including internal `notifyListeners()` calls.

---

## Async + caching

```dart
final quoteProvider = provider.async(
  (ref) => ref(apiProvider).fetchQuote(),
  ttl: const Duration(seconds: 30),        // fresh for 30s
  staleWhileRevalidate: true,              // default
);
```

```dart
final quote = context(quoteProvider);      // AsyncValue<String>

quote.when(
  data:    (text)  => Text(text),
  loading: ()      => const CircularProgressIndicator(),
  error:   (e, st) => Text('$e'),
);
```

Cache semantics:

- **TTL**: after `ttl` the value expires. Watched providers refetch
  immediately; unwatched ones refetch lazily on next read.
- **Stale-while-revalidate** (default): an expired or invalidated value
  keeps being served as `AsyncData(value, isRefreshing: true)` while the
  refetch runs — the UI never flashes a spinner over data it already has.
  Set `staleWhileRevalidate: false` to get `AsyncLoading(previous: ...)`
  instead.
- **Errors keep data**: `AsyncError` carries the last good value in
  `valueOrNull`, so a failed refresh doesn't blank your screen.

Awaiting instead of watching:

```dart
// Inside another provider
final profile = provider.async((ref) async {
  final user = await ref.future(userProvider);
  return ref(api).profileOf(user.id);
});

// In a callback
final user = await context.future(userProvider);
```

---

## Families (parameterized providers)

One definition, one cached instance per argument. Arguments are compared
with `==`, so records make great compound keys.

```dart
final postProvider = provider.asyncFamily(
  (ref, int id) => ref(api).fetchPost(id),
  ttl: const Duration(minutes: 1),
);

final post = context(postProvider(42));    // AsyncValue<Post> for id 42
```

---

## Invalidation

```dart
context.invalidate(quoteProvider);   // expire one provider
context.invalidate(postProvider);    // expire every built family instance
context.refresh(quoteProvider);      // re-create right now, get new value

// Container-level (tests, controllers via ref.invalidate):
container.evict(postProvider);       // dispose & forget entirely
```

---

## Lifecycle

```dart
final socket = provider((ref) {
  final s = Socket.connect(ref(config).url);
  ref.onDispose(s.close);             // runs before re-creation & on dispose
  return s;
});
```

`ChangeNotifier`s created by providers are disposed automatically.

---

## Observability

```dart
class Logging extends ProviderObserver {
  @override
  void didCreateProvider(ProviderBase p, Object? value) => log('create $p');
  @override
  void didUpdateProvider(ProviderBase p, Object? prev, Object? next) =>
      log('update $p -> $next');
}

ProviderScope(observer: Logging(), child: app);
```

Circular dependencies fail fast with the full resolution path:

```
CircularDependencyException: circular dependency detected!
  Resolution path: Provider<A> -> Provider<B> -> Provider<A>
```

---

## Architecture

Manager encourages a simple layered graph — dependencies flow downward:

```
Widget ──watch──▶ Controller (Listenable)
                      │
                      ▼
                  Repository ──▶ Service
```

| Layer      | May depend on |
| ---------- | ------------- |
| Controller | Repository    |
| Repository | Service       |
| Service    | Nothing       |

---

## API at a glance

| | |
| --- | --- |
| `provider((ref) => T)` | lazy singleton, auto-reactive if `Listenable` |
| `provider.async((ref) => Future<T>)` | cached async, `AsyncValue<T>` |
| `provider.family((ref, A) => T)` | instance per argument |
| `provider.asyncFamily((ref, A) => Future<T>)` | cache entry per argument |
| `context(p)` / `ref(p)` | watch |
| `context.get(p)` / `ref.get(p)` | read once |
| `context.future(p)` / `ref.future(p)` | await async data |
| `context.invalidate(p)` | expire (provider or family) |
| `context.refresh(p)` | re-create now |
| `container.evict(p)` | dispose & forget |
| `ref.onDispose(cb)` | cleanup hook |
| `ref.listen(p, cb)` | manual subscription |
