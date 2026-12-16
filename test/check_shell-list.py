import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,json,time
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",'))
 try:
  line=p.stderr.readline()
  while line and not line.startswith(b'Listening'):line=p.stderr.readline()
  assert line.startswith(b'Listening'),line
  assert req('shell')[0]==200 and req('shell')[1]['data']==[],req('shell')
  sid=req('session',dict(directory=root))[1]['data']['id']
  assert req('session/'+sid+'/shell',dict(command='printf hello-from-shell; sleep 3'))[0]==204
  listed=[]
  for _ in range(50):
   listed=req('shell')[1]['data']
   if listed:break
   time.sleep(0.1)
  assert len(listed)==1,listed
  item=listed[0];shell_id=item['id']
  assert item['status']=='running' and 'hello-from-shell' in item['command'] and item['cwd']==root and item['pid']>0 and item['metadata']['sessionID']==sid,item
  print('1 GET /api/shell lists the running shell with Shell.Info fields')
  one=req('shell/'+shell_id)[1]['data']
  assert one['id']==shell_id and one['status']=='running',one
  page=None
  for _ in range(50):
   page=req('shell/'+shell_id+'/output?cursor=0&limit=5')[1]['data']
   if page['size']>=5:break
   time.sleep(0.1)
  assert page['output']=='hello' and page['cursor']==5 and page['size']>=5,page
  rest=req('shell/'+shell_id+'/output?cursor=5&limit=100')[1]['data']
  assert rest['output'].startswith('-from-shell'),rest
  print('2 GET one + output paging by byte cursor over combined stdout/stderr')
  assert req('shell/'+shell_id,None)[0]==200
  import http.client as h
  c=h.HTTPConnection('127.0.0.1',port,timeout=10);c.request('DELETE','/api/shell/'+shell_id,headers=headers);r=c.getresponse();r.read();c.close()
  assert r.status in (200,204),r.status
  for _ in range(50):
   if req('shell')[1]['data']==[]:break
   time.sleep(0.1)
  assert req('shell')[1]['data']==[]
  gone=req('shell/'+shell_id+'/output')[0]
  for _ in range(50):
   if gone==404:break
   time.sleep(0.1);gone=req('shell/'+shell_id+'/output')[0]
  assert gone==404,gone
  print('3 DELETE terminates it; list empties and output is gone (404)')
 finally:p.terminate();print(p.communicate()[1][:200])
