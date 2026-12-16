import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import threading,http.server as hs
class Server(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  self.rfile.read(int(self.headers['Content-Length']));self.send_response(200);self.end_headers();self.wfile.write(b'{"choices":[{"message":{"content":"needs more work"}}]}')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Server);threading.Thread(target=server.serve_forever,daemon=True).start()
s=open(TESTDIR+'/check_check-goals.py').read().replace('"http://127.0.0.1:1"','"http://127.0.0.1:%d"%server.server_port');s=s[:s.index('  def act')]+'''  assert req('session/'+sid+'/command',dict(name='goal',text='sample objective'))[0]==200
  ends=0
  for _ in range(100):
   if b'session.step.ended' in r.readline():ends+=1
   if ends==3:break
  state=req(url)[1];print('auto turns',state['used'],'state',state['state']);assert state['used']==2 and state['state']==2
 finally:p.terminate();print(p.communicate()[1][:160]);server.shutdown()
''';exec(s)
