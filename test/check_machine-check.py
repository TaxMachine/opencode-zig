import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import tempfile
with tempfile.TemporaryDirectory(dir=TMP) as root:
 setup=(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace("':memory:'","root+'/db'").replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_CONFIG_CONTENT=json.dumps(dict(experimental=dict(machines=True))),ZIG_CHAT_URL="http://127.0.0.1:1",'))
 exec(setup)
 try:
  print(p.stderr.readline());sid=req('session',dict(directory=root))[1]['data']['id'];base='session/'+sid
  base='experimental/machine';invite=dict(name='devbox',reach=[dict(type='url',url='http://127.0.0.1:9000')]);assert req(base,dict(invite,name='local'))[0]==400
  def create():
   data=req(base,invite)[1]['data'];return json.loads(base64.urlsafe_b64decode(data['join'][7:]+'=='))
  first=create();second=create();assert first['secret']!=second['secret'] and first['home']==second['home'];assert req(base)[1]['data'][0]['status']['type']=='unpaired';print('invite rotation, name validation and inventory passed')
  ticket=req(base+'/file/ticket?path=devbox%3A%2Ffile%20one',dict(test=True))[1]['data']['url']
  def check(path):
   c=h.HTTPConnection('127.0.0.1',port,timeout=4);c.request('GET',path);r=c.getresponse();r.read();return r.status
  assert check(ticket)==503 and check(ticket.replace('one','two'))==401;print('path binding: offline 503, altered 401')
  p.terminate();p.wait();exec(setup);assert b'Listening' in p.stderr.readline();assert create()['home']==first['home'] and check(ticket)==401;print('home identity persisted; password change revoked ticket')
 finally:p.terminate();print(p.communicate()[1][:140])
