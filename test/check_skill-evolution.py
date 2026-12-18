import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json,subprocess
with tempfile.TemporaryDirectory(dir=TMP) as root:
 class Handler(hs.BaseHTTPRequestHandler):
  n=0
  def do_POST(self):
   data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
   Handler.n+=1
   if data['messages'][-1]['role']=='user':
    calls=[('skills_list',{}),('skill_manage',dict(action='create',name='demo-skill',description='Demo skill for tests',content='# Demo\n\n1. Do the thing.\n2. Verify the thing.\n'))]
   elif Handler.n==2:
    calls=[('skill_view',dict(name='demo-skill')),('skill_manage',dict(action='patch',name='demo-skill',old_string='Do the thing.',new_string='Do the thing carefully.')),('skill_manage',dict(action='write_file',name='demo-skill',file_path='references/notes.md',file_content='notes here')),('skill_manage',dict(action='lock',name='demo-skill'))]
   elif Handler.n==3:
    calls=[('skill_manage',dict(action='patch',name='demo-skill',old_string='carefully',new_string='boldly')),('skill_manage',dict(action='create',name='demo-skill',description='dup',content='dup')),('skill_manage',dict(action='unlock',name='demo-skill')),('skill_manage',dict(action='patch',name='demo-skill',old_string='missing text',new_string='x'))]
   else:
    calls=[]
   if calls:
    msg=dict(tool_calls=[dict(id='call'+str(i),type='function',function=dict(name=n,arguments=json.dumps(args))) for i,(n,args) in enumerate(calls)])
   else:
    print('results',[str(m['content'])[:100] for m in data['messages'] if m['role']=='tool'])
    msg=dict(content='ok')
   self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
 server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',{'directory':root})[1]['data']['id'];base='session/'+sid;c=h.HTTPConnection('127.0.0.1',port,timeout=8);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline();assert req(base+'/prompt',dict(text='exercise skills'))[0]==200
  ends=0
  for _ in range(150):
   line=r.readline()
   if not line.startswith(b'data: '):continue
   evt=json.loads(line[6:])
   if evt['type']=='session.step.ended':ends+=1
   if ends==4:break
  skill=root+'/.config/opencode/skills/demo-skill/SKILL.md'
  body=open(skill).read();print('skill body:',body[:200])
  assert 'name: demo-skill' in body and 'Do the thing carefully.' in body
  assert open(root+'/.config/opencode/skills/demo-skill/references/notes.md').read()=='notes here'
  rows=req(base+'/message')[1]['data'];flat=str(rows)
  assert 'Locked' in flat or 'locked' in flat
  assert 'already exists' in flat
  listed=[s['id'] for s in req('skill')[1]['data']];print('listed:',listed)
  assert 'demo-skill' in listed
  print('skill evolution create/patch/write_file/lock passed')
 finally:p.terminate();print(p.communicate()[1][:260]);server.shutdown()
