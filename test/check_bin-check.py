import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if data['messages'][-1]['role']=='user':
   assert 'browser' in [t['function']['name'] for t in data['tools']];msg=dict(tool_calls=[dict(id='call1',type='function',function=dict(name='browser',arguments=json.dumps(dict(action=dict(type='tabs.open',url='about:blank')))))])
  else:
   assert 'fixture-tab' in data['messages'][-1]['content'];msg=dict(content='done')
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="browser",resource="*",effect="allow")]}),ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='rpc/experimental.browser/';ctx=dict(sessionID=sid,connectionID='test-client');c=h.HTTPConnection('127.0.0.1',port,timeout=6);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  def control(kind):
   for _ in range(50):
    line=r.readline()
    if b'rpc.experimental.browser.control' in line:
     d=json.loads(line[6:])['data'];assert d['type']==kind;return d
   raise AssertionError(kind)
  attach=h.HTTPConnection('127.0.0.1',port,timeout=6);attach.request('POST','/api/'+base+'attach',json.dumps(dict(input=dict(**ctx,version=4))),headers);assert control('attached')['version']==4
  def rpc(method,**kwargs):return req(base+'tunnel.'+method,dict(input=dict(**ctx,**kwargs)))
  listener=socket.socket();listener.bind(('127.0.0.1',0));listener.listen();listener.settimeout(4);target=dict(host='localhost',port=listener.getsockname()[1]);assert rpc('open',target=target)[0]==403;assert rpc('grant',target=dict(host='localhost',port=port))[0]==403;assert rpc('grant',target=target)[0]==204
  import struct
  ticket=rpc('ticket',protocol=1)[1]['output']
  def ws():
   sock=socket.create_connection(('127.0.0.1',port),timeout=4);f=sock.makefile('rb');sock.sendall(('GET '+ticket['path']+' HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nx-opencode-browser-ticket: '+ticket['ticket']+'\r\nx-opencode-browser-protocol: 1\r\nx-opencode-browser-session: '+sid+'\r\nx-opencode-browser-connection: test-client\r\n\r\n').encode());status=f.readline()
   while f.readline().strip():pass
   return sock,f,status
  sock,f,status=ws();assert b'101' in status and b'403' in ws()[2]
  def send(kind,id,data=b''):
   b=struct.pack('>BBII',1,kind,id,len(data))+data;m=b'abcd';sock.sendall(bytes([130,128+len(b)])+m+bytes(v^m[i%4] for i,v in enumerate(b)))
  def read():
   op,n=f.read(2);assert op==130;v,k,i,l=struct.unpack('>BBII',f.read(10));assert v==1 and n==10+l;return k,i,f.read(l)
  send(7,0,b'12345678');assert read()==(8,0,b'12345678');send(1,1,struct.pack('>HI',target['port'],3)+b'localhost');peer,_=listener.accept();peer.settimeout(4);assert read()[:2]==(2,1);send(3,1,b'abc');send(5,1);assert peer.recv(3)==b'abc' and peer.recv(1)==b'';assert read()==(4,1,struct.pack('>I',3));peer.sendall(b'abcdef');peer.shutdown(socket.SHUT_WR);assert read()==(3,1,b'abc');send(4,1,struct.pack('>I',4));assert read()==(3,1,b'def') and read()[:2]==(5,1);print('binary tunnel single-use ticket, ping, window update, half-close, EOF passed')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
