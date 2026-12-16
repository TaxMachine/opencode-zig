import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 setup=(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace("':memory:'","root+'/db'").replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 exec(setup)
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid
  def stream(q):
   c=h.HTTPConnection('127.0.0.1',port,timeout=4);c.request('GET','/api/experimental/'+base+'/log'+q,headers=headers);r=c.getresponse();assert r.status==200
   for line in r:
    if line.startswith(b'data: '): yield json.loads(line[6:])
  live=stream('?follow=true');assert next(live)['type']=='session.created';assert next(live)['type']=='log.synced'
  for n in range(3):
   assert req(base+'/prompt',dict(text='example',resume=False))[0]==200
   event=next(live);assert event['seq']==n+1 and event['type']=='session.inbox.enqueued'
  data=list(stream('?after=0'));print([(x['type'],x['seq']) for x in data]);assert [x['seq'] for x in data]==[1,2,3,3];live.close()
  print([line.strip() for line in open('/proc/%d/status'%p.pid) if line.startswith(('VmRSS','RssAnon','VmSwap'))]);p.terminate();p.wait();exec(setup);assert b'Listening' in p.stderr.readline();assert list(stream('?after=0'))==data;print('restart replay identical')
 finally:p.terminate();print(p.communicate()[1][:140])
