import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());url='experimental/artifacts';code,obj=req(url,dict(title='test',files={'index.html':'abc','big.txt':'z'*70000}));assert code==200,obj;path=url+'/'+obj['data']['id'];d=req(path)[1]['data'];assert d['omitted']['big.txt']==70000 and d['files']['index.html']=='abc'
  def send(method,tgt,body=None):
   conn=h.HTTPConnection('127.0.0.1',port,timeout=4);conn.request(method,'/api/'+tgt,json.dumps(body) if body else None,headers);r=conn.getresponse();out=r.read();conn.close();return r.status,out
  assert send('PATCH',path,{'files':{'index.html':'bad','../bad':'bad'}})[0]==400
  assert send('GET',path+'/view/index.html')==(200,b'abc');assert send('PATCH',path,{'files':{'index.html':'new'}})[0]==200;assert send('GET',path+'/view/index.html')==(200,b'new');assert send('DELETE',path)[0]==204;assert req(path)[0]==404;print('artifacts: create, omission, invalid paths, atomic update, preview and removal passed')
 finally:p.terminate();print(p.communicate()[1][:160])
