import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json
bodies=[]
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])));bodies.append(data)
  self.send_response(200);self.send_header('Content-Type','application/json');self.end_headers();self.wfile.write(b'{"content":[{"type":"text","text":"ok"}]}')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 cfg=dict(providers=dict(fixture=dict(package='@ai-sdk/anthropic',settings=dict(baseURL='http://127.0.0.1:%d'%server.server_port),models=dict(m={}))))
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT=json.dumps(cfg),'))
 try:
  line=p.stderr.readline()
  while b'Listening' not in line: line=p.stderr.readline()
  print(line);sid=req('session',{'directory':root,'model':{'providerID':'fixture','id':'m'}})[1]['data']['id'];base='session/'+sid
  while len(req('plugin')[1]['data'])<4:pass
  assert req(base+'/prompt',dict(text='hello'))[0]==200
  assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
  assert bodies,'no provider request captured'
  body=bodies[-1];print('keys',sorted(body.keys()))
  system=body.get('system');assert isinstance(system,list) and system,'system must be blocks for cache_control'
  assert system[-1].get('cache_control',{}).get('type')=='ephemeral','system breakpoint missing'
  tools=body.get('tools') or [];assert tools and tools[-1].get('cache_control',{}).get('type')=='ephemeral','tool breakpoint missing'
  last=body['messages'][-1];blocks=last.get('content') or [];assert blocks and blocks[-1].get('cache_control',{}).get('type')=='ephemeral','history tail breakpoint missing'
  print('anthropic cache breakpoints present')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
