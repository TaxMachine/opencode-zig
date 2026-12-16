import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import os,sys,json,tempfile,threading,http.server as hs,subprocess
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if self.path=='/rpc':
   if 'id' not in data:self.send_response(202);self.end_headers();return
   if data['method']=='initialize':result=dict(protocolVersion='2025-11-25',capabilities={})
   else:
    assert self.headers['Mcp-Session-Id']=='fixture';result={'content':[{'type':'text','text':'http success'}]}
   out=dict(jsonrpc='2.0',id=data['id'],result=result)
  else:
   if data['messages'][-1]['role']=='user':
    calls=[dict(id='item'+str(i),type='function',function=dict(name='mcp',arguments=json.dumps(dict(server=n,tool='hello',arguments={})))) for i,n in enumerate(['demo','net'])]
    msg=dict(tool_calls=calls)
   else:
    vals=[m['content'] for m in data['messages'] if m['role']=='tool'];print('tool replies',vals);msg=dict(content='ok')
   out=dict(choices=[dict(message=msg)])
  self.send_response(200);self.send_header('Mcp-Session-Id','fixture');self.end_headers();self.wfile.write(json.dumps(out).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 code='''import sys,os,json
open("starts","a").write(str(os.getpid())+"\\n")
for line in sys.stdin:
 d=json.loads(line)
 if 'id' not in d:continue
 result={'protocolVersion':'2025-11-25'} if d['method']=='initialize' else {'content':[{'type':'text','text':'local success'}]}
 print(json.dumps(dict(jsonrpc='2.0',id=d['id'],result=result)),flush=True)'''
 config={'mcp':{'servers':{'demo':dict(type='local',protocol='legacy',command=[sys.executable,'-c',code],cwd=root,pool=True),'net':dict(type='remote',url='http://127.0.0.1:%d/rpc'%server.server_port,protocol='legacy')}},'permissions':[dict(action='mcp',resource='*',effect='allow')]}
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d/llm"%server.server_port,ZIG_MCP_IDLE_SECONDS="3",OPENCODE_CONFIG_CONTENT=json.dumps(config),'))
 try:
  print(p.stderr.readline());print(req('mcp'));assert not os.path.exists(root+'/starts');c=h.HTTPConnection('127.0.0.1',port,timeout=15);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  for i in range(2):os.makedirs(root+'/'+str(i),exist_ok=True)
  local=dict(type='local',protocol='legacy',command=[sys.executable,'-c',code.replace('local success','project success')],cwd=root+'/0')
  open(root+'/0/opencode.json','w').write(json.dumps(dict(mcp=dict(servers=dict(demo=local,extra=local)))))
  def state(n):return {i['name']:i['status']['status'] for i in req('mcp?location[directory]='+root+'/'+str(n))[1]['data']}
  assert 'extra' in state(0) and 'extra' not in state(1)
  for action in ['disconnect','connect']:
   assert req('experimental/mcp/net/'+action+'?location[directory]='+root+'/0',dict(test=True))[0]==204
   assert (state(0)['net']=='disabled')==(action=='disconnect') and state(1)['net']=='pending'
  print('inventory and toggles isolated')
  for i in range(2):
   sid=req('session',dict(directory=root+'/'+str(i)))[1]['data']['id'];base='session/'+sid;req(base+'/prompt',dict(text='check MCP'));ends=0
   for _ in range(120):
    line=r.readline()
    if b'session.step.ended' in line:ends+=1
    if ends==2:break
   assert ('local success' if i else 'project success') in json.dumps(req(base+'/message')[1]) and 'http success' in json.dumps(req(base+'/message')[1]);print('success',i)
  assert os.path.exists(root+'/0/starts') and os.path.exists(root+'/starts');print('separate worker selection passed')
  os.unlink(root+'/0/opencode.json');assert req('location/reload',dict(test=True))[0]==204;assert 'extra' not in state(0);print('reload removed old configuration')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
