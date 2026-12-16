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
  plugins=req('plugin/check',{'target':None})[1]['data'];assert len(plugins)==3 and all(i['features']['server'] and i['source']['type']=='local' and i['state']['status']=='active' for i in plugins);assert req('plugin/update',dict(targets=['context-mode']))[0]==400;print('three local wasm sources, active, non-package update rejected')
 finally:p.terminate();print(p.communicate()[1][:170])
