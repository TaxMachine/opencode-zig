import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,tempfile,threading,time,json,os
from datetime import datetime,timezone
def ms(iso):return int(datetime.fromisoformat(iso).timestamp()*1000)
mode={'budgets':'ok','go':'ok','delay':0}
seen=[]
class Console(hs.BaseHTTPRequestHandler):
 def reply(self,status,out):
  if mode['delay']:time.sleep(mode['delay'])
  body=json.dumps(out).encode();self.send_response(status);self.send_header('Content-Type','application/json');self.end_headers();self.wfile.write(body)
 def do_POST(self):
  d=json.loads(self.rfile.read(int(self.headers['Content-Length'])))
  if self.path.endswith('/code'):out=dict(device_code='private-code',user_code='123',verification_uri_complete='https://example.org/test',expires_in=60,interval=1)
  else:out=dict(access_token='temporary',refresh_token='first',expires_in=3600)
  self.reply(200,out)
 def do_GET(self):
  seen.append((self.path,self.headers.get('x-org-id'),self.headers.get('x-opencode-org-id'),self.headers.get('Authorization')))
  if self.path=='/api/orgs':return self.reply(200,[dict(id='org_b',name='Zeta'),dict(id='org_a',name='Alpha')])
  if self.path=='/api/policies/current-budgets':
   assert self.headers['x-org-id']=='org_a' and self.headers['Authorization']=='Bearer temporary'
   if mode['budgets']=='403':return self.reply(403,dict(message='refused'))
   if mode['budgets']=='down':return self.reply(500,dict(message='down'))
   return self.reply(200,[dict(ruleID='rule_1',limitDollars=10,spentDollars=2.5,scope='each',per='model',coverage='models',models=[dict(providerID='opencode',modelID='m',name='M',spentDollars=1.25)],vendors=[dict(id='v',name='Vendor')],inputPriceAtLeast=0.5,picked=True,shared=False,resetsAt='2026-12-20T00:00:00.000Z')])
  if self.path=='/zen/go/v1/usage':
   assert self.headers['x-opencode-org-id']=='org_a'
   meter=dict(status='ok',percent=12.5,resetsAt='2026-12-31T05:00:00+02:00');limit=dict(status='rate-limited',percent=100,resetsAt='2026-12-27T00:00:00Z')
   if mode['go']=='403':return self.reply(403,dict(message='no go'))
   return self.reply(200,dict(usage=dict(rolling=meter,weekly=limit,monthly=meter)))
  self.reply(404,{})
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Console);threading.Thread(target=server.serve_forever,daemon=True).start()
with tempfile.TemporaryDirectory(dir=TMP) as root:
 url='http://127.0.0.1:%d'%server.server_port
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,ZIG_CONSOLE_URL=url,OPENCODE_DISABLE_MODELS_FETCH="1",ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  assert b'Listening' in p.stderr.readline();path='experimental/usage/limits'
  assert req(path)[1]==dict(location=dict(directory=root),data=None);print('signed out -> null workspace')
  base='integration/opencode/connect/oauth';attempt=base+'/'+req(base,dict(methodID='device'))[1]['data']['attemptID'];time.sleep(1.1);assert req(attempt)[1]['data']['status']=='complete'
  # verify the credential now carries the org, and that /api/integration never leaks it or the token
  listed=req('integration/opencode')[1];assert 'temporary' not in json.dumps(listed)
  data=req(path)[1]['data'];w=data['workspace']
  assert w['id']=='org_a' and w['name']=='org_a' and w['usageURL']==url+'/org_a/activity/overview';assert data['go']==dict(rolling=dict(percent=12.5,limited=False,resetsAt=ms('2026-12-31T05:00:00+02:00')),weekly=dict(percent=100,limited=True,resetsAt=ms('2026-12-27T00:00:00Z')),monthly=dict(percent=12.5,limited=False,resetsAt=ms('2026-12-31T05:00:00+02:00'))),data['go']
  b=data['budgets'];assert len(b)==1 and b[0]['id']=='rule_1' and b[0]['limit']==10 and b[0]['spent']==2.5 and b[0]['resetsAt']==ms('2026-12-20T00:00:00.000Z') and b[0]['vendors']==['Vendor'] and b[0]['models'][0]['spent']==1.25 and 'go' in data
  print('device sign-in resolved org; go meters, timezone, budgets mapped')
  mode['go']='403';mode['budgets']='403';data=req(path)[1]['data'];assert 'go' not in data and data['budgets']==[];print('documented 403s -> no go, empty budgets')
  mode['budgets']='down';status,body=req(path);assert status==503;print('console outage -> 503')
  mode['budgets']='ok';mode['delay']=1.5;t=time.time();c=h.HTTPConnection('127.0.0.1',port,timeout=8);c.request('GET','/api/'+path,headers=headers)
  fast=h.HTTPConnection('127.0.0.1',port,timeout=3);fast.request('GET','/api/info',headers=headers);assert fast.getresponse().status==200;elapsed=time.time()-t;r=c.getresponse();assert r.status==200 and time.time()-t>1.4
  mode['delay']=0;print('slow console: /api/info answered in %.2fs while limits took %.2fs'%(elapsed,time.time()-t))
  mode['budgets']='ok'
  assert len(seen)>=5 and all(s[1] is None for s in seen if s[0]=='/api/orgs');print('org scope headers only on workspace calls')
 finally:p.terminate();print(p.communicate()[1][:160]);server.shutdown()
