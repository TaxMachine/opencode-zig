import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,sys
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps(dict(experimental=dict(mcp_apps=True),permissions=[dict(action="demo_*",resource="*",effect="ask")])),ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  assert b'Listening' in p.stderr.readline();sid=req('session',dict(directory=root))[1]['data']['id'];path='experimental/mcp/demo'
  code='''import sys,json
for line in sys.stdin:
 d=json.loads(line)
 if 'id' not in d:continue
 m=d['method'];p=d.get('params',{})
 if m=='initialize':result=dict(protocolVersion='2025-11-25',capabilities=dict(resources={}))
 elif m=='resources/list':result=dict(resources=[dict(name='B',uri='ui://b')]) if 'cursor' in p else dict(resources=[dict(name='A',uri='ui://a')],nextCursor='2')
 elif m=='resources/templates/list':result=dict(resourceTemplates=[dict(name='T',uriTemplate='ui://{id}')])
 elif m=='resources/read':result=dict(contents=[dict(uri=p['uri'],text='fixture')])
 elif m=='tools/list':result=dict(tools=[dict(name='echo'),dict(name='hidden',_meta=dict(ui=dict(visibility=['model'])))])
 elif m=='tools/call':result=dict(content=[dict(type='text',text=p['_meta']['ai.opencode/sessionID'])])
 print(json.dumps(dict(jsonrpc='2.0',result=result,id=d['id'])),flush=True)'''
  def change(method):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request(method,'/api/'+path,json.dumps(dict(config=dict(type='local',command=[sys.executable,'-c',code],protocol='legacy'))),headers);r=c.getresponse();r.read();return r.status
  assert change('PUT')==204
  assert req(path+'/app/resource',dict(sessionID=sid,uri='ui://a'))[1]['data']['contents'][0]['type']=='text'
  items=req('mcp/resource')[1]['data'];assert len(items['resources'])==2 and items['templates'][0]['server']=='demo';print('runtime add, UI read, paginated resources + templates passed')
  assert req(path+'/app/call',dict(sessionID=sid,name='hidden'))[0]==403
  stream=h.HTTPConnection('127.0.0.1',port,timeout=5);stream.request('GET','/api/event',headers=headers);events=stream.getresponse();events.readline()
  for decision in ['reject','once']:
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('POST','/api/'+path+'/app/call',json.dumps(dict(sessionID=sid,name='echo')),headers)
   for line in events:
    if b'permission.asked' in line:
     ask=json.loads(line[6:])['data'];assert ask['action']=='demo_echo' and ask['metadata']['app'];break
   assert change('DELETE')==409
   assert req('session/'+sid+'/permission/'+ask['id']+'/reply',dict(decision=decision))[0]==204
   r=c.getresponse();result=json.loads(r.read());assert r.status==(403 if decision=='reject' else 200)
   if decision=='once':assert result['data']['content'][0]['text']==sid
  print('permission reject, once, pending removal conflict, slot release passed')
  assert change('DELETE')==204 and req('mcp')[1]['data']==[];print('tool visibility, session metadata, removal passed')
 finally:p.terminate();print(p.communicate()[1][:150])
