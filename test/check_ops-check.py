import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];url='experimental/session/'+sid+'/goal'
  c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  if len(req('plugin')[1]['data'])<3:
   while b'plugin.updated' not in r.readline():pass
  def act(action,code=200,**kw):
   status,data=req(url,dict(action=action,**kw));assert status==code,(action,status,data);return data
  g=act('create',objective='Demo');act('pause');act('resume');act('checkpoint',evidence='verified');plan=dict(completionCriteria=['works'],phases=[dict(id='p',status='in_progress',tasks=[dict(id='t',status='in_progress')])]);act('plan',plan=plan,expected_revision=0)
  done=dict(op='set_task',task_id='t',status='completed',evidence='verified')
  act('plan',404,plan_ops=[done,dict(done,task_id='missing')],expected_revision=1)
  assert req(url)[1]['revision']==1
  g=act('plan',plan_ops=[done,dict(op='set_phase',phase_id='p',status='completed',verification='tested'),dict(op='append_decision',decision='keep')],expected_revision=1)
  assert g['revision']==2 and g['plan']['decisions']==['keep'];act('plan',409,plan_ops=[dict(done,status='pending')],expected_revision=2);print('atomic rollback, combined revision, reopen guard passed')
 finally:p.terminate();print(p.communicate()[1][:170])
