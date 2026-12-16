import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());u,v=['session/'+req('session',dict(directory=root+'/'+x))[1]['data']['id']+'/permission' for x in ['a','b']]
  def ask(url,path):return req(url,dict(action='read',resources=[path]))[1]['data']
  shells=req('config/shell')[1];assert any(y['name']=='bash' and y['acceptable'] for y in shells);print('shell discovery passed')
  os.makedirs(root+'/.config/opencode',exist_ok=True);open(root+'/.config/opencode/opencode.json','w').write(json.dumps(dict(permissions=[dict(action='read',resource='newfile',effect='deny')])))
  assert req('location/reload',dict(test=True))[0]==204;assert ask(u,'newfile')['effect']=='deny';print('reload picked up permission change')
 finally:p.terminate();print(p.communicate()[1][:100])
