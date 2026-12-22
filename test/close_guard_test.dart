import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/ui/close_guard.dart';

void main() {
  group('closeQuestion', () {
    test('running background jobs are asked about first', () {
      expect(
        closeQuestion(replying: true, benchmarking: true, hosting: true, runningJobs: 3),
        '3 background tasks are still running',
      );
      expect(
        closeQuestion(replying: false, benchmarking: false, runningJobs: 1),
        '1 background task is still running',
      );
    });

    test('without jobs the old questions keep their order', () {
      expect(closeQuestion(replying: true, benchmarking: true), 'A benchmark is still running. Close anyway?');
      expect(closeQuestion(replying: true, benchmarking: false), 'A reply is still running. Close anyway?');
      expect(closeQuestion(replying: false, benchmarking: false), isNull);
    });
  });

  group('closeInBackground', () {
    test('hides the window first, then runs every clean-up step in turn, then ends', () async {
      final done = <String>[];
      await closeInBackground(
        hide: () async => done.add('hide'),
        steps: [
          () async => done.add('chats'),
          () async {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            done.add('downloads');
          },
          () async => done.add('hosting'),
        ],
        end: () async => done.add('end'),
      );
      expect(done, ['hide', 'chats', 'downloads', 'hosting', 'end']);
    });

    test('a step that fails or hangs past the limit does not stop the others or the end', () async {
      final done = <String>[];
      final never = Completer<void>();
      await closeInBackground(
        hide: () async => done.add('hide'),
        steps: [() async => throw StateError('broken'), () => never.future, () async => done.add('hosting')],
        end: () async => done.add('end'),
        limit: const Duration(milliseconds: 20),
      );
      expect(done, ['hide', 'hosting', 'end']);
    });

    test('the window is hidden before any clean-up step has finished', () async {
      final step = Completer<void>();
      var hidden = false;
      var ended = false;
      final closing = closeInBackground(
        hide: () async => hidden = true,
        steps: [() => step.future],
        end: () async => ended = true,
      );
      await Future<void>.delayed(Duration.zero);
      expect(hidden, isTrue);
      expect(ended, isFalse);
      step.complete();
      await closing;
      expect(ended, isTrue);
    });
  });
}
