import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile,pathlib
with tempfile.TemporaryDirectory(dir=TMP) as root:
 d=pathlib.Path(root)/'.opencode/skills/demo';d.mkdir(parents=True);(d/'SKILL.md').write_text('---\nname: demo\ndescription: test skill\n---\nRun it');(d/'guide.txt').write_text('docs')
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CHAT_URL="http://127.0.0.1:1",OPENCODE_CONFIG_CONTENT=\'{"experimental":{"env_secrets":true}}\','))
 try:
  print(p.stderr.readline());assert req('skill')[1]['data'][0]['content']=='Run it';assert req('experimental/flag')[1]['data']['env_secrets']
  def send(method,path,body=None):
   c=h.HTTPConnection('127.0.0.1',port,timeout=5);c.request(method,'/api/'+path,json.dumps(body) if body else None,headers);r=c.getresponse();data=r.read();c.close();return r.status,data
  assert send('GET','experimental/skill/demo/file/guide.txt')==(200,b'docs');assert send('GET','experimental/skill/demo/file/%2e%2e/other')[0]==400
  path='experimental/secret';ids=[]
  for v in ['fake-test-1','fake-test-2']:
   status,body=send('PUT',path,dict(name='MY_TEST',scope='project',projectID='prj_test',value=v));assert status==200 and b'fake-test' not in body,(status,body);ids.append(json.loads(body)['data']['id'])
  assert ids[0]==ids[1];assert b'fake-test' not in send('GET',path)[1];assert not req(path+'?projectID=other')[1]['data'];assert send('DELETE',path+'?name=MY_TEST&scope=project&projectID=prj_test')[0]==204;assert not req(path)[1]['data'];print('skills, traversal rejection, flags, scoped secret rotation and deletion passed')
 finally:p.terminate();print(p.communicate()[1][:160])
