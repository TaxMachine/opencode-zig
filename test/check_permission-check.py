import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="read",resource="private/*",effect="deny")]}),'))
 try:
  print(p.stderr.readline());u,v=['session/'+req('session',dict(directory=root+'/'+x))[1]['data']['id']+'/permission' for x in ['a','b']]
  def ask(url,path):return req(url,dict(action='read',resources=[path]))[1]['data']
  assert ask(u,'private/file')['effect']=='deny';r=ask(u,'x.env');assert r['effect']=='ask';reply='/'+r['id']+'/reply';assert req(v+reply,dict(decision='always'))[0]==404;assert req(u+reply,dict(decision='always'))[0]==204;assert ask(u,'x.env')['effect']=='allow';assert ask(v,'x.env')['effect']=='ask';print('deny policy, cross-session rejection, exact-directory grant passed')
 finally:p.terminate();print(p.communicate()[1][:100])
