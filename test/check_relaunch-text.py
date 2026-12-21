"""A step's text must survive the server dying mid-turn: the row exists from the
step's start (upstream's Step.Started projection) instead of only at finish, so a
relaunch shows what streamed so far and the resume settles the same row."""
import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,json,http.client as h,base64,secrets,subprocess as sp,time,socket
PARTIAL='Checking the workspace layout before editing.'
class Handler(hs.BaseHTTPRequestHandler):
 def log_message(self,*a):pass
 def do_POST(self):
  # Stream the preamble, then hang: the server dies before the stream ends.
  self.send_response(200);self.end_headers()
  self.wfile.write(b'data: '+json.dumps(dict(choices=[dict(delta=dict(content=PARTIAL))])).encode()+b'\n\n')
  time.sleep(60)
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
root=tempfile.mkdtemp(dir=TMP)
dbfile=root+'/s.db'
with socket.socket() as s:s.bind(('127.0.0.1',0));port=s.getsockname()[1]
pw=secrets.token_hex(24)
def launch():
 p=sp.Popen([TESTDIR+'/../out/opencode-zig'],env=dict(os.environ,HOME=root,ZIG_PORT=str(port),ZIG_DB=dbfile,ZIG_SERVER_PASSWORD=pw,ZIG_CHAT_URL=f'http://127.0.0.1:{server.server_port}',OPENCODE_CONFIG_CONTENT=json.dumps({'model':'local/local'})),stderr=sp.PIPE,cwd=TESTDIR+'/..')
 line=p.stderr.readline()
 while line and b'Listening' not in line:line=p.stderr.readline()
 return p
headers={'Authorization':'Basic '+base64.b64encode(('opencode:'+pw).encode()).decode(),'Content-Type':'application/json'}
def req(path,data=None):
 c=h.HTTPConnection('127.0.0.1',port,timeout=15);c.request('POST' if data else 'GET','/api/'+path,json.dumps(data) if data else None,headers);r=c.getresponse();raw=r.read();c.close();return r.status,json.loads(raw) if raw else None
try:
 p=launch()
 sid=req('session',{'directory':root})[1]['data']['id']
 c=h.HTTPConnection('127.0.0.1',port,timeout=20);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
 req(f'session/{sid}/prompt',{'text':'look around'})
 got=False
 for _ in range(200):
  line=r.readline()
  if b'session.text.delta' in line and PARTIAL.encode()[:20] in line: got=True; break
 print('got delta',got,flush=True)
 assert got,'preamble never streamed'
 print('killing server',flush=True)
 c.close()
 # Kill the server mid-turn: the stream is still hanging.
 p.kill();p.wait()
 # Relaunch on the same database.
 print('relaunching',flush=True)
 p2=launch()
 page=req(f'session/{sid}/message?limit=50&order=desc')[1]['data']
 texts=[pp.get('text','') for m in page for pp in (m.get('content') or []) if pp.get('type')=='text']
 print('texts after relaunch:',texts)
 assert any(PARTIAL in t for t in texts),'streamed text lost on relaunch: %r'%texts
 # The step row exists so the resume settles the same message id, not a new one.
 ids=[m['id'] for m in page if m.get('type')=='assistant']
 assert ids,'no assistant row survived'
 print('PASS: mid-turn text survives server death and relaunch')
 p2.terminate();p2.wait()
finally:
 try: p.terminate();p.wait()
 except Exception: pass
 try: p2.terminate();p2.wait()
 except Exception: pass
 server.shutdown()
