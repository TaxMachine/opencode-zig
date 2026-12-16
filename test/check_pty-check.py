import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,struct
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,PATH="/usr/bin:/bin",ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());sid=req('session',{'directory':root})[1]['data']['id'];url='experimental/session/'+sid+'/terminal';status,data=req(url,dict(command='/bin/bash',args=['--norc']));assert status==200,data;path='experimental/persistent-pty/'+data['data']['id'];ticket=req(path+'/connect-token',dict(test=True))[1]['data']['ticket']
  s=socket.create_connection(('127.0.0.1',port),timeout=4);f=s.makefile('rb');s.sendall(f'GET /api/{path}/connect?ticket={ticket}&cursor=0&attachment_id=abc&input_protocol=1 HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n'.encode());print(f.readline());
  while f.readline().strip():pass
  def read():
   code,n=f.read(2);n=int.from_bytes(f.read(2 if n==126 else 8),'big') if n>=126 else n;return code&15,f.read(n)
  print(json.loads(read()[1])['type']);payload=b'\1\0Z\0\x1estty size; printf "ok-%s\\n" 42\r';mask=b'abcd';s.sendall(bytes([130,128|len(payload)])+mask+bytes(c^mask[i%4] for i,c in enumerate(payload)));buf=b''
  for i in range(20):
   op,data=read()
   if op==2:buf+=data
   if b'ok-42' in buf:break
  print('resized',b'30 90' in buf,'shell command',b'ok-42' in buf);assert b'ok-42' in buf and b'30 90' in buf;print('snapshot',len(req(path+'/snapshot')[1]['data']['checkpoint']));s.close();conn=h.HTTPConnection('127.0.0.1',port,timeout=4);conn.request('DELETE','/api/'+path,headers=headers);print('delete',conn.getresponse().status)
 finally:print("exit",p.poll());p.terminate();print(p.communicate()[1][:220])
