import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];url='session/'+sid+'/shell';c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  for command in ['printf hello','sleep 30']:
   assert req(url,dict(command=command))[0]==204
   if command=='sleep 30':
    job=req('experimental/job')[1]['data'][0];assert req('experimental/job/'+job['id']+'/cancel',dict(test=True))[0]==204
   for _ in range(32):
    line=r.readline()
    if b'session.shell.ended' in line:
     d=json.loads(line[6:])['data'];print(d['shell']['status'],d['output']['output']);break
  assert not req('experimental/job')[1]['data']
 finally:p.terminate();print(p.communicate()[1][:200])
