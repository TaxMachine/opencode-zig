import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs,struct
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  data=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if data['messages'][-1]['role']=='user':
   assert 'preview' in str(data['tools']);msg=dict(tool_calls=[dict(id='call1',type='function',function=dict(name='mcp',arguments=json.dumps(dict(server='preview',tool='echo',arguments={'message':'hello'}))))])
  else:
   assert 'client result' in data['messages'][-1]['content'];msg=dict(content='done')
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="mcp",resource="preview/echo",effect="allow")]}),ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='experimental/client-mcp';headers['x-opencode-ticket']='1';ticket=req(base+'/token?name=preview',dict(test=True))[1]['data']['ticket']
  def openws():
   s=socket.create_connection(('127.0.0.1',port),timeout=5);f=s.makefile('rb');s.sendall(f'GET /api/{base}?name=preview&ticket={ticket} HTTP/1.1\r\nHost: localhost\r\nConnection: Upgrade\r\nUpgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\r\n'.encode());status=f.readline();
   while f.readline().strip():pass
   return status,s,f
  status,s,f=openws();assert b'101' in status;assert b'403' in openws()[0]
  def read():
   code,n=f.read(2);n=int.from_bytes(f.read(2 if n==126 else 8),'big') if n>=126 else n;return json.loads(f.read(n))
  def reply(msg,data):
   body=json.dumps(dict(jsonrpc='2.0',id=msg['id'],result=data)).encode();mask=b'abcd';s.sendall(bytes([129,128|len(body)])+mask+bytes(c^mask[i%4] for i,c in enumerate(body)))
  msg=read();assert msg['method']=='initialize';reply(msg,{'protocolVersion':'2025-11-25'});assert read()['method']=='notifications/initialized';msg=read();assert msg['method']=='tools/list';reply(msg,{'tools':[]});c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  if not req('mcp')[1]['data']:
   while b'mcp.updated' not in r.readline():pass
  assert not req('mcp?location%5Bdirectory%5D=%2Fother')[1]['data'];assert req('session/'+sid+'/prompt',dict(text='try client'))[0]==200
  msg=read();assert msg['params']['_meta']['ai.opencode/sessionID']==sid;reply(msg,{'content':[{'type':'text','text':'client result'}]});assert req('experimental/session/'+sid+'/wait',dict(test=True))[0]==204;assert req('session/'+sid+'/message')[1]['data'][-1]['text']=='done';print('ticket replay rejected, handshake, location isolation, session metadata, roundtrip passed');f.close();s.close()
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
