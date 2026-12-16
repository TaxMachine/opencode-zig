import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 setup=(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace("':memory:'","root+'/db'").replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps(dict(mcp=dict(servers=dict(demo=dict(type="remote",url="https://example.invalid/api/integration-gateway/demo/mcp?private=hidden",oauth=False,headers=dict(Authorization="hidden"),protocol="2026-07-28"),local=dict(type="local",command=["hidden"]))))),ZIG_CHAT_URL="http://127.0.0.1:1",'))
 exec(setup)
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid
  config=req('config')[1];servers=config[0]['info']['mcp']['servers'];assert servers['demo']==dict(type='remote',url='https://example.invalid/api/integration-gateway/demo/mcp',oauth=False,protocol='2026-07-28');assert 'hidden' not in str(servers);print('gateway endpoint and protocol visible; headers, query, local args omitted')
  def patch(data):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request('PATCH','/api/experimental/config',json.dumps(data),headers);r=c.getresponse();r.read();return r.status
  assert patch(dict(shell='/bin/sh',agents=dict(build=dict(model='local/local')),experimental=dict(mcp_apps=True)))==204
  assert req('agent/build')[1]['data']['model']['id']=='local';assert req('config')[1][0]['info']['shell']=='/bin/sh';assert patch(dict(experimental=dict(mcp_apps=1)))==400
  p.terminate();p.wait();exec(setup);assert b'Listening' in p.stderr.readline();assert req('experimental/flag')[1]['data']['mcp_apps'];assert patch(dict(shell=None))==204;assert 'shell' not in req('config')[1][0]['info'];print('config patch, validation, persistence and removal passed')
 finally:p.terminate();print(p.communicate()[1][:140])
