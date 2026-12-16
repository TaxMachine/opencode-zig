"""Catalog providers (models.dev) appear once they have a credential, each model
is routed by its recommended API or the next one this server speaks, and a model
whose URL leaves its provider's origin is not offered."""
import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,json,http.client as h
seen=[]
class Handler(hs.BaseHTTPRequestHandler):
 def log_message(self,*a):pass
 def do_POST(self):
  self.rfile.read(int(self.headers['Content-Length']));seen.append(self.path)
  keys={self.headers.get(k) for k in ('Authorization','x-api-key','x-goog-api-key')}
  if self.path.startswith('/v1/'):assert keys&{'Bearer alpha-secret','alpha-secret'},keys
  else:assert keys=={'Bearer public'},keys
  if self.path.endswith('/responses'):frames=[dict(type='response.output_text.delta',delta='ok'),dict(type='response.completed')]
  elif self.path.endswith('/messages'):frames=[dict(type='content_block_delta',delta=dict(type='text_delta',text='ok')),dict(type='message_stop')]
  elif ':streamGenerateContent' in self.path:frames=[dict(candidates=[dict(content=dict(parts=[dict(text='ok')]),finishReason='STOP')])]
  else:frames=[dict(choices=[dict(delta=dict(content='ok'),finish_reason='stop')])]
  self.send_response(200);self.end_headers()
  for frame in frames:self.wfile.write(b'data: '+json.dumps(frame).encode()+b'\n\n')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
base='http://127.0.0.1:%d'%server.server_port
def apis(**named):return {k:dict(base_url=v,sdk=dict(aisdk='@ai-sdk/x',opencodeai='@opencode/ai/providers/x')) for k,v in named.items()}
def model(recommended,**named):return dict(id='x',name=recommended,recommended_api=recommended,api=apis(**named),type='chat',cost=dict(text=dict(input=dict(price=0))))
oc='https://opencode.ai/inference/openai/v1'
free=model('responses',responses=oc)
paid=model('responses',responses=oc);paid['cost']=dict(text=dict(input=dict(price=1)))
gone=model('responses',responses=base+'/v1');gone['status']='deprecated'
catalog={
 'alpha':dict(name='Alpha',api=base+'/v1',env=['ALPHA_MISSING','ALPHA_KEY'],models={
  'kept':model('messages',messages=base+'/v1',**{'chat-completions':base+'/v1'}),
  'fallback':model('converse',converse=base+'/bedrock',responses=base+'/v1'),
  'order':model('ocr',ocr=base+'/ocr',**{'generate-content':base+'/v1','chat-completions':base+'/v1'}),
  'offorigin':model('chat-completions',**{'chat-completions':'http://127.0.0.1:1/elsewhere'}),
  'nourl':model('responses',responses=''),
  'gone':gone}),
 'beta':dict(name='Beta',api='https://beta.example/v1',env=['BETA_KEY'],models={'b1':model('chat-completions',**{'chat-completions':'https://beta.example/v1'})}),
 'opencode':dict(name='OpenCode',env=[],models=dict(free=free,paid=paid))}
with tempfile.TemporaryDirectory(dir=TMP) as root:
 open(root+'/models.json','w').write(json.dumps(catalog))
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,PATH="/nonexistent",OPENCODE_MODELS_PATH=root+"/models.json",ALPHA_KEY="alpha-secret",'))
 try:
  assert b'Listening' in p.stderr.readline()
  assert sorted(x['id'] for x in req('provider')[1]['data'])==['alpha','opencode'],req('provider')[1]['data']
  listed=sorted(m['id'] for m in req('model')[1]['data'] if m['providerID']=='alpha')
  assert listed==['fallback','kept','order'],listed
  assert sorted(m['id'] for m in req('model')[1]['data'] if m['providerID']=='opencode')==['free']
  by_id={m['id']:m for m in req('model')[1]['data']}
  zero=[dict(input=0,output=0,cache=dict(read=0,write=0))]
  assert by_id['free']['cost']==zero,by_id['free'].get('cost')
  assert by_id['kept']['cost']==zero,by_id['kept'].get('cost')
  assert by_id['free']['status']=='active' and by_id['free']['time']==dict(released=0) and by_id['free'].get('family') is None,by_id['free']
  print('1 a catalog provider appears through its own environment variable; one without a credential does not')
  print('2 offered: recommended API, a fallback, a fallback in catalog order; not offered: off-origin URL, empty URL, deprecated; public key sees free models only')
  for mid,path in (('kept','/v1/messages'),('fallback','/v1/responses'),('order',':streamGenerateContent')):
   sid=req('session',dict(model=dict(providerID='alpha',id=mid)))[1]['data']['id']
   c=h.HTTPConnection('127.0.0.1',port,timeout=6);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
   assert req('session/'+sid+'/prompt',dict(text='probe'))[0]==200
   for _ in range(40):
    line=r.readline()
    if b'session.step.ended' in line:break
    if b'session.step.failed' in line:raise ValueError(line)
   assert req('session/'+sid+'/message')[1]['data'][-1]['text']=='ok'
   assert path in seen[-1],(mid,seen[-1]);print('3 %s -> %s with the catalog key'%(mid,seen[-1]));c.close()
 finally:
  p.terminate();print(p.communicate()[1][:300]);server.shutdown()
