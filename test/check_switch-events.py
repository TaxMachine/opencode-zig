"""A model or agent switch must be reported the way the desktop understands it:
the durable session.model.selected / session.agent.selected events, with the
event id and ordering a replay needs, so the composer confirms the switch
instead of re-pinning a stale pick."""
import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,json,http.client as h
seen=[]
class Handler(hs.BaseHTTPRequestHandler):
 def log_message(self,*a):pass
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));seen.append(body)
  self.send_response(200);self.end_headers()
  self.wfile.write(json.dumps(dict(choices=[dict(message=dict(content='ok'))])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
cfg=dict(providers=dict(fixture=dict(settings=dict(baseURL='http://127.0.0.1:%d/v1'%server.server_port,apiKey='demo'),
 models=dict(first=dict(package='chat-completions'),second=dict(package='chat-completions')))))
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT=json.dumps(cfg),'))
 try:
  line=p.stderr.readline()
  while line and not line.startswith(b'Listening'):line=p.stderr.readline()
  sid=req('session',dict(model=dict(providerID='fixture',id='first')))[1]['data']['id'];base='session/'+sid
  c=h.HTTPConnection('127.0.0.1',port,timeout=8);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  events=[]
  def wait_for(ty,limit=200):
   for _ in range(limit):
    line=r.readline()
    if not line.startswith(b'data: '):continue
    evt=json.loads(line[6:])
    events.append(evt)
    if evt.get('type')==ty:return evt
   raise AssertionError('never saw '+ty)
  # switch the model mid-session
  assert req(base+'/model',dict(model=dict(providerID='fixture',id='second')))[0] in (200,204)
  evt=wait_for('session.model.selected')
  d=evt['data']
  assert d['sessionID']==sid and d['model']==dict(providerID='fixture',id='second',variant=''),d
  assert evt.get('id','').startswith('evt_') and evt.get('version')==1 and evt.get('aggregateID')==sid,evt
  assert d.get('previous')==dict(providerID='fixture',id='first',variant=''),d
  # the session listing carries the new model
  info=req(base)[1]['data']
  assert info['model']==dict(id='second',providerID='fixture',variant=''),info['model']
  # switch the agent
  assert req(base+'/agent',dict(agent='plan'))[0] in (200,204)
  aevt=wait_for('session.agent.selected')
  assert aevt['data']['agent']=='plan' and aevt['data'].get('previous')=='build',aevt
  # old names never appear
  assert not any(e.get('type') in ('session.model.updated','session.agent.updated') for e in events),events
  # the event is durable: replaying the log reproduces it
  c2=h.HTTPConnection('127.0.0.1',port,timeout=8);c2.request('GET','/api/experimental/'+base+'/log?follow=false',headers=headers);r2=c2.getresponse();raw2=r2.read().decode();c2.close()
  types=[e['type'] for e in map(json.loads,filter(None,(l[6:] for l in raw2.split('\n') if l.startswith('data: '))))]
  assert 'session.model.selected' in types and 'session.agent.selected' in types,types[-10:]
  print('model and agent switches publish session.*.selected durable events with previous + replay')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
