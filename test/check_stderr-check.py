import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
calls=[]
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));last=body['messages'][-1];calls.append(last)
  if last['content']=='go':msg=dict(tool_calls=[dict(id='call1',type='function',function=dict(name='bash',arguments=json.dumps(dict(command='printf main; printf issue >&2; exit 7'))))])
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
  assert req(base+'/background',dict(test=True))[0]==204
  assert req(base+'/prompt',dict(text='go'))[0]==200;until(b'session.execution.succeeded');result=json.loads(calls[-1]['content']);assert result['exitCode']==7 and result['stdout']=='main' and result['stderr']=='issue';print('separate output and exit status passed')
 finally:p.terminate();print(p.communicate()[1][:140]);server.shutdown()
