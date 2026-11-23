import 'package:flutter_test/flutter_test.dart';

/// A suite runs in its own isolate. Explicit close removes its registration.
/// The root tearDown is declared before testMain so file tearDowns run first.
final _pending = <Future<void> Function()>{};

void registerFixtureClose(Future<void> Function() close) => _pending.add(close);

void unregisterFixtureClose(Future<void> Function() close) =>
    _pending.remove(close);

void closeRemainingFixtures() {
  // Give each remaining close its own test-framework callback. They run in
  // reverse acquisition order and one exception cannot skip the next close.
  for (final close in _pending) {
    addTearDown(close);
  }
  _pending.clear();
}
