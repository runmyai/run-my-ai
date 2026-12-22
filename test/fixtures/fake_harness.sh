echo fake-stderr-marker >&2
# (Ubuntu's sh would turn the \n inside a line into a line break)
echo() { printf '%s\n' "$*"; }
while IFS= read -r line; do
  printf '%s\n' "$line" >> "$FAKE_LOG"
  id=$(printf '%s' "$line" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p' | head -n 1)
  resp() { printf '{"id":"%s","type":"response","command":"%s","success":true%s}\n' "$id" "$1" "$2"; }
  case "$line" in
    *harness-boot*)
      printf '{"id":"harness-boot","type":"response","command":"get_state","success":true,"data":{"sessionId":"sess-1","thinkingLevel":"off","isStreaming":false,"isCompacting":false,"steeringMode":"one-at-a-time","followUpMode":"one-at-a-time","messageCount":0,"pendingMessageCount":0}}\n' ;;
    *'"type":"get_state"'*)
      resp get_state ',"data":{"sessionId":"sess-1","thinkingLevel":"off","isStreaming":false,"isCompacting":false,"steeringMode":"one-at-a-time","followUpMode":"one-at-a-time","messageCount":2,"pendingMessageCount":0}' ;;
    *'"type":"open_session"'*)
      case "$line" in
        *badpath*) printf '{"id":"%s","type":"response","command":"open_session","success":false,"error":"no such file"}\n' "$id" ;;
        *) resp open_session ',"data":{"cancelled":false,"sessionId":"sess-1","repaired":{"droppedLines":2,"synthesizedHeader":false}}' ;;
      esac ;;
    *'"type":"new_session"'*)
      resp new_session ',"data":{"cancelled":false}' ;;
    *'"type":"set_chat_meta"'*|*'"type":"get_chat_meta"'*)
      resp set_chat_meta ',"data":{"chat":{"title":"A chat","createdAt":"2026-01-01T10:00:00.000Z","updatedAt":"2026-01-02T10:00:00.000Z","kind":"code","pin":3,"archivedAt":null,"sort":1.5,"modelFileId":"model-y","contextLength":64000}}' ;;
    *'"type":"resume"'*)
      resp resume ',"data":{"disposition":"started"}'
      echo '{"type":"agent_start"}'
      echo '{"type":"message_start","message":{"role":"assistant","content":[]}}'
      echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"more work. "}}'
      echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"more work. "}],"stopReason":"toolUse"}}'
      echo '{"type":"message_start","userText":"mouse and keyboard","message":{"role":"user","content":[{"type":"text","text":"a note with it"}]}}'
      echo '{"type":"message_start","message":{"role":"assistant","content":[]}}'
      echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Got it"}}'
      echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Got it"}],"stopReason":"stop"}}'
      echo '{"type":"agent_end","messages":[{"role":"assistant","content":[{"type":"text","text":"Got it"}],"stopReason":"stop"}]}'
      echo '{"type":"agent_settled"}' ;;
    *'"type":"rewind"'*)
      resp rewind ',"data":{"leafId":"m1"}' ;;
    *'"type":"set_engine"'*)
      resp set_engine ',"data":{"conversationId":"conv-1","models":["standin-model"]}' ;;
    *'"type":"steer"'*)
      resp steer ',"data":{"disposition":"queued"}' ;;
    *'"type":"follow_up"'*)
      resp follow_up ',"data":{"disposition":"queued"}' ;;
    *'"type":"set_model"'*)
      resp set_model ',"data":{"id":"standin-model","provider":"tokenwing"}' ;;
    *'"type":"set_steering_mode"'*)
      resp set_steering_mode '' ;;
    *'"type":"set_follow_up_mode"'*)
      resp set_follow_up_mode '' ;;
    *'"type":"abort"'*)
      resp abort '' ;;
    *'"type":"clear_queue"'*)
      resp clear_queue ',"data":{"steering":[],"followUp":[]}' ;;
    *'"type":"prompt"'*|*'"type":"retry"'*)
      cmd=$(printf '%s' "$line" | sed -n 's/.*"type":"\([^"]*\)".*/\1/p' | head -n 1)
      case "$line" in
        *boom*)
          printf '{"id":"%s","type":"response","command":"%s","success":false,"error":"engine exploded"}\n' "$id" "$cmd" ;;
        *)
          if [ "$cmd" = "prompt" ]; then
            resp prompt ',"data":{"disposition":"started"}'
          else
            resp "$cmd" ''
          fi
          slow=0
          case "$line" in *slowturn*) slow=1 ;; esac
          case "$line" in
            *steerturn*)
              # The captured real-harness order for a mid-reply steer (cut at a sentence end):
              # assistant aborted, user steering, a second assistant, one agent_end.
              echo '{"type":"agent_start"}'
              echo '{"type":"message_start","message":{"role":"user","content":[{"type":"text","text":"steerturn"}]}}'
              echo '{"type":"message_end","message":{"role":"user","content":[{"type":"text","text":"steerturn"}]}}'
              echo '{"type":"message_start","message":{"role":"assistant","content":[]}}'
              echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Hello. "}}'
              echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"Hello. "}],"stopReason":"aborted"}}'
              echo '{"type":"turn_end","message":{"role":"assistant"},"toolResults":[]}'
              echo '{"type":"message_start","message":{"role":"user","content":[{"type":"text","text":"The user sent a new message while you were working: please also add a line."}]}}'
              echo '{"type":"message_end","message":{"role":"user","content":[{"type":"text","text":"The user sent a new message while you were working: please also add a line."}]}}'
              echo '{"type":"message_start","message":{"role":"assistant","content":[]}}'
              echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"and more"}}'
              echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"and more"}],"stopReason":"stop"}}'
              echo '{"type":"turn_end","message":{"role":"assistant"},"toolResults":[]}'
              echo '{"type":"agent_end","messages":[{"role":"user","content":"steerturn"},{"role":"assistant","content":[{"type":"text","text":"Hello. "}],"stopReason":"aborted"},{"role":"user","content":"The user sent a new message while you were working: please also add a line."},{"role":"assistant","content":[{"type":"text","text":"and more"}],"stopReason":"stop"}]}'
              echo '{"type":"agent_settled"}'
              continue ;;
            *toolturn*)
              echo '{"type":"agent_start"}'
              echo '{"type":"message_start","message":{"role":"user","content":[{"type":"text","text":"toolturn"}]}}'
              echo '{"type":"message_end","message":{"role":"user","content":[{"type":"text","text":"toolturn"}]}}'
              echo '{"type":"message_start","message":{"role":"assistant","content":[]}}'
              echo '{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","delta":"plan "}}'
              echo '{"type":"tool_execution_start","toolCallId":"c1","toolName":"read","toolLabel":"Read","args":{"path":"notes.txt"}}'
              echo '{"type":"tool_execution_end","toolCallId":"c1","toolName":"read","toolLabel":"Read","result":{"content":[{"type":"text","text":"file body"}],"details":{}},"isError":false,"durationMs":120}'
              echo '{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","delta":"now run "}}'
              echo '{"type":"tool_execution_start","toolCallId":"c2","toolName":"bash","toolLabel":"Run","args":{"command":"echo hi"}}'
              echo '{"type":"tool_execution_update","toolCallId":"c2","toolName":"bash","toolLabel":"Run","args":{"command":"echo hi"},"partialResult":{"output":"h"}}'
              echo '{"type":"tool_execution_update","toolCallId":"c2","toolName":"bash","toolLabel":"Run","args":{"command":"echo hi"},"partialResult":{"output":"hi\n"}}'
              echo '{"type":"tool_execution_end","toolCallId":"c2","toolName":"bash","toolLabel":"Run","result":{"content":[{"type":"text","text":"hi\n"}],"details":{"exitCode":1}},"isError":true,"durationMs":50}'
              echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"done"}}'
              echo '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"done"}],"stopReason":"stop"}}'
              echo '{"type":"turn_end","message":{"role":"assistant"},"toolResults":[]}'
              echo '{"type":"agent_end","messages":[{"role":"user","content":"toolturn"},{"role":"assistant","content":[{"type":"text","text":"done"}],"stopReason":"stop"}]}'
              echo '{"type":"agent_settled"}'
              continue ;;
          esac
          echo '{"type":"agent_start"}'
          echo '{"type":"message_start","message":{"role":"assistant","content":[]}}'
          echo '{"type":"auto_retry_start","sessionId":"sess-1","attempt":1,"maxAttempts":3,"delayMs":0,"errorMessage":"no answer"}'
          echo '{"type":"auto_retry_end","sessionId":"sess-1","success":true,"attempt":1}'
          echo '{"type":"engine_progress","provider":"tokenwing","model":"standin-model","sessionId":"sess-1","processed":5,"total":10,"cache":2,"timeMs":40}'
          echo '{"type":"message_update","assistantMessageEvent":{"type":"thinking_delta","delta":"think "}}'
          echo '{"type":"engine_timings_partial","provider":"tokenwing","model":"standin-model","sessionId":"sess-1","timings":{"predicted_n":2,"predicted_ms":100,"predicted_per_second":20}}'
          if [ "$slow" = "1" ]; then
            echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Hello "}}'
            sleep 0.15
            echo '{"type":"engine_timings_partial","provider":"tokenwing","model":"standin-model","sessionId":"sess-1","timings":{"predicted_n":4,"predicted_ms":200,"predicted_per_second":20}}'
            sleep 0.35
          fi
          case "$line" in
            *failturn*)
              echo '{"type":"agent_end","messages":[{"role":"user","content":"failturn"},{"role":"assistant","content":[],"stopReason":"error","errorMessage":"engine died"}]}'
              echo '{"type":"agent_settled"}' ;;
            *toolongturn*)
              echo '{"type":"agent_end","messages":[{"role":"user","content":"toolongturn"},{"role":"assistant","content":[],"stopReason":"error","errorMessage":"400: request (70000 tokens) exceeds the available context size (65536 tokens), try increasing it"}]}'
              echo '{"type":"agent_settled"}' ;;
            *)
              echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"Hello "}}'
              echo '{"type":"engine_timings_partial","provider":"tokenwing","model":"standin-model","sessionId":"sess-1","timings":{"predicted_n":5,"predicted_ms":250,"predicted_per_second":20}}'
              echo '{"type":"message_update","assistantMessageEvent":{"type":"text_delta","delta":"world"}}'
              echo '{"type":"engine_timings","provider":"tokenwing","model":"standin-model","sessionId":"sess-1","timings":{"predicted_n":6,"predicted_ms":300,"predicted_per_second":20,"prompt_n":10}}'
              echo '{"type":"agent_end","messages":[{"role":"user","content":"hi"},{"role":"assistant","content":[{"type":"text","text":"Hello world"}],"stopReason":"stop"}]}'
              echo '{"type":"agent_settled"}' ;;
          esac ;;
      esac ;;
    *)
      resp unknown '' ;;
  esac
done
