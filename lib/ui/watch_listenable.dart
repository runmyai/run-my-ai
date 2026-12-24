import 'package:flutter/foundation.dart';

import '../system/watch.dart';

/// [watch] as the window kit's ValueListenable, for its builders; the same one each time for the same [watch].
ValueListenable<T> listenableOf<T>(Watchable<T> watch) =>
    (_adapters[watch] ??= _Adapter<T>(watch)) as ValueListenable<T>;

final _adapters = Expando<Object>();

class _Adapter<T> implements ValueListenable<T> {
  _Adapter(this._watch);

  final Watchable<T> _watch;

  @override
  T get value => _watch.value;

  @override
  void addListener(VoidCallback listener) => _watch.addListener(listener);

  @override
  void removeListener(VoidCallback listener) => _watch.removeListener(listener);
}
