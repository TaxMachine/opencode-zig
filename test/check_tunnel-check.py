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
  tid=rpc('open',target=target)[1]['output'];peer,_=listener.accept();peer.settimeout(4);data=bytes(range(256))*256
  assert rpc('write',tunnelID=tid,data=base64.b64encode(data).decode(),end=True)[0]==204;assert peer.recv(len(data),socket.MSG_WAITALL)==data and peer.recv(1)==b'';peer.sendall(b'hello');peer.shutdown(socket.SHUT_WR)
  assert rpc('read',tunnelID=tid)[1]['output']==dict(data='aGVsbG8=',eof=False);assert rpc('read',tunnelID=tid)[1]['output']['eof'];print('tunnel grants, self-port refusal, 64 KiB write, half-close, read and EOF passed')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
