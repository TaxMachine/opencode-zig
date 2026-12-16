import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  assert data['messages'][-1]['content']=='scheduled ping'
  self.send_response(200);self.end_headers();self.wfile.write(b'{"choices":[{"message":{"content":"scheduled pong"}}]}')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];url='experimental/automation'
  c=h.HTTPConnection('127.0.0.1',port,timeout=6);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  status,res=req(url,dict(name='timer',sessionID=sid,trigger=dict(type='at',at='in 2 seconds'),action=dict(type='prompt',prompt='scheduled ping')));assert status==200,res
  path=url+'/'+res['data']['id'];assert req(path+'/pause',dict(test=True))[1]['data']['status']=='paused';assert req(path+'/resume',dict(test=True))[1]['data']['status']=='active'
  for _ in range(40):
   if b'session.step.ended' in r.readline():break
  saved=req(path)[1]['data'];assert saved['runCount']==1 and saved['lastOutcome']=='fired';print('one-shot automation',saved['status'],req('session/'+sid+'/message')[1]['data'][-1]['text'])
 finally:p.terminate();print(p.communicate()[1][:170]);server.shutdown()
