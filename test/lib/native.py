"""Streams every provider protocol against one local fixture server."""
import os
TESTDIR=globals().get('TESTDIR') or os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  b=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  assert self.headers.get('Authorization')=='Bearer demo' or self.headers.get('x-api-key')=='demo' or self.headers.get('x-goog-api-key')=='demo'
  if self.path.endswith('/responses'): frames=[dict(type='response.output_text.delta',delta='ok'),dict(type='response.completed')]
  elif self.path.endswith('/messages'):frames=[dict(type='content_block_delta',delta=dict(type='text_delta',text='ok')),dict(type='message_stop')]
  elif self.path.endswith('/interactions'):frames=[dict(event_type='step.delta',delta=dict(type='text',text='ok')),dict(event_type='interaction.completed')]
  elif ':streamGenerateContent' in self.path:frames=[dict(candidates=[dict(content=dict(parts=[dict(text='ok')]),finishReason='STOP')])]
  else:frames=[dict(choices=[dict(delta=dict(content='ok'),finish_reason='stop')])]
  self.send_response(200);self.end_headers()
  for frame in frames:self.wfile.write(b'data: '+json.dumps(frame).encode()+b'\n\n')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 modes=['chat-completions','responses','messages','generate-content','interactions']
 config={'model':'fixture/responses','providers':{'fixture':{'settings':{'baseURL':'http://127.0.0.1:%d/v1'%server.server_port,'apiKey':'{env:DEMO_KEY}'},'models':{m:{'package':m} for m in modes}}}}
 os.makedirs(root+'/.config/opencode');open(root+'/.config/opencode/opencode.jsonc','w').write('// fixture\n'+json.dumps(config))
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,PATH="/nonexistent",OPENCODE_DISABLE_FREE_MODELS="1",DEMO_KEY="demo",'))
 try:
  print(p.stderr.readline());assert len(req('model')[1]['data'])==5
  for m in modes:
   sid=req('session',{'model':{'providerID':'fixture','id':m}})[1]['data']['id'];path='session/'+sid
   c=h.HTTPConnection('127.0.0.1',port,timeout=6);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline();assert req(path+'/prompt',{'text':'probe'})[0]==200
   for i in range(40):
    line=r.readline()
    if b'session.step.ended' in line:break
    if b'session.step.failed' in line:raise ValueError(line)
   assert req(path+'/message')[1]['data'][-1]['text']=='ok';print(m,'ok');r.close();c.close()
 finally:p.terminate();print(p.communicate()[1][:250]);server.shutdown()
