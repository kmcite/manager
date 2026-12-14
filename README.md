# Manager

Reactive dependency injection for Flutter, with `AsyncValue` caching for
futures and streams built in.

One concept — a `provider` — covers your entire object graph:

```dart
final api     = provider((ref) => Api());                        // inert singleton
final filter  = provider.state((ref) => Filter.today());          // reactive value
final me      = provider.future((ref) => ref(api).me());          // async, AsyncValue<T>
final ticks   = provider.stream((ref) => ref(api).events());       // live, AsyncValue<T>
final post    = provider.asyncFamily((ref, int id) =>
                    ref(api).post(id));                           // per-argument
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
- **One reactive primitive**: `StateProvider`, written through `ref.set` /
  `ref.mutate`. Nothing else notifies on its own — a plain `provider` is
  inert and only re-runs when invalidated or when a dependency changes.
- **Async built in**: `provider.future` / `provider.stream` give you an
  `AsyncValue<T>` with `loading / data / error` states, stale-while-revalidate
  by default, and errors that keep serving the last good value.
- **Families**: `provider.family`, `.stateFamily`, `.asyncFamily`,
  `.streamFamily` — one cached instance per argument, no separate query
  package.
- **Sync and async, same API**: `context(p)` gives you the value; for async
  providers it gives an `AsyncValue<T>`.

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
final filterValue = context(filterProvider);   // watch: rebuilds on change
final api         = context.get(apiProvider);   // read once, no rebuilds

// In other providers
final repo = provider((ref) => Repo(ref(api)));     // watch dependency
final peek = provider((ref) => ref.get(other));     // untracked read

// In tests — no widgets needed
final container = ProviderContainer();
expect(container(filterProvider), Filter.today());
```

`context(p)` subscribes the widget exactly once (idempotent per build) and
rebuilds it whenever the provider's value changes.

---

## Reactivity

`Provider` is inert: its creation body runs once and never notifies on its
own. `StateProvider` is the only thing that notifies without re-creating:

```dart
final counter = provider.state((ref) => 0);

context.set(counter, 5);                 // replace the value
context.mutate(counter, (n) => n + 1);   // read-modify-write

final count = context(counter);          // watches, rebuilds on every set/mutate
```

Invalidating a `StateProvider` re-runs its creation body and resets it to
its initial value; invalidating a plain `Provider` just re-creates it if
something is watching (see [Invalidation](#invalidation)).

---

## Async values

```dart
final quoteProvider = provider.future(
  (ref) => ref(apiProvider).fetchQuote(),
  staleWhileRevalidate: true,        // default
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

- **Stale-while-revalidate** (default): an invalidated or refreshed value
  keeps being served as `AsyncData(value, isRefreshing: true)` while the
  refetch runs — the UI never flashes a spinner over data it already has.
  Set `staleWhileRevalidate: false` to get `AsyncLoading(previous: ...)`
  instead.
- **Errors keep data**: `AsyncError` carries the last good value in
  `valueOrNull`, so a failed refresh doesn't blank your screen.

`provider.stream` works the same way, but re-fetches by subscribing to a
`Stream<T>`; every emission becomes `AsyncData`, and the subscription is
cancelled on re-creation and on dispose.

Awaiting instead of watching:

```dart
// Inside another provider
final profile = provider.future((ref) async {
  final user = await ref.future(userProvider);
  return ref(api).profileOf(user.id);
});

// In a callback
final user = await context.future(userProvider);
```

`ref.future` / `context.future` watch the provider's *build identity*, not
its value — they resolve once per creation, not on every `loading -> data`
transition.

---

## Families (parameterized providers)

One definition, one cached instance per argument. Arguments are compared
with `==`, so records make great compound keys.

```dart
final postProvider = provider.asyncFamily(
  (ref, int id) => ref(api).fetchPost(id),
);

final post = context(postProvider(42));    // AsyncValue<Post> for id 42
```

The same pattern applies to `provider.family` (plain), `provider.stateFamily`
(reactive), and `provider.streamFamily` (live).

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
  Fix: break the loop with ref.get (untracked read) or a callback
  instead of ref(...) inside the creation body.
```

---

## Architecture

Manager encourages a simple layered graph — dependencies flow downward:

```
Widget ──watch──▶ Controller (StateProvider)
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
| `provider((ref) => T)` | lazy singleton, inert |
| `provider.state((ref) => T)` | reactive value, written via `ref.set`/`ref.mutate` |
| `provider.future((ref) => Future<T>)` | one-shot async, `AsyncValue<T>` |
| `provider.stream((ref) => Stream<T>)` | live async, `AsyncValue<T>` |
| `provider.family((ref, A) => T)` | instance per argument |
| `provider.stateFamily((ref, A) => T)` | reactive instance per argument |
| `provider.asyncFamily((ref, A) => Future<T>)` | cache entry per argument |
| `provider.streamFamily((ref, A) => Stream<T>)` | subscription per argument |
| `context(p)` / `ref(p)` | watch |
| `context.get(p)` / `ref.get(p)` | read once |
| `context.future(p)` / `ref.future(p)` | await async data |
| `context.set(p, v)` / `ref.set(p, v)` | write a `StateProvider` |
| `context.mutate(p, fn)` / `ref.mutate(p, fn)` | read-modify-write a `StateProvider` |
| `context.invalidate(p)` | expire (provider or family) |
| `context.refresh(p)` | re-create now |
| `container.evict(p)` | dispose & forget |
| `ref.onDispose(cb)` | cleanup hook |
| `ref.listen(p, cb)` / `context.listen(p, cb)` | manual subscription |
</content>
</invoke>
