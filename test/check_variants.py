"""Thinking-effort variants: generated per wire/package dialect from reasoning
capabilities (and by default for configured chat models), passed through when a
config defines them explicitly, listed on /api/model, and applied to the
provider request when a session selects one."""
import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,json,http.client as h
bodies=[]
class Handler(hs.BaseHTTPRequestHandler):
 def log_message(self,*a):pass
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));bodies.append((self.path,body))
  if self.path.endswith('/messages'):frames=[dict(type='content_block_delta',index=0,delta=dict(type='text_delta',text='ok')),dict(type='message_stop')]
  else:frames=[dict(choices=[dict(delta=dict(content='ok'),finish_reason='stop')])]
  self.send_response(200);self.end_headers()
  for f in frames:self.wfile.write(b'data: '+json.dumps(f).encode()+b'\n\n')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
reasoning=dict(supported=True,effort=['low','medium','high'])
models={
 'chatmodel':dict(package='chat-completions',capabilities=dict(reasoning=reasoning)),
 'deepseek-chat':dict(package='openai-compatible'),
 'claude-opus-4-5':dict(package='messages',capabilities=dict(reasoning=dict(supported=True,toggle=True,effort=['low','medium','high'],budget=dict(min=1024))),limit=dict(output=64000)),
 'explicit':dict(package='chat-completions',variants=[dict(id='deep',body=dict(reasoning_effort='deep'))]),
 'plain':dict(package='chat-completions',capabilities=dict(reasoning=dict(supported=False)))}
cfg=dict(providers=dict(fixture=dict(settings=dict(baseURL='http://127.0.0.1:%d/v1'%server.server_port,apiKey='demo'),models=models)))
def run_turn(mid,variant=None):
 bodies.clear()
 body=dict(model=dict(providerID='fixture',id=mid))
 if variant:body['model']['variant']=variant
 sid=req('session',body)[1]['data']['id']
 c=h.HTTPConnection('127.0.0.1',port,timeout=8);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
 assert req('session/'+sid+'/prompt',dict(text='probe'))[0]==200
 for _ in range(200):
  line=r.readline()
  if b'session.step.ended' in line:break
  if b'session.step.failed' in line:raise ValueError(line)
 c.close();return bodies[-1][1]
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT=json.dumps(cfg),'))
 try:
  line=p.stderr.readline()
  while line and not line.startswith(b'Listening'):line=p.stderr.readline()
  listed={m['id']:m for m in req('model')[1]['data'] if m['providerID']=='fixture'}
  ids=lambda mid:[v['id'] for v in listed[mid].get('variants',[])]
  assert ids('chatmodel')==['low','medium','high'],listed['chatmodel'].get('variants')
  assert ids('deepseek-chat')==['low','medium','high'],listed['deepseek-chat'].get('variants')
  assert ids('claude-opus-4-5')==['none','low','medium','high'],listed['claude-opus-4-5'].get('variants')
  low=[v for v in listed['claude-opus-4-5']['variants'] if v['id']=='low'][0]
  assert low['settings']['effort']=='low' and low['settings']['thinking']['budgetTokens']==16000,low
  assert ids('explicit')==['deep'] and listed['explicit']['variants'][0]['body']['reasoning_effort']=='deep'
  assert ids('plain')==[],listed['plain'].get('variants')
  assert listed['plain']['cost']==[],listed['plain'].get('cost')
  print('1 variants generated per dialect (chat efforts, messages toggle+effort with budget), explicit passthrough, unsupported empty')
  body=run_turn('chatmodel')
  assert 'reasoning_effort' not in body,body
  body=run_turn('chatmodel','high')
  assert body.get('reasoning_effort')=='high',body
  print('2 selected variant applied as reasoning_effort; unselected sends nothing')
  body=run_turn('explicit','deep')
  assert body.get('reasoning_effort')=='deep',body
  body=run_turn('claude-opus-4-5','low')
  assert body.get('effort')=='low' and body.get('thinking',{}).get('budget_tokens')==16000 and body.get('max_tokens',0)>=17024,body
  print('3 explicit body overlay merges; messages effort + thinking budget applied with max_tokens raised')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
