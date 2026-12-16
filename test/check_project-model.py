import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  b=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  assert self.headers.get('Authorization')=='Bearer demo' or self.headers.get('x-api-key')=='demo' or self.headers.get('x-goog-api-key')=='demo'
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
  open(a+'/opencode.json','w').write(json.dumps(dict(model='fixture/messages')))
  def configure(model):
   open(a+'/.opencode/opencode.jsonc','w').write('// local override\n'+json.dumps(dict(model=model,agents={'custom':dict(system='one')},commands={'one':dict(template='example')},permissions=[dict(action='read',resource='*',effect='deny')])))
  configure('fixture/chat-completions');one=req('session',dict(directory=a))[1]['data'];two=req('session',dict(directory=b))[1]['data'];assert one['model']['id']=='chat-completions' and two['model']['id']=='responses';print('project model overrides direct file; sibling uses global model')
  def scoped(path,d):return req(path+'?location%5Bdirectory%5D='+d)
  assert scoped('agent/custom',a)[0]==200 and scoped('agent/custom',b)[0]==404
  assert scoped('config',a)[1][0]['info']['model']['model']=='chat-completions'
  assert req('session/'+one['id']+'/permission',dict(action='read',resources=['file']))[1]['data']['effect']=='deny'
  assert req('session/'+two['id']+'/permission',dict(action='read',resources=['file']))[1]['data']['effect']=='allow'
  configure('fixture/messages');assert req('location/reload',dict(test=True))[0]==204;assert req('session',dict(directory=a))[1]['data']['model']['id']=='messages';assert req('session/'+one['id'])[1]['data']['model']['id']=='chat-completions';print('agent and permission isolation, reload, existing selection preserved')
 finally:p.terminate();print(p.communicate()[1][:120]);server.shutdown()
