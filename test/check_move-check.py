import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
calls=[]
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));last=body['messages'][-1];calls.append(last)
  if last['content']=='go':msg=dict(tool_calls=[dict(id='call1',type='function',function=dict(name='bash',arguments=json.dumps(dict(command='sleep 1; printf finished'))))])
  else:msg=dict(content='ack')
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="bash",resource="*",effect="allow")]}),ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid;c=h.HTTPConnection('127.0.0.1',port,timeout=6);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
  def until(kind):
   for line in r:
    if kind in line:return
  new=root+'/new';os.mkdir(new)
  assert req(base+'/move',dict(directory='relative'))[0]==400
  assert req(base+'/prompt',dict(text='go'))[0]==200;until(b'session.shell.started');assert req(base+'/move',dict(directory=new,delivery='queue'))[0]==204
  assert req(base)[1]['data']['location']['directory']==root;assert req(base+'/inbox')[1]['data'][0]['type']=='move'
  until(b'session.moved');assert req(base)[1]['data']['location']['directory']==new and len(calls)==2;print('queued move delivered after tool continuation; no extra call')
  assert req(base+'/move',dict(directory=root))[0]==204 and req(base)[1]['data']['location']['directory']==root;print('idle move passed')
 finally:p.terminate();print(p.communicate()[1][:140]);server.shutdown()
