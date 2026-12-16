import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  b=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  seen.append((self.path,bool(self.headers.get('Authorization'))))
  if self.path.endswith('/responses'): reply={'output':[{'type':'message','content':[{'type':'output_text','text':'ok'}]}]}
  elif self.path.endswith('/messages'): reply={'content':[{'type':'text','text':'ok'}]}
  elif self.path.endswith('/interactions'): reply={'outputs':[{'type':'text','text':'ok'}]}
  elif self.path.endswith(':generateContent'): reply={'candidates':[{'content':{'parts':[{'text':'ok'}]}}]}
  else: reply={'choices':[{'message':{'content':'ok'}}]}
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(reply).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 modes=['chat-completions','responses','messages','generate-content','interactions']
 config={'model':'fixture/responses','providers':{'fixture':{'settings':{'baseURL':'http://127.0.0.1:%d/v1'%server.server_port,'apiKey':'{env:DEMO_KEY}'},'models':{m:{'package':m} for m in modes}}}}
 os.makedirs(root+'/.config/opencode');open(root+'/.config/opencode/opencode.jsonc','w').write('// fixture\n'+json.dumps(config))
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,PATH="/nonexistent",OPENCODE_DISABLE_FREE_MODELS="1",DEMO_KEY="demo",'))
 try:
  print(p.stderr.readline());a=root+'/one';b=root+'/two';os.makedirs(a+'/.opencode');os.makedirs(b)
  seen=[]
  local=dict(settings=dict(baseURL='http://127.0.0.1:%d/project'%server.server_port),models={'chat-completions':dict(package='chat-completions')})
  open(a+'/opencode.json','w').write(json.dumps(dict(model='fixture/chat-completions',providers=dict(fixture=local,onlyhere=local))))
  def ids(d):return {x['providerID'] for x in req('model?location%5Bdirectory%5D='+d)[1]['data']}
  assert 'onlyhere' in ids(a) and 'onlyhere' not in ids(b)
  for d in [a,b]:
   sid=req('session',dict(directory=d))[1]['data']['id'];assert req('session/'+sid+'/prompt',dict(text='hello'))[0]==200;assert req('experimental/session/'+sid+'/wait',dict(test=True))[0]==204
  for d in [a,b]:
   status,result=req('experimental/generate/text?location%5Bdirectory%5D='+d,dict(prompt='transient'))
   assert status==200 and result['data']['text']=='ok'
  assert seen[:2]==seen[2:];print('session + transient path and auth-presence:',seen);seen=seen[:2]
  print(seen);assert seen==[('/project/chat/completions',False),('/v1/responses',True)]
 finally:p.terminate();print(p.communicate()[1][:130]);server.shutdown()
