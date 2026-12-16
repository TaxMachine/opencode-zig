import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
calls=[]
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));msg=body['messages'][-1];calls.append(body["messages"]);text='parent response' if 'background-result' in msg['content'] else 'child reply'
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=dict(content=text))],usage=dict(prompt_tokens=100,completion_tokens=7,prompt_tokens_details=dict(cached_tokens=30)))).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id']
  base='session/'+sid; entries='experimental/'+base+'/instructions/entries';url='/api/'+entries+'/demo'
  def change(method,value=None,path=url):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request(method,path,json.dumps({'value':value}),headers);r=c.getresponse();raw=r.read();c.close();return r.status
  def run():
   assert req(base+'/prompt',dict(text='go'))[0]==200;assert req('experimental/'+base+'/wait',dict(test=True))[0]==204;return calls[-1][0]['content']
  run();url='experimental/'+base+'/export';print(req(url)[0],req(base+'/message')[0]);data=req(url)[1]['data'];assert len(data['messages'])==2
  clean=req(url+'?sanitize=true')[1]['data'];assert root not in str(clean) and 'child reply' not in str(clean);print('sanitized export passed')
  target='experimental/session/import';assert req(target,data)[0]==409;data['info']['id']='ses_import';assert req(target,data)[0]==409;assert req('session/ses_import')[0]==404
  for n,msg in enumerate(data['messages']):msg['id']='msg_import'+str(n)
  assert req(target,data)[0]==200;assert len(req('session/ses_import/message')[1]['data'])==2;print('duplicate rejection, rollback, import passed');base='session/ses_import';run();assert len(calls[-1])==3;print('continued imported session passed')
 finally:p.terminate();print(p.communicate()[1][:150]);server.shutdown()
