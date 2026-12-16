import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile, threading,http.server as hs
class Handler(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  d=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  assert len(d['messages'])==1 and 'tools' not in d
  self.send_response(200);self.end_headers();self.wfile.write(b'data: {"choices":[{"delta":{"content":"hello"},"finish_reason":"stop"}]}\n\n')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d/chat"%server.server_port,'))
 try:
  print(p.stderr.readline());print(req('experimental/generate/text',{'prompt':'hi'}));assert req('experimental/generate',{'prompt':'hi'})==(200,{'data':{'text':'hello'}});assert req('session')[1]['data']==[];print('stateless aliases: zero sessions')
 finally:p.terminate();print(p.communicate()[1][:130]);server.shutdown()
