import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());path='?location%5Bdirectory%5D='+root;conn=h.HTTPConnection('127.0.0.1',port,timeout=4);body=b'hello\0world';conn.request('POST','/api/experimental/fs/write'+path+'&path=a%20b',body,headers);r=conn.getresponse();print('write',r.status,r.read()[:100]);print('list',req('fs/list'+path));print('find',req('fs/find'+path+'&query=b'));conn.request('GET','/api/fs/read/a%20b'+path,headers=headers);assert conn.getresponse().read()==body;print('binary roundtrip OK')
 finally:p.terminate();print(p.communicate()[1][:170])
