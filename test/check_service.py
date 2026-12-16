"""`opencode-zig serve --service` registers as the local background service the
way `opencode serve --service` does (cli/src/services/service-registration.ts),
so a client adopts it instead of spawning its own CLI."""
import base64,http.client as h,json,os,signal,socket,stat,subprocess as sp,tempfile,time
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
def free():
 with socket.socket() as s:s.bind(('127.0.0.1',0));return s.getsockname()[1]
class Service:
 def __init__(self,config=None,port=None,password=None):
  self.root=tempfile.mkdtemp(dir=TMP)
  for d in ('state','config/opencode','cache','data'):os.makedirs('/'.join([self.root,d]))
  self.config=self.root+'/config/opencode/service.json'
  if config is not None:open(self.config,'w').write(json.dumps(config))
  env=dict(HOME=self.root,XDG_STATE_HOME=self.root+'/state',XDG_CONFIG_HOME=self.root+'/config',XDG_CACHE_HOME=self.root+'/cache',XDG_DATA_HOME=self.root+'/data',ZIG_DB=self.root+'/sessions.db',OPENCODE_DISABLE_FREE_MODELS='1')
  if port:env['ZIG_PORT']=str(port)
  if password:env['ZIG_SERVER_PASSWORD']=password
  self.p=sp.Popen(['out/opencode-zig','serve','--service'],env=env,stdout=sp.DEVNULL,stderr=sp.PIPE)
  self.log=[]
  while True:
   line=self.p.stderr.readline()
   assert line,'server exited with %s: %s'%(self.p.poll(),self.log[-3:])
   self.log.append(line.decode().strip())
   assert not line.startswith(b'error'),self.log[-2:]
   if line.startswith(b'Registered'):break
  self.registration=self.root+'/state/opencode/service.json'
  self.info=json.load(open(self.registration))
  self.port=int(self.info['url'].rsplit(':',1)[1])
  self.auth={'Authorization':'Basic '+base64.b64encode(('opencode:'+self.info['password']).encode()).decode()}
 def get(self,path,auth=True):
  c=h.HTTPConnection('127.0.0.1',self.port,timeout=10);c.request('GET',path,headers=self.auth if auth else {});r=c.getresponse();raw=r.read();c.close()
  return r.status,json.loads(raw) if raw else None
 def exits(self,within=9):
  t=time.time()
  while self.p.poll() is None:
   if time.time()-t>within:return None
   time.sleep(0.1)
  return self.p.returncode
 def stop(self):
  if self.p.poll() is None:self.p.terminate();self.exits(5)
 def tmp_left(self):return [f for f in os.listdir(self.root+'/state/opencode') if f.endswith('.tmp')]
def read(path):return json.load(open(path))

print('1 config port, generated password saved to the config for `opencode service get password`')
a=Service(config={'port':free()})
try:
 assert [l.startswith('Listening') for l in a.log].index(True)<[l.startswith('Registered') for l in a.log].index(True)
 status,info=a.get('/api/info')
 # What a client's probe requires: the registration and /api/info agree.
 assert status==200 and info['version']==a.info['version'] and info['pid']==a.p.pid,(status,info.get('version'),a.info['version'])
 assert info['version']!='0.0.0-zig' and sorted(a.info)==['id','password','pid','url','version'],a.info['version']
 assert a.get('/api/info',auth=False)[0]==401
 assert a.info['url']=='http://127.0.0.1:%d'%a.port and len(a.info['id'])==64
 assert stat.S_IMODE(os.stat(a.registration).st_mode)==0o600 and stat.S_IMODE(os.stat(a.config).st_mode)==0o600
 saved=read(a.config)
 assert saved['port']==a.port and saved['password']==a.info['password'] and len(a.info['password'])==64,saved.keys()
 assert a.tmp_left()==[]
 print('   registered %s, /api/info version %s pid match, both files 0600'%(a.info['url'],info['version']))
 other=dict(a.info,id='0'*64,pid=a.p.pid+1)
 open(a.registration,'w').write(json.dumps(other))
 assert a.exits()==0,'service did not step down after being replaced'
 print('2 a registration that names another process makes the service step down (exit 0) within 9 s')
finally:a.stop()

print('3 the environment beats the config: port and password')
k='f'*64;y=free();x=free()
b=Service(config={'port':x,'password':k},port=y,password='e'*64)
try:
 assert b.port==y and b.info['password']=='e'*64 and b.get('/api/info')[0]==200
 assert read(b.config)=={'port':x,'password':k},read(b.config)
 print('   listening on the env port %d with the env password; config file untouched'%y)
finally:b.stop()

print('4 a password from the config is used as is; SIGTERM removes the registration')
c=Service(config={'port':free(),'password':k})
try:
 assert c.info['password']==k and os.path.exists(c.registration)
 c.p.send_signal(signal.SIGTERM)
 assert c.exits()==0,'exit %s'%c.p.returncode
 assert not os.path.exists(c.registration) and c.tmp_left()==[]
 assert os.path.exists(c.config)
 print('   exit 0, registration removed, config kept')
finally:c.stop()
print('service registration: 4 of 4 scenarios passed')
