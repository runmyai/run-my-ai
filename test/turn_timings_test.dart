// The engine's timing counters of a reply that uses tools: one engine request per assistant message, each
// starting its counters again at zero. The reply's ReplyDone carries the totals of all of them.
// Run: flutter test test/turn_timings_test.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:runmyai/backend/backend.dart' show ReplyDone;
import 'package:runmyai/engine/engine_process.dart' show EngineFailure;
import 'package:runmyai/harness/harness_chat_client.dart';
import 'package:runmyai/harness/harness_process.dart';

import 'system_paths.dart';

Future<Process> _sh(String script, {Map<String, String>? environment}) =>
    startSh(['-c', script], environment: environment);

// Answers every command by id; the prompt gets a started disposition and then runs [__AFTER__] (its event lines).
const _promptReplyScript = r'''
printf '%s\n' '{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{}}'
while read -r line; do
  id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
  case "$line" in
    *'"type":"prompt"'*)
      printf '{"id":"%s","type":"response","command":"prompt","success":true,"data":{"disposition":"started"}}\n' "$id"
      __AFTER__
      ;;
    *) printf '{"id":"%s","type":"response","command":"x","success":true,"data":{}}\n' "$id" ;;
  esac
done
''';

void main() {
  test('a reply over two engine requests carries the summed decode and prompt counters', () async {
    final tmp = await Directory.systemTemp.createTemp('runmyai-turn-timings-');
    addTearDown(() => tmp.deleteSync(recursive: true));
    // Request 1: 10 then 20 decode tokens (prompt 100 tokens). Request 2 starts again at 5, then 15 (prompt 40).
    const after =
        r"""printf '%s\n' '{"type":"engine_timings_partial","timings":{"predicted_n":10,"predicted_ms":1000,"prompt_n":100,"prompt_ms":500}}' '{"type":"engine_timings_partial","timings":{"predicted_n":20,"predicted_ms":2000,"prompt_n":100,"prompt_ms":500}}' '{"type":"engine_timings_partial","timings":{"predicted_n":5,"predicted_ms":500,"prompt_n":40,"prompt_ms":200}}' '{"type":"engine_timings","timings":{"predicted_n":15,"predicted_ms":1500,"prompt_n":40,"prompt_ms":200}}' '{"type":"agent_end","messages":[{"role":"assistant","stopReason":"stop","content":[{"type":"text","text":"Hello"}]}]}' '{"type":"agent_settled"}'""";
    final script = _promptReplyScript.replaceAll('__AFTER__', after);
    final manager = HarnessManager(
      bundleCli: 'unused-cli.js',
      nodePath: 'node',
      agentDir: '${tmp.path}/agent',
      homeDir: '${tmp.path}/home',
      restartDelay: const Duration(seconds: 30),
      starter: (exe, args, {environment, workingDirectory}) =>
          _sh(script, environment: environment),
    );
    final client = HarnessChatClient(manager);
    addTearDown(() async {
      await client.dispose();
      await manager.stop();
      await manager.dispose();
    });
    await manager.start();
    final events = <Object>[];
    final done = Completer<void>();
    client
        .sendPrompt(message: 'hi')
        .listen(
          events.add,
          onError: (Object e) => events.add(e),
          onDone: done.complete,
        );
    await done.future.timeout(const Duration(seconds: 5));

    expect(events.whereType<EngineFailure>(), isEmpty);
    final reply = events.whereType<ReplyDone>().single;
    expect(reply.timings['predicted_n'], 35);
    expect(reply.timings['predicted_ms'], 3500);
    expect(reply.timings['prompt_n'], 140);
    expect(reply.timings['prompt_ms'], 700);
  }, timeout: const Timeout(Duration(seconds: 30)));
}
