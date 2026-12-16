import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,threading,http.server as hs,json,os
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  d=self.rfile.read(int(self.headers['Content-Length']));assert self.headers['Authorization']=='Bearer test'
  if self.path.endswith('transcriptions'):
   assert b'\x00\xffABC' in d and b'whisper' in d;out=b'{"text":"hello","language":"en"}'
  elif self.path.endswith('client_secrets'):
   assert json.loads(d)['session']['model']=='live';out=b'{"value":"short-lived","expires_at":9999}'
  else:assert b'offer' in d and b'live' in d;out=b'answer'
  self.send_response(200);self.end_headers();self.wfile.write(out)
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 config=dict(providers=dict(test=dict(settings=dict(baseURL='http://127.0.0.1:%d/v1'%server.server_port,apiKey='test'),models=dict(whisper=dict(type='transcription'),live=dict(type='realtime')))))
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT=json.dumps(config),'))
 try:
  for line in p.stderr:
   if b'Listening' in line:break
  assert req('model?types=transcription')[1]['data'][0]['id']=='whisper';assert req('experimental/voice/models')[1]['data']['models'][0]['model']=='test/live'
  assert req('experimental/generate/transcription',dict(model=dict(id='whisper',providerID='test'),audio=dict(data='AP9BQkM=',mime='audio/wav')))[1]['data']['text']=='hello';print('multipart transcription OK')
  for mode in ['webrtc','websocket']:
   d=req('experimental/voice/session',dict(model='test/live',transport=dict(type=mode,sdp='offer')))[1]['data']['transport'];assert d['type']==mode and (d.get('sdp')=='answer' or d.get('token')=='short-lived');print(mode,'negotiation OK')
 finally:p.terminate();print(p.communicate()[1][:140]);server.shutdown()
