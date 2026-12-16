import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json
seen=[]
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if self.path.endswith('systemone'):body=b'{"answers":{"needed":{"type":"noul","noul":0.02}}}'
  else:
   seen.append((data['model'],[t['function']['name'] for t in data.get('tools',[])]))
   msg=dict(content='ok');body=json.dumps(dict(choices=[dict(message=msg)])).encode()
  self.send_response(200);self.end_headers();self.wfile.write(body)
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 pick=lambda name:dict(providerID='fixture',id=name)
 cfg=dict(model='fixture/base',plugins=[dict(package='./decisions-governor',options=dict(decisionModel=pick('judge'),router=dict(enabled=True,rules=[dict(base=pick('base'),light=pick('small'),heavy=pick('heavy'))])))],providers=dict(fixture=dict(settings=dict(baseURL='http://127.0.0.1:%d/v1'%server.server_port,apiKey='demo'),models={m:dict(package='chat-completions') for m in ['base','small','heavy','judge']})))
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT=json.dumps(cfg),'))
 try:
  # Deliberately no wait for plugin.updated: this is the startup window.
  assert b'Listening' in p.stderr.readline();sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid
  assert req(base+'/prompt',dict(text='route this'))[0]==200;assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
  assert seen and seen[0][0]=='small',seen
  # wait() must not have reported idle before the step that the plugins gate produced
  assert 'decisions_ask' in seen[0][1] and 'decisions_stats' in seen[0][1],seen[0][1]
  assert req(base+'/message')[1]['data'][-1]['text']=='ok'
  print('prompt sent during plugin load: waited, then routed to %s with governor tools %s'%(seen[0][0],[t for t in seen[0][1] if t.startswith('decisions')]))
 finally:p.terminate();print(p.communicate()[1][:160]);server.shutdown()
