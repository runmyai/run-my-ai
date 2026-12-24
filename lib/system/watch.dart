/// Something that tells its listeners when it changed. The engine side uses these instead of the window kit's
/// notifiers, so the same code also runs in the command-line program, which has no window kit.
abstract interface class Changes {
  void addListener(void Function() listener);
  void removeListener(void Function() listener);
}

/// [Changes] with a value to read.
abstract interface class Watchable<T> implements Changes {
  T get value;
}

/// [Changes] that its owner fires by hand.
class Signal implements Changes {
  final _listeners = <void Function()>[];

  @override
  void addListener(void Function() listener) => _listeners.add(listener);

  @override
  void removeListener(void Function() listener) => _listeners.remove(listener);

  /// Tells every listener; one added or removed meanwhile does not change who is told this time.
  void notify() {
    for (final listener in List.of(_listeners)) {
      listener();
    }
  }
}

/// A value that tells its listeners when it is set to a different one.
class Watch<T> extends Signal implements Watchable<T> {
  Watch(this._value);

  T _value;

  @override
  T get value => _value;

  set value(T value) {
    if (value == _value) return;
    _value = value;
    notify();
  }
}
