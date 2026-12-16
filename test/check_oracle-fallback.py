"""The decisions-governor oracle must behave like the installed plugin: its
decisions_ask tool takes the plugin's input and answers in its shape, a failing
decision model hands over to the next fallback, an exhausted or timed out chain
drops to the text model, repeated questions cost nothing, and the per-session
budget and a permanent refusal are hard stops.

The oracle keeps process-wide state (current mode, position in the chain,
disabled flag, cache), so each scenario runs in a process of its own."""
import os,sys,subprocess
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
SCENARIOS=['chain','timeout','text-only','no-text-model','text-refused','two-providers','invalid']
if len(sys.argv)<2:
 failed=[]
 for name in SCENARIOS:
  r=subprocess.run([sys.executable,__file__,name],capture_output=True,text=True)
  for line in r.stdout.splitlines():
   if line.strip():print('  '+line)
  if r.returncode:failed.append(name);print('  FAILED %s: %s'%(name,(r.stderr.strip().splitlines() or ['?'])[-1][:300]))
 print('oracle fallback: %d of %d scenarios passed'%(len(SCENARIOS)-len(failed),len(SCENARIOS)))
 raise SystemExit(1 if failed else 0)

scenario=sys.argv[1]
import http.server as hs,threading,tempfile,json,time
Q=[dict(name='needed',kind='predicate',instructions='Needed?'),dict(name='pick',kind='choice',instructions='Which?',choices=['a','b','c']),dict(name='size',kind='score',instructions='How large?',levels=['low','mid','high'])]
ask=lambda evidence,questions:dict(evidence=evidence,questions=questions)
# What the model asks on each turn: the full decisions_ask arguments.
plans=[ask('e1',Q),ask('e2',Q),ask('e2',Q),ask('e4',Q[:1]),ask('e5',Q[:1])]
# What the fixture does for a decision model or the text model, by the API key
# the request carried: answer (the default), fail with 500, hang past the
# timeout, or refuse the text model with 401.
behaviour={};hits=[];turns=[]
class Handler(hs.BaseHTTPRequestHandler):
 def log_message(self,*a):pass
 def reply(self,status,body):
  try:self.send_response(status);self.end_headers();self.wfile.write(body)
  except OSError:pass
 def do_POST(self):
  d=json.loads(self.rfile.read(int(self.headers['Content-Length'])));m=d['model']
  key=next((k for k in ('first','second') if any(k in v for v in self.headers.values())),'demo')
  decision=self.path.endswith('systemone');hits.append((key,m,'decision' if decision else 'chat'))
  if decision:
   assert 'evidence' not in d,d
   # A list is consumed call by call; its last action then repeats.
   action=behaviour.get((key,m),'answer')
   if isinstance(action,list):action=action.pop(0) if len(action)>1 else action[0]
   if action=='fail':return self.reply(500,b'{"message":"boom"}')
   if action=='refuse':return self.reply(401,b'{"message":"bad key"}')
   if action=='hang':time.sleep(0.4);return self.reply(200,b'{}')
   return self.reply(200,b'{"answers":{"needed":{"type":"noul","noul":0.25},"pick":{"type":"choice","choice":"b","probabilities":{"c":0.1,"a":0.6,"b":0.3},"confidence":0.6},"size":{"type":"score","score":2,"probabilities":{"1":0.2,"2":0.8},"confidence":0.8}}}')
  if m=='texter':
   if behaviour.get((key,m))==401:return self.reply(401,b'{"message":"bad key"}')
   prompt=d['messages'][-1]['content'];names=[q['name'] for q in plans[len(turns)-1]['questions']]
   asked='pick' in names
   assert 'name="needed"' in prompt and ('name="pick"' in prompt)==asked and ('"a", "b", "c"' in prompt)==asked,prompt
   return self.reply(200,json.dumps(dict(choices=[dict(message=dict(content='Sure, here it is:\n```json\n{"needed": 1.4, "pick": "b", "size": 2}\n```'))])).encode())
  assert m=='small',m
  if d['messages'][-1]['role']=='user':
   arguments=plans[len(turns)];turns.append(1)
   msg=dict(tool_calls=[dict(id='c1',type='function',function=dict(name='decisions_ask',arguments=json.dumps(arguments)))])
  else:msg=dict(content='ok')
  self.reply(200,json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
url='http://127.0.0.1:%d/v1'%server.server_port
chat=dict(package='chat-completions');decision=dict(type='decision')
oracle=dict(kind='auto',fallbacks=[dict(providerID='fixture',id='judge2'),dict(providerID='fixture',id='judge')],textModel=dict(providerID='fixture',id='texter'),timeoutMs=8000,maxCallsPerSession=3,cacheSize=8)
options=dict(decisionModel=dict(providerID='fixture',id='judge'),oracle=oracle,governor=dict(enabled=False),router=dict(enabled=False))
providers={'fixture':dict(settings=dict(baseURL=url,apiKey='demo'),models={'small':chat,'texter':chat,'judge':decision,'judge2':decision})}
behaviour.update({('demo','judge'):'fail'})
if scenario=='chain':behaviour.update({('demo','judge2'):['answer','refuse']})
if scenario=='timeout':behaviour.update({('demo','judge'):'hang'});oracle['timeoutMs']=100
if scenario=='text-only':oracle['kind']='text'
if scenario=='no-text-model':del oracle['textModel'];behaviour.update({('demo','judge2'):'fail'})
if scenario=='text-refused':behaviour.update({('demo','judge2'):'fail',('demo','texter'):401})
if scenario=='two-providers':
 providers={'one':dict(settings=dict(baseURL=url,apiKey='first'),models={'small':chat,'judge':decision}),'two':dict(settings=dict(baseURL=url,apiKey='second'),models={'judge':decision,'texter':chat})}
 options.update(decisionModel=dict(providerID='one',id='judge'),oracle=dict(oracle,fallbacks=[dict(providerID='two',id='judge'),dict(providerID='one',id='judge')],textModel=dict(providerID='two',id='texter')))
 behaviour.update({('first','judge'):'fail'})
if scenario=='invalid':
 plans=[dict(evidence='   ',questions=Q),dict(evidence='e'),dict(evidence='e',questions=[]),dict(evidence='e',questions=[dict(name='x',kind='predicate')]),dict(evidence='e',questions=[dict(name='pick',kind='choice',instructions='Which?')]),dict(evidence='e',questions=[dict(name='size',kind='score',instructions='How large?',levels=[])]),dict(evidence='e',questions=[dict(name='x',kind='vibe',instructions='?')])]
cfg=dict(model='one/small' if scenario=='two-providers' else 'fixture/small',permissions=[dict(action='decisions_ask',resource='*',effect='allow')],plugins=[dict(package='./decisions-governor',options=options)],providers=providers)
count={'chain':5,'no-text-model':2,'text-refused':2,'invalid':len(plans)}.get(scenario,1)
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT=json.dumps(cfg),'))
 try:
  assert b'Listening' in p.stderr.readline()
  while len(req('plugin')[1]['data'])<3:pass
  sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid
  for n in range(count):
   assert req(base+'/prompt',dict(text='turn %d'%n))[0]==200;assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
  rows=[m for m in req(base+'/message?limit=500&order=asc')[1]['data'] if m['type']=='assistant']
 finally:
  p.terminate();server.shutdown()
log=p.communicate()[1].decode()
def answer(n):
 c=[p for m in rows[n*2:n*2+2] for p in m.get('content',[]) if p.get('type')=='tool'][0]['state']['content']
 c=c if isinstance(c,str) else ''.join(x.get('text','') for x in c)
 return json.loads(c) if c.lstrip().startswith('{') else c
got=[answer(n) for n in range(count)]
asked=[h for h in hits if h[1]!='small']
unavailable='Decision model unavailable or timed out. Decide without it.'
from_decision=dict(answers=[dict(name='needed',type='predicate',probability=0.25),dict(name='pick',type='choice',choice='b',probabilities=[dict(value='a',probability=0.6),dict(value='b',probability=0.3),dict(value='c',probability=0.1)],confidence=0.6),dict(name='size',type='score',score=2,probabilities=[dict(value=1,label='mid',probability=0.2),dict(value=2,label='high',probability=0.8)],confidence=0.8)])
from_text=dict(answers=[dict(name='needed',type='predicate',probability=1),dict(name='pick',type='choice',choice='b',probabilities=[dict(value='a',probability=0),dict(value='b',probability=1),dict(value='c',probability=0)],confidence=1),dict(name='size',type='score',score=2,probabilities=[dict(value=0,label='low',probability=0),dict(value=1,label='mid',probability=0),dict(value=2,label='high',probability=1)],confidence=1)])
if scenario=='chain':
 assert got[0]==from_decision,got[0]
 assert got[1]==from_text,got[1]
 assert got[2]==got[1],got[2]
 assert got[3]==dict(answers=[dict(name='needed',type='predicate',probability=1)]),got[3]
 assert got[4]==unavailable,got[4]
 assert asked==[('demo','judge','decision'),('demo','judge2','decision'),('demo','judge2','decision'),('demo','texter','chat'),('demo','texter','chat')],asked
 assert 'decision model fixture/judge failed: HTTP 500' in log and 'oracle falling back to text mode via fixture/texter: no decision model left' in log,log[-800:]
 print('chain: a failed primary model gave way to the fallback, in the plugin\'s answer shape')
 print('chain: the exhausted chain fell back to the text model; fenced JSON parsed, 1.4 clamped to 1')
 print('chain: the repeated question came from the cache and the fifth was stopped by the budget of 3')
if scenario=='timeout':
 assert got[0]==from_text,got[0]
 assert asked==[('demo','judge','decision'),('demo','texter','chat')],asked
 assert 'decision model fixture/judge timed out' in log and 'via fixture/texter: timeout' in log,log[-800:]
 print('timeout: a model that hung past timeoutMs=%d went straight to the text model' % oracle['timeoutMs'])
if scenario=='text-only':
 assert got[0]==from_text and asked==[('demo','texter','chat')],(got[0],asked)
 print('text-only: kind=text asks the text model and no decision model')
if scenario=='no-text-model':
 assert got==[unavailable]*2,got
 assert asked==[('demo','judge','decision'),('demo','judge2','decision')],asked
 assert 'oracle disabled: no decision model left (no oracle.textModel configured)' in log,log[-800:]
 print('no-text-model: every decision model failing with no text model disables the oracle after two attempts')
if scenario=='text-refused':
 assert got==[unavailable]*2,got
 assert asked==[('demo','judge','decision'),('demo','judge2','decision'),('demo','texter','chat')],asked
 assert 'text oracle failed: HTTP 401' in log,log[-800:]
 print('text-refused: a 401 from the text model disables the oracle for the rest of the process')
if scenario=='two-providers':
 assert got[0]==from_decision,got[0]
 assert asked==[('first','judge','decision'),('second','judge','decision')],asked
 print('two-providers: the same model id on another provider is a separate fallback')
if scenario=='invalid':
 assert got==['`evidence` must be a non-empty string.','`questions` must be a non-empty array.','`questions` must be a non-empty array.','Each question needs `name` and `instructions` strings.','Choice question "pick" needs a non-empty `choices` array.','Score question "size" needs a non-empty `levels` array.','Unknown question kind "vibe".'],got
 assert asked==[],asked
 print('invalid: %d malformed calls got the plugin\'s messages and none reached a decision model'%len(got))
