#!/usr/bin/env python3
# A stand-in for the engine program (llama-server): it writes down how it is started and what it is asked (starts.jsonl,
# requests.jsonl next to itself) and answers a few scripted words. "slow" in a message: 6 s of them; "runjob: <command>":
# the command as a background task. Its context cache folder is made and removed the way the engine does.
import json, http.server, socketserver, sys, time, os
A=sys.argv[1:]; HERE=os.path.dirname(os.path.abspath(sys.argv[0]))
if '--help' in A:
    print('--kv-store-dir DIR  --kv-card-share N  --mmproj-on-demand  --cache-disk DIR --cache-disk-gb N --moe-stream-vram-free X'); sys.exit(0)
open(HERE+'/starts.jsonl','a').write(json.dumps({"args":A,"pid":os.getpid(),"key":os.environ.get('LLAMA_API_KEY')})+"\n")
PORT=int(A[A.index('--port')+1]); KEY=os.environ.get('LLAMA_API_KEY'); CTX=int(A[A.index('-c')+1]) if '-c' in A else 65536
if '--kv-store-dir' in A:
    d=A[A.index('--kv-store-dir')+1]+f'/{os.getpid()}-0'; os.makedirs(d,exist_ok=True); open(d+'/piece','w').write('x')
    import signal,shutil
    def bye(*_): shutil.rmtree(d,ignore_errors=True); os._exit(0)
    signal.signal(signal.SIGTERM,bye)
class H(http.server.BaseHTTPRequestHandler):
    protocol_version='HTTP/1.1'
    def log_message(self,*a): pass
    def ok(self): return KEY is None or self.headers.get('Authorization')=='Bearer '+KEY
    def j(self,o,c=200):
        b=json.dumps(o).encode(); self.send_response(c); self.send_header('Content-Type','application/json'); self.send_header('Content-Length',str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        p=self.path.split('?')[0]
        if p=='/health': return self.j({"status":"ok"})
        if not self.ok(): return self.j({"error":{"message":"bad key"}},401)
        if p=='/v1/models': return self.j({"object":"list","data":[{"id":"fake-model","object":"model","meta":{"n_ctx":CTX}}]})
        if p=='/props': return self.j({"default_generation_settings":{"n_ctx":CTX}})
        self.j({},404)
    def do_DELETE(self):
        open(HERE+'/requests.jsonl','a').write(json.dumps({"delete":self.path})+"\n"); self.j({})
    def do_POST(self):
        raw=b''
        if 'chunked' in (self.headers.get('Transfer-Encoding') or ''):
            while True:
                k=int(self.rfile.readline().strip() or b'0',16)
                if k==0: self.rfile.readline(); break
                raw+=self.rfile.read(k); self.rfile.readline()
        else: raw=self.rfile.read(int(self.headers.get('Content-Length','0')))
        body=json.loads(raw or b'{}')
        if not self.ok(): return self.j({"error":{"message":"bad key"}},401)
        if self.path.startswith('/tokenize'): return self.j({"tokens":[1]*max(1,len(json.dumps(body))//4)})
        open(HERE+'/requests.jsonl','a').write(json.dumps({"path":self.path,"body":body,"t":time.time()})+"\n")
        ms=body.get('messages',[]); n=max([i for i,m in enumerate(ms) if m.get('role') in ('assistant','tool')]+[-1]); last=json.dumps([m for m in ms[n+1:] if m.get('role')=='user']); tool=bool(ms) and ms[-1].get('role')=='tool'
        self.send_response(200); self.send_header('Content-Type','text/event-stream'); self.send_header('Connection','close'); self.end_headers()
        def ev(d): self.wfile.write(b'data: '+json.dumps(d).encode()+b'\n\n'); self.wfile.flush()
        try:
            if 'runjob:' in last and not tool:
                cmd=last.split('runjob:',1)[1].split('"')[0].strip()
                ev({"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"c1","type":"function","function":{"name":"bash","arguments":json.dumps({"command":cmd,"wait_seconds":0})}}]},"finish_reason":None}]}); ev({"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]})
            else:
                slow='slow' in last
                for i in range(40 if slow else 3): ev({"choices":[{"index":0,"delta":{"content":"word "},"finish_reason":None}],"timings":{"predicted_n":i+1,"predicted_ms":10*(i+1)}}); time.sleep(0.15 if slow else 0.02)
                ev({"choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"timings":{"predicted_n":3,"predicted_ms":30,"prompt_n":3,"prompt_ms":5}})
            self.wfile.write(b'data: [DONE]\n\n'); self.wfile.flush()
        except (BrokenPipeError,ConnectionResetError): open(HERE+'/requests.jsonl','a').write(json.dumps({"left":True})+"\n")
        self.close_connection=True
socketserver.ThreadingTCPServer.allow_reuse_address=True; socketserver.ThreadingTCPServer.daemon_threads=True
socketserver.ThreadingTCPServer(('127.0.0.1',PORT),H).serve_forever()
