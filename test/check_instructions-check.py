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
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id']
  base='session/'+sid; entries='experimental/'+base+'/instructions/entries';url='/api/'+entries+'/demo'
  def change(method,value=None,path=url):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request(method,path,json.dumps({'value':value}),headers);r=c.getresponse();raw=r.read();c.close();return r.status
  def run():
   assert req(base+'/prompt',dict(text='go'))[0]==200;assert req('experimental/'+base+'/wait',dict(test=True))[0]==204;return chr(10).join(str(x.get('content')) for x in calls[-1])
  assert change('PUT',{'k':1})==204;assert req(entries)[1]['data']==[dict(key='demo',value={'k':1})];assert 'context key="demo"' in run()
  assert change('PUT','new')==204 and 'supersedes' in run();assert 'supersedes' not in run();assert change('DELETE')==204 and 'no longer applies' in run();assert calls[-1][-1]['content']=='go';print('create, list, update, unchanged, remove and one-time notice passed')
  assert change('PUT','x'*262144)==413;assert change('PUT',1,url+'/bad')==400;print('size limit and invalid keys rejected')
 finally:p.terminate();print(p.communicate()[1][:150]);server.shutdown()
