import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if data['messages'][-1]['role']=='user':
   assert 'browser' in [t['function']['name'] for t in data['tools']];msg=dict(tool_calls=[dict(id='call1',type='function',function=dict(name='browser',arguments=json.dumps(dict(action=dict(type='tabs.open',url='about:blank')))))])
  else:
   assert 'fixture-tab' in data['messages'][-1]['content'];msg=dict(content='done')
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="browser",resource="*",effect="allow")]}),ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='rpc/experimental.browser/';ctx=dict(sessionID=sid,connectionID='test-client');c=h.HTTPConnection('127.0.0.1',port,timeout=6);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  for method,kind in [("state","rpc.invalid_input"),("unknown","rpc.method_not_found")]:
   code,detail=req(base+method,dict(input={}));assert code==400 and detail["type"]==kind and detail["_tag"]=="RpcError"
  print("Rune probe and unknown-method classification passed")
  def control(kind):
   for _ in range(50):
    line=r.readline()
    if b'rpc.experimental.browser.control' in line:
     d=json.loads(line[6:])['data'];assert d['type']==kind;return d
   raise AssertionError(kind)
  attach=h.HTTPConnection('127.0.0.1',port,timeout=6);attach.request('POST','/api/'+base+'attach',json.dumps(dict(input=dict(**ctx,version=4))),headers);assert control('attached')['version']==4
  assert req(base+'state',dict(input=dict(**ctx,state=dict(tabs=[],focusedTabID=None))))[0]==204
  assert req('session/'+sid+'/prompt',dict(text='check browser'))[0]==200
  token=control('command')['requestID'];payload=dict(**ctx,requestID=token);assert req(base+'command',dict(input=payload))[1]['output']['action']['url']=='about:blank'
  assert req(base+'result',dict(input=dict(**payload,outcome=dict(type='success',result=dict(value='fixture-tab',files=[])))))[0]==204
  assert req('experimental/session/'+sid+'/wait',dict(test=True))[0]==204;assert req('session/'+sid+'/message')[1]['data'][-1]['text']=='done';print('v4 attach, state, browser tool dispatch and result roundtrip passed')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
