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
  run();ctx='experimental/'+base+'/context/';data=req(ctx+'usage?topItems=1')[1]['data'];assert data['window']['measured']==100 and data['window']['lastOutput']==7;assert data['cache']['last']['cacheRead']==30 and data['cache']['last']['input']==70;assert all(len(b['items'])<=1 for b in data['buckets']);assert req(ctx+'usage?topItems=51')[0]==400
  stats=req("experimental/session/stats?timezone=America%2FNew_York&tools=detail")[1];print(stats);assert stats["data"]["steps"]==1 and stats["data"]["tokens"]["input"]==70
  parts=req(ctx+'raw?includePrompt=true')[1]['data']['parts'];assert any('text' in p for p in parts if p['slot']=='tools') and all('text' not in p for p in parts if p['slot']=='messages');print('usage: 100 prompt, 30 cached, 7 output; topItems and redaction passed')
 finally:p.terminate();print(p.communicate()[1][:150]);server.shutdown()
