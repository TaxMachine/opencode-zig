import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import hashlib,hmac,struct,os
from cryptography.hazmat.primitives.asymmetric import x25519,ed25519
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
class Worker:
 def send(self,data):
  n=len(data);m=os.urandom(4);self.s.sendall(b'\x82'+(bytes([128+n]) if n<126 else b'\xfe'+struct.pack('>H',n))+m+bytes(b^m[i%4] for i,b in enumerate(data)))
 def read(self):
  frame=self.f.read(2)
  if not frame:return None
  assert frame[0]==130;n=frame[1];return self.f.read(int.from_bytes(self.f.read(2),'big') if n==126 else n)
 def mix(self,data):self.h=hashlib.sha256(self.h+data).digest()
 def derive(self,data):
  tmp=hmac.digest(self.ck,data,'sha256');self.ck=hmac.digest(tmp,b'\1','sha256');self.key=hmac.digest(tmp,self.ck+b'\2','sha256')
 def __init__(self,invite,secret=True):
  self.s=socket.create_connection(('127.0.0.1',port),timeout=4);self.f=self.s.makefile('rb');self.s.sendall(b'GET /api/experimental/machine/link HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n');assert b'101' in self.f.readline()
  while self.f.readline().strip():pass
  self.h=self.ck=b'Noise_XX_25519_AESGCM_SHA256'.ljust(32,b'\0');self.mix(b'opencode-link-v1');e=x25519.X25519PrivateKey.generate();first=e.public_key().public_bytes_raw();self.mix(first);self.mix(b'');self.send(first);r=self.read();assert len(r)==192
  remote=x25519.X25519PublicKey.from_public_bytes(r[:32]);h1=self.h;self.mix(r[:32]);self.derive(e.exchange(remote));zero=bytes(12);static=AESGCM(self.key).decrypt(zero,r[32:80],self.h);self.mix(r[32:80]);self.derive(e.exchange(x25519.X25519PublicKey.from_public_bytes(static)));home=AESGCM(self.key).decrypt(zero,r[80:],self.h);self.mix(r[80:]);assert home[:32]==base64.urlsafe_b64decode(invite['home']+'=');ed25519.Ed25519PublicKey.from_public_bytes(home[:32]).verify(home[32:],b'opencode-link-v1/home:'+static+h1)
  local=x25519.X25519PrivateKey.generate();pub=local.public_key().public_bytes_raw();sig=worker.sign(b'opencode-link-v1/machine:'+pub+self.h);enc=AESGCM(self.key).encrypt(bytes(11)+b'\1',pub,self.h);self.mix(enc);self.derive(local.exchange(remote));payload=worker.public_key().public_bytes_raw()+sig+(b'\1'+base64.urlsafe_b64decode(invite['secret']+'=') if secret else bytes(33));self.send(enc+AESGCM(self.key).encrypt(zero,payload,self.h));self.derive(b'');reply=self.read();self.ok=reply is not None
  if not self.ok:return
  assert AESGCM(self.key).decrypt(zero,reply,b'')==b'devbox';self.tx=0;self.rx=1;self.message(dict(type='hello',protocol=3,os='linux',arch='x64',home='/home/demo',instance='test',processes=[]))
 def message(self,obj):
  self.send(AESGCM(self.ck).encrypt(self.tx.to_bytes(12,'big'),b'\0'+json.dumps(obj).encode(),b''));self.tx+=1
 def get(self):
  data=AESGCM(self.key).decrypt(self.rx.to_bytes(12,'big'),self.read(),b'');self.rx+=1;return json.loads(data[1:])
 def close(self):self.f.close();self.s.close()
worker=ed25519.Ed25519PrivateKey.generate()
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 setup=(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace("':memory:'","root+'/db'").replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps(dict(experimental=dict(machines=True))),ZIG_CHAT_URL="http://127.0.0.1:1",'))
 exec(setup)
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid
  base='experimental/machine';invite=dict(name='devbox',reach=[dict(type='url',url='http://127.0.0.1:9000')]);assert req(base,dict(invite,name='local'))[0]==400
  def create():
   data=req(base,invite)[1]['data'];return json.loads(base64.urlsafe_b64decode(data['join'][7:]+'=='))
  first=create();second=create();assert first['secret']!=second['secret'] and first['home']==second['home'];assert req(base)[1]['data'][0]['status']['type']=='unpaired';print('invite rotation, name validation and inventory passed')
  def wait(state):
   c=h.HTTPConnection('127.0.0.1',port,timeout=4);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
   if req(base)[1]['data'][0]['status']['type']!=state:
    for line in r:
     if b'machine.updated' in line:break
   assert req(base)[1]['data'][0]['status']['type']==state;c.close()
  w=Worker(second);assert w.ok;wait('online');print('signed Noise XX handshake, encrypted welcome and v3 hello passed');w.close();wait('offline');assert not Worker(second).ok;w=Worker(second,False);wait('online');print('one-time invite and paired reconnect passed')
  path=base+'/devbox/update'
  assert req(path,dict(version='01.2.3'))[0]==400
  for ok in (True,False):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('POST','/api/'+path,json.dumps(dict(version='0.2.1')),headers);msg=w.get();assert msg['type']=='update' and msg['mode']=='drain' and msg['version']=='0.2.1'
   w.message(dict(type='update',req=msg['req'],ok=ok,state='draining',runningProcesses=2) if ok else dict(type='update',req=msg['req'],ok=False,message='declined'))
   r=c.getresponse();out=json.loads(r.read());assert r.status==(200 if ok else 409);assert (out['data']['runningProcesses']==2 and out['data']['machine']=='devbox') if ok else out['message']=='declined'
  print('version validation, update drain, refusal mapping passed')
  def request(path,headers):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('GET',path,headers=headers);return c
  def answer(result):
   msg=w.get();assert msg['type']=='fs';w.message(dict(type='fs',req=msg['req'],ok=True,result=result));return msg
  c=request('/api/'+base+'/file/list?path=devbox%3A~%2Fdocs',headers);msg=answer([dict(name='note',type='file'),dict(name='images',type='directory')]);assert msg['path']=='/home/demo/docs';r=c.getresponse();assert json.loads(r.read())['data'][0]['path']=='devbox:/home/demo/docs/images';print('encrypted directory listing passed')
  url=req(base+'/file/ticket?path=devbox%3A%2Ffile',dict(test=True))[1]['data']['url']
  def chunk(data):return answer(dict(info=dict(type='file',size=10,mtimeMs=1234),bytes=base64.b64encode(data).decode()))
  c=request(url,{'Range':'bytes=2-5'});assert chunk(b'a')['range']==dict(offset=0,length=1);assert chunk(b'cdef')['range']==dict(offset=2,length=4);r=c.getresponse();assert r.status==206 and r.read()==b'cdef';tag=r.getheader('ETag');c=request(url,{'If-None-Match':tag});chunk(b'a');assert c.getresponse().status==304;c=request(url,{'Range':'bytes=99-'});chunk(b'a');assert c.getresponse().status==416;print('ticketed read, 206, 304, 416 passed')
  c=request(url,{});w.get();w.close();assert c.getresponse().status==503;print('disconnect cleared pending read')
 finally:p.terminate();print(p.communicate()[1][:140])
