import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,tempfile,threading,time,json,os
class Console(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  d=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if self.path.endswith('/code'): out=dict(device_code='private-code',user_code='123',verification_uri_complete='https://example.org/test',expires_in=60,interval=1)
  elif self.path.endswith('/token'):
   if d['grant_type']=='refresh_token':assert d['refresh_token']=='first';out=dict(access_token='renewed',refresh_token='second',expires_in=3600)
   else:out=dict(access_token='temporary',refresh_token='first',expires_in=20)
  else:
   assert self.headers['Authorization']=='Bearer renewed';out=dict(choices=[dict(message=dict(content='ok'))])
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(out).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Console);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 url='http://127.0.0.1:%d'%server.server_port
 config=dict(model='opencode/demo',providers=dict(opencode=dict(settings=dict(baseURL=url),models=dict(demo={}))))
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CONSOLE_URL=url,OPENCODE_DISABLE_MODELS_FETCH="1",OPENCODE_CONFIG_CONTENT=json.dumps(config),'))
 try:
  print(p.stderr.readline());base='integration/opencode/connect/oauth';status,body=req(base,dict(methodID='device'));assert status==200,body;attempt=base+'/'+body['data']['attemptID'];assert 'private-code' not in str(body);assert req(attempt)[1]['data']['status']=='pending';time.sleep(1.1);print('authorization',req(attempt));print('credentials',req('credential')[0]);assert 'temporary' not in json.dumps(req('credential'));sid=req('session',dict(title='OAuth'))[1]['data']['id'];c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline();assert req('session/'+sid+'/prompt',dict(text='probe'))[0]==200
  for i in range(30):
   line=r.readline()
   if b'session.step.ended' in line:break
  assert req('session/'+sid+'/message')[1]['data'][-1]['text']=='ok';print('refresh and inference passed')
 finally:p.terminate();print(p.communicate()[1][:160]);server.shutdown()
