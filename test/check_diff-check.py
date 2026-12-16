import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,os,json,subprocess
with tempfile.TemporaryDirectory(dir=TMP) as root:
 subprocess.run(['git','init','-q',root],check=True)
 class Handler(hs.BaseHTTPRequestHandler):
  def do_POST(self):
   data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
   if data['messages'][-1]['role']=='user':
    calls=[('write',dict(path='file',content='start')),('edit',dict(path='file',oldString='start',newString='finish')),('read',dict(path='file')),('bash',dict(command='printf test')),('git_status',{}),('write',dict(path='rejected',content='bad'))]
    msg=dict(tool_calls=[dict(id='call'+str(i),type='function',function=dict(name=n,arguments=json.dumps(args))) for i,(n,args) in enumerate(calls)])
   else:
    print('results',[m['content'][:85] for m in data['messages'] if m['role']=='tool']);msg=dict(content='ok')
   self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
 server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="*",resource="*",effect="ask")]}),ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',{'directory':root})[1]['data']['id'];base='session/'+sid;c=h.HTTPConnection('127.0.0.1',port,timeout=8);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline();assert req(base+'/prompt',dict(text='check workspace'))[0]==200
  ends=0
  for _ in range(150):
   line=r.readline()
   if not line.startswith(b'data: '):continue
   evt=json.loads(line[6:]);t=evt['type'];d=evt.get('data',{})
   if t=='permission.asked':
    print('ask',d['action'],d['resources']);url=base+'/permission/'+d['id']+'/reply';decision='reject' if 'rejected' in d['resources'] else 'once';assert req(url,dict(decision=decision))[0]==204;assert req(url,dict(decision='once'))[0]==404
   if t=='session.step.ended':ends+=1
   if ends==2:break
  assert open(root+'/file').read()=='finish' and not os.path.exists(root+'/rejected');print('Workspace permissions passed')
  open(root+'/file','w').write('unrelated later change');d=req(base+'/diff?context=0')[1]['data'];assert len(d)==1 and d[0]['status']=='added' and d[0]['additions']==1 and '+finish' in d[0]['patch'];print('recorded diff excludes unrelated later change')
 finally:p.terminate();print(p.communicate()[1][:260]);server.shutdown()
