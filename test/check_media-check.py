"""A picture a tool reads must reach the desktop as a file part and the model
as an attached image, exactly like the original's file content items."""
import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,json,http.client as h,base64
bodies=[]
png64='iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='
class Handler(hs.BaseHTTPRequestHandler):
 def log_message(self,*a):pass
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));bodies.append(body)
  tools=[m for m in body['messages'] if m['role']=='tool']
  if not tools:
   msg=dict(tool_calls=[dict(id='call0',type='function',function=dict(name='read',arguments=json.dumps(dict(path='shot.png'))))])
  else:
   msg=dict(content='done')
  self.send_response(200);self.end_headers()
  self.wfile.write(json.dumps(dict(choices=[dict(message=msg)])).encode())
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 open(root+'/shot.png','wb').write(base64.b64decode(png64))
 cfg=json.dumps({"permissions":[dict(action="*",resource="*",effect="allow")]})
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT='+json.dumps(cfg)+',ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port,'))
 try:
  line=p.stderr.readline()
  while line and not line.startswith(b'Listening'):line=p.stderr.readline()
  sid=req('session',{'directory':root})[1]['data']['id'];base='session/'+sid
  assert req(base+'/prompt',dict(text='look at the picture'))[0]==200
  assert req('experimental/'+base+'/wait',dict(test=True))[0]==204
  assert len(bodies)>=2,'provider never saw the follow-up request'
  final=bodies[-1]
  # The tool result travels as text; the raw base64 never rides the tool message again.
  tool_msgs=[m for m in final['messages'] if m['role']=='tool']
  assert len(tool_msgs)==1 and 'successfully' in tool_msgs[0]['content'],tool_msgs
  assert png64 not in json.dumps(tool_msgs),'raw image bytes left in the tool message'
  # The image rides a user message as an image_url part, like the original.
  images=[p for m in final['messages'] if m['role']=='user' for p in (m['content'] if isinstance(m['content'],list) else []) if p.get('type')=='image_url']
  assert len(images)==1 and images[0]['image_url']['url']=='data:image/png;base64,'+png64,images
  # The desktop sees a file content item in the tool state.
  parts=req(base+'/message')[1]['data']
  tool_parts=[p for m in parts if m['type']=='assistant' for p in m['content'] if p['type']=='tool']
  items=[c for p in tool_parts for c in (p['state']['content'] if isinstance(p['state']['content'],list) else [])]
  files=[c for c in items if c.get('type')=='file']
  assert len(files)==1 and files[0]['mime']=='image/png' and files[0]['uri']=='data:image/png;base64,'+png64 and files[0]['name']=='shot.png',files
  texts=[c['text'] for c in items if c.get('type')=='text']
  assert any('successfully' in t for t in texts) and not any(png64 in t for t in texts),texts
  # The context report counts the picture and reads its size from the header.
  data=req('experimental/'+base+'/context/usage')[1]['data']
  assert data['media']['count']==1 and data['media']['bytes']==round(len(png64)*0.75),data['media']
  assert data['media'].get('dims')==[{'width':1,'height':1,'mime':'image/png'}],data['media']
  assert any(b['id']=='media' and b['items'][0]['label']=='shot.png' for b in data['buckets']),data['buckets']
  print('tool image: file part in state, image_url on the request, media in the context report')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
