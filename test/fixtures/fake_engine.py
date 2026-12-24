import json, http.server, socketserver, sys, time
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self,*a): pass
    def _json(self, obj, code=200):
        b=json.dumps(obj).encode(); self.send_response(code); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if self.path.startswith('/v1/models'): self._json({"object":"list","data":[{"id":"fake-model","object":"model","meta":{"n_ctx":8192}}]})
        elif self.path.startswith('/props'): self._json({"default_generation_settings":{"n_ctx":8192},"modalities":{"vision":False}})
        else: self._json({}, 404)
    def do_DELETE(self): self._json({})
    def do_POST(self):
        n=int(self.headers.get('Content-Length','0')); body=json.loads(self.rfile.read(n) or b'{}')
        open("requests.jsonl","a").write(json.dumps({"path":self.path,"body":body,"hdr":dict(self.headers)})+"\n")
        if self.path.startswith('/tokenize'): self._json({"tokens":[1]*max(1,len(json.dumps(body))//4)}); return
        users=[m for m in body.get('messages',[]) if m.get('role')=='user']
        last=json.dumps(users[-1:])
        if 'fail now' in last: self._json({"error":{"code":500,"message":"fake engine failure","type":"server_error"}},500); return
        self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.end_headers()
        def ev(d): self.wfile.write(b'data: '+json.dumps(d).encode()+b'\n\n'); self.wfile.flush()
        # Scripted tool call: a user text "runbash: <command>" (before any tool
        # result exists) answers with a bash tool call (wait_seconds 1).
        utext=[]
        for m in body.get('messages',[]):
            if m.get('role')!='user': continue
            c=m.get('content')
            if isinstance(c,str): utext.append(c)
            elif isinstance(c,list): utext.append(''.join(p.get('text','') for p in c if isinstance(p,dict)))
        has_tool=any(m.get('role')=='tool' for m in body.get('messages',[]))
        joined='\n'.join(utext)
        if 'runbash:' in joined and not has_tool:
            cmd=joined.split('runbash:',1)[1].strip().split('\n')[0]
            args=json.dumps({"command":cmd,"wait_seconds":1})
            ev({"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"bash","arguments":args}}]},"finish_reason":None}]})
            ev({"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]})
            self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush(); return
        slow = 'slow' in last
        try:
            if (body.get('chat_template_kwargs') or {}).get('enable_thinking'):
                for p in ["Let me", " think."]: ev({"choices":[{"index":0,"delta":{"reasoning_content":p},"finish_reason":None}]}); time.sleep(0.05)
            pieces=(["Hello"," from"," the"," fake"," engine. "] if 'spaced' in last else ["Hello"," from"," the"," fake"," engine."])*(12 if slow else 1)
            for i,piece in enumerate(pieces):
                ev({"choices":[{"index":0,"delta":{"content":piece},"finish_reason":None}],"timings":{"predicted_n":i+1,"predicted_ms":10*(i+1)}}); time.sleep(0.3 if slow else 0.03)
            ev({"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"timings":{"predicted_n":len(pieces),"predicted_ms":50,"prompt_n":3,"prompt_ms":5}})
            self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError): pass
socketserver.ThreadingTCPServer.allow_reuse_address=True
socketserver.ThreadingTCPServer(('127.0.0.1',int(sys.argv[1])),H).serve_forever()
