import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json
bodies=[]
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])));bodies.append(data)
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=dict(content='ok'))])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  line=p.stderr.readline()
  while b'Listening' not in line: line=p.stderr.readline()
  sid=req('session',{'directory':root})[1]['data']['id'];base='session/'+sid
  while len(req('plugin')[1]['data'])<4: pass
  req(base+'/prompt',dict(text='first question'))
  req('experimental/'+base+'/wait',dict(test=True))
  req(base+'/prompt',dict(text='second question'))
  req('experimental/'+base+'/wait',dict(test=True))
  print('requests',len(bodies))
  b=bodies[-1]
  ms=b['messages']
  print('message count',len(ms))
  for i,m in enumerate(ms):
      c=m.get('content')
      if isinstance(c,str): c=c[:120].replace('\n','\\n')
      print(' ',i,m.get('role'),repr(c)[:160], 'tools' if m.get('tool_calls') else '')
  print('=== system ===')
  sysmsg=[m for m in ms if m.get('role')=='system']
  for s in sysmsg: print(repr(s.get('content'))[:1500])
  print('tools',len(b.get('tools',[])),[t['function']['name'] for t in b.get('tools',[])])
 finally:
  p.terminate();server.shutdown()
