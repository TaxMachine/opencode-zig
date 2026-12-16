"""Opt-in soak: two sessions of N turns each, with a tool call in every turn.

    python3 packages/server-zig/test/soak.py          200 turns per session x3
    SOAK_N=20 python3 packages/server-zig/test/soak.py

Checks that a long session stays correct (every turn completes) and that memory
plateaus: anonymous memory may grow while SQLite's page cache fills, but the
memory must be flat from the second session on. Not part of test/run.sh.
"""
import tempfile,threading,http.server as hs,time,os,re
turns=0
class Provider(hs.BaseHTTPRequestHandler):
 def do_POST(self):
  global turns
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));last=body['messages'][-1]
  if last['role']=='user':msg=dict(tool_calls=[dict(id='call_%d'%turns,type='function',function=dict(name='read',arguments=json.dumps(dict(path='note.txt'))))])
  else:
   turns+=1;assert 'soak line' in last['content'];msg=dict(content='done %d'%turns)
  self.send_response(200);self.end_headers();self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Provider);threading.Thread(target=server.serve_forever,daemon=True).start()
def rss(pid):
 st=dict(re.findall(r'(VmRSS|RssAnon):\s+(\d+)',open('/proc/%d/status'%pid).read()));return int(st['VmRSS']),int(st['RssAnon'])
with tempfile.TemporaryDirectory(dir='/tmp/opencode') as root:
 open(root+'/note.txt','w').write('soak line one\nsoak line two\n')
 exec(open('test/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace("':memory:'","root+'/db'").replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:%d",OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="read",resource="*",effect="allow")]}),'%server.server_port,))
 try:
  assert b'Listening' in p.stderr.readline();sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid
  def session(n):
   global turns
   base='session/'+req('session',dict(directory=root))[1]['data']['id']
   assert req(base+'/prompt',dict(text='begin'))[0]==200;assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
   out=[(0,)+rss(p.pid)]
   for k in range(2,n+1):
    assert req(base+'/prompt',dict(text='turn %d'%k))[0]==200
    assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
    if k%100==0:out.append((k,)+rss(p.pid))
   if out[-1][0]!=n:out.append((n,)+rss(p.pid))
   return out
  start=time.time();N=int(os.environ.get('SOAK_N','200'))
  blocks=[session(N) for _ in range(int(os.environ.get('SOAK_SESSIONS','3')))];first,second=blocks[0],blocks[1];elapsed=time.time()-start
  turns=N*2
  req('session')[1]
  for label,block in [(('session %d'%(k+1)),b) for k,b in enumerate(blocks)]:
   for t in block:print('  %s after %3d turns: VmRSS %d kB, RssAnon %d kB'%((label,)+t))
  step=lambda b:b[-1][2]-b[0][2]
  print('anonymous growth: first %d turns %+d kB, next %d turns %+d kB'%(N,step(first),N,step(second)))
  print('sessions after the second added %+d kB in total; %.0f ms/turn over %d turns'%(blocks[-1][-1][2]-first[-1][2]-step(second),elapsed/(N*len(blocks))*1000,N*len(blocks)))
  print('database on disk: %d kB'%(os.path.getsize(root+'/db')//1024))
  # A few pages of one-time settling after the cache fills are fine; growth
  # that continues turn after turn is not.
  settled=blocks[1][-1][2]
  assert blocks[-1][-1][2]==settled,'anonymous memory grew %+d kB over %d further turns'%(blocks[-1][-1][2]-settled,N*(len(blocks)-2))
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
