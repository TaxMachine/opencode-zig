import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
calls=[]
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));msg=body['messages'][-1];calls.append(msg);text='parent response' if 'background-result' in msg['content'] else 'child reply'
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=dict(content=text))])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];parent='session/'+sid;info=req('session',dict(parentID=sid,directory='/ignored'))[1]['data'];child='session/'+info['id'];assert info['parentID']==sid and info['location']['directory']==root
  def wait(path):assert req('experimental/'+path+'/wait',dict(test=True))[0]==204
  def run():
   assert req(child+'/prompt',dict(text='do task'))[0]==200;wait(child);wait(parent)
  run();assert len(calls)==2 and calls[1]['role']=='user' and 'child reply' in calls[1]['content'];msgs=req(parent+'/message')[1]['data'];assert msgs[0]['type']=='synthetic' and msgs[0]['metadata']['childID']==info['id'];print('child location, synthetic delivery, parent wake passed')
  assert req(parent+'/revert/stage',dict(messageID=msgs[0]['id']))[0]==200;run();assert len(calls)==3 and req(parent+'/inbox')[1]['data'][0]['type']=='synthetic';print('staged revert held notification')
  path=child+'/synthetic';data=dict(id='msg_note',text='test',metadata={'key':'private'},resume=False,delivery='queue');first=req(path,data);assert first[0]==200;assert req(path,dict(data,text='other'))==first;assert req(parent+'/synthetic',data)[0]==409 and req(child+'/prompt',data)[0]==409;print('pending retry and cross-type conflict passed')
  run();assert req(path,dict(data,text='different',delivery='steer'))==first;assert calls[-1]=={'role':'user','content':'test'};print('delivered retry retained queue mode and timestamp; metadata absent from model')
 finally:p.terminate();print(p.communicate()[1][:150]);server.shutdown()
