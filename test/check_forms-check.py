import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];url='session/'+sid+'/form';status,res=req(url,dict(title='check',fields=[dict(type='integer',key='n',minimum=1,required=True)]));assert status==200,res
  path=url+'/'+res['data']['id'];assert req(path+'/reply',dict(answer={'n':0}))[0]==400;assert req(path+'/reply',dict(answer={'n':1}))[0]==204;assert req(path+'/reply',dict(answer={'n':1}))[0]==409;assert req(path)[1]['data']['state']['status']=='answered';print('forms: invalid 400, accepted 204, duplicate 409, settled')
 finally:p.terminate();print(p.communicate()[1][:160])
