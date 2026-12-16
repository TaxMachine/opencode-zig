import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
calls=[]
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));msg=body['messages'][-1];calls.append(body["messages"]);text='parent response' if 'background-result' in msg['content'] else 'child reply'
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=dict(content=text))])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps(dict(commands=dict(sample=dict(template="First $1 rest $2 raw $ARGUMENTS",subagent=True,model="local/local",agent="review")),default_agent="build",agents=dict(review=dict(system="test review",permissions=[dict(action="read",resource="*",effect="deny")])))),ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id']
  base='session/'+sid; entries='experimental/'+base+'/instructions/entries';url='/api/'+entries+'/demo'
  def change(method,value=None,path=url):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request(method,path,json.dumps({'value':value}),headers);r=c.getresponse();raw=r.read();c.close();return r.status
  def run():
   assert req(base+'/prompt',dict(text='go'))[0]==200;assert req('experimental/'+base+'/wait',dict(test=True))[0]==204;return calls[-1][0]['content']
  assert any(v['name']=='sample' for v in req('command')[1]['data'])
  assert req(base+'/command',dict(name='sample',text='"one two" three four'))[0]==204
  children=req('session?parentID='+sid)[1]['data'];assert len(children)==1
  for target in (children[0]['id'],sid):assert req('experimental/session/'+target+'/wait',dict(test=True))[0]==204
  assert calls[0][0]['content']=='test review' and 'background-result' in calls[1][-1]['content'];print('subagent command selected agent, inherited location, delivered result')
 finally:p.terminate();print(p.communicate()[1][:150]);server.shutdown()
