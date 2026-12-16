import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];url='session/'+sid+'/shell';c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  other=req('session',dict(directory=root))[1]['data']['id']
  def put(variables):
   c=h.HTTPConnection('127.0.0.1',port,timeout=4);c.request('PUT','/api/session/'+sid+'/environment',json.dumps(dict(variables=variables)),headers);res=c.getresponse();res.read();return res.status
  def check(session,expected):
   assert req('session/'+session+'/shell',dict(command='printf %s "$FIXTURE"'))[0]==204
   for line in r:
    if b'session.shell.ended' in line:
     assert json.loads(line[6:])['data']['output']['output']==expected;return
  assert put({'FIXTURE':'isolated'})==204;check(sid,'isolated');check(other,'');assert put({'BAD=KEY':'x'})==400;check(sid,'isolated');assert put({})==204;check(sid,'');print('environment replacement, isolation and invalid update rollback passed')
 finally:p.terminate();p.wait()
