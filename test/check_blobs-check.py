import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());base='/api/experimental/blob';data=b'\x00\xff\x82\x00ABC';
  def call(verb,path,body=None,extra={}):
   conn=h.HTTPConnection('127.0.0.1',port,timeout=5);conn.request(verb,base+path,body,{**headers,'Content-Type':'application/octet-stream',**extra});r=conn.getresponse();out=r.read();conn.close();return r.status,out,r.getheader('ETag')
  ids=[]
  for i in range(2):
   status,body,_=call('POST','?name=a%20b',data);assert status==200,body;ids.append('/'+json.loads(body)['data']['id'])
  cursor=json.loads(call('GET','?limit=1')[1])['cursor']['next'];assert len(json.loads(call('GET','?limit=1&cursor='+cursor)[1])['data'])==1
  path=ids[0]+'/content';status,raw,etag=call('GET',path);assert raw==data and etag;assert call('GET',path,extra={'Range':'bytes=1-3'})[:2]==(206,data[1:4]);assert call('GET',path,extra={'If-None-Match':etag})[0]==304;assert call('GET',path,extra={'Range':'bytes=99-'})[0]==416;assert call('PATCH',ids[0],'{"name":"updated"}')[0]==200;assert call('DELETE',ids[0])[0]==204;assert call('GET',path)[0]==404 and call('GET',ids[1]+'/content')[1]==data;print('binary roundtrip, pagination, PATCH, HTTP 206/304/416, duplicate retention and DELETE passed')
 finally:p.terminate();print(p.communicate()[1][:130])
