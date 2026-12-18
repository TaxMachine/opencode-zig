import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json
bodies=[]
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])));bodies.append(data)
  tools=[m for m in data['messages'] if m['role']=='tool']
  if len(tools)<6:
   msg=dict(tool_calls=[dict(id='c%d'%len(tools),type='function',function=dict(name='bash',arguments=json.dumps(dict(command='printf hi'))))])
  else:
   msg=dict(content='done')
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  line=p.stderr.readline()
  while b'Listening' not in line: line=p.stderr.readline()
  print(line);sid=req('session',{'directory':root})[1]['data']['id'];base='session/'+sid
  while len(req('plugin')[1]['data'])<4:pass
  assert req(base+'/prompt',dict(text='run some commands'))[0]==200
  assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
  assert req(base+'/prompt',dict(text='one more'))[0]==200
  assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
  print('requests',len(bodies))
  assert len(bodies)>=7
  systems=[json.dumps(b['messages'][0],sort_keys=True) for b in bodies]
  assert len(set(systems))==1,'system prefix changed:\n'+'\n'.join(systems)
  tools=[json.dumps(b.get('tools'),sort_keys=True) for b in bodies]
  assert len(set(tools))==1,'tools changed between steps'
  def core(b):
   ms=b['messages']
   if ms and ms[-1]['role']=='user' and 'Skill-writing check' in str(ms[-1].get('content')): return ms[:-1]
   return ms
  for prev,nxt in zip(bodies,bodies[1:]):
   assert core(nxt)[:len(core(prev))]==core(prev),'history prefix rewritten'
  nudged=[b for b in bodies if b['messages'][-1]['role']=='user' and 'Skill-writing check' in str(b['messages'][-1].get('content'))]
  assert nudged,'nudge never arrived as trailing message'
  assert json.dumps(nudged[0]['messages'][0],sort_keys=True)==systems[0],'nudge polluted the system prefix'
  print('prefix stable across %d requests; nudge trailing'%len(bodies))
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
