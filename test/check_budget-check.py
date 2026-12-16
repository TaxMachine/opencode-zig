import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import threading,http.server as hs
class Server(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  self.rfile.read(int(self.headers['Content-Length']));self.send_response(200);self.end_headers();self.wfile.write(b'{"usage":{"total_tokens":14},"choices":[{"message":{"content":"needs more work"}}]}')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Server);threading.Thread(target=server.serve_forever,daemon=True).start()
s=open(TESTDIR+'/check_check-goals.py').read().replace('"http://127.0.0.1:1"','"http://127.0.0.1:%d"%server.server_port');s=s[:s.index('  def act')]+'''  assert req(url,dict(action='create',objective='budget test',auto=True,token_budget=10))[0]==200
  assert req('session/'+sid+'/prompt',dict(text='go'))[0]==200
  assert req('experimental/session/'+sid+'/wait',dict(test=True))[0]==204
  state=req(url)[1];print('charged',state['tokens'],state['limit_reason']);assert state['tokens']==14 and state['state']==5
 finally:p.terminate();print(p.communicate()[1][:160]);server.shutdown()
''';exec(s)
