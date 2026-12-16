import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs
records=[]
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  d=json.loads(self.rfile.read(int(self.headers['Content-Length'])));records.append(d);self.send_response(200);self.end_headers();self.wfile.write(json.dumps({'choices':[{'message':{'content':'summary' if len(records)==2 else 'answer'}}]}).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d/chat"%server.server_port,'))
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];url='session/'+sid
  for op,payload in [('prompt',{'text':'original'}),('compact',{'delivery':'queue'}),('prompt',{'text':'followup'})]:
   assert req(url+'/'+op,payload)[0]==200;assert req('experimental/'+url+'/wait',{'test':True})[0]==204
  print('requests',len(records),'tools during summary', 'tools' in records[1]);print('final window',records[-1]['messages']);print('history',[x['type'] for x in req(url+'/message')[1]['data']]);assert [x['content'] for x in records[-1]['messages'][1:]]==['summary','followup'] and records[-1]['messages'][0]['content'].startswith('You are an AI agent running in OpenCode')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
