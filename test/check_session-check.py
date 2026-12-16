import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];url='session/'+sid
  c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  if len(req('plugin')[1]['data'])<3:
   while b'plugin.updated' not in r.readline():pass
  for x in ['alpha','beta','gamma']:assert req(url+'/command',dict(name='ctx-index',text=x))[0]==200
  mid=req(url+'/message')[1]['data'][1]['id'];status,body=req(url+'/fork',{'before':mid});assert status==200,body;child=body['data']['id'];assert len(req('session/'+child+'/message')[1]['data'])==1
  assert req(url+'/revert/stage',dict(messageID=mid))[0]==200;assert req(url)[1]['data']['revert']['messageID']==mid;assert req(url+'/revert/commit',{'test':True})[0]==204;assert len(req(url+'/message')[1]['data'])==1
  print('fork before second message, stage and commit rewind passed')
 finally:p.terminate();print(p.communicate()[1][:150])
