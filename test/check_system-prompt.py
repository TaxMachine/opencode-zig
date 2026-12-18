"""System prompts must be byte-exact with the original's prompt files: the base
prompt, the model-family fragments and the combine rules they apply."""
import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import http.server as hs,threading,tempfile,json,http.client as h,re
bodies=[]
class Handler(hs.BaseHTTPRequestHandler):
 def log_message(self,*a):pass
 def do_POST(self):
  body=json.loads(self.rfile.read(int(self.headers['Content-Length'])));bodies.append(body)
  self.send_response(200);self.end_headers()
  self.wfile.write(b'data: '+json.dumps(dict(choices=[dict(delta=dict(content='ok'),finish_reason='stop')])).encode()+b'\n\n')
server=hs.ThreadingHTTPServer(('127.0.0.1',0),Handler);threading.Thread(target=server.serve_forever,daemon=True).start()
src=open(TESTDIR+'/../src/session/agent.zig').read()
def guidance_line(name):
 block=re.search(r'offers\(names, "%s"\)\) \{\n(.*?)\n    \}'%name,src,re.S).group(1)
 return re.search(r'append\(a, "((?:[^"\\]|\\.)*)"\);',block).group(1).replace('\\"','"').replace('\\\\','\\')
reasoning=dict(supported=False)
models={mid:dict(package='chat-completions',capabilities=dict(reasoning=reasoning),**({'family':fam} if fam else {})) for mid,fam in [
 ('gpt-probe',None),('claude-probe',None),('trinity-probe',None),('kimi-probe','kimi'),('muse-ember-probe',None),('muse-probe',None),('plain-probe',None)]}
cfg=dict(providers=dict(fixture=dict(settings=dict(baseURL='http://127.0.0.1:%d/v1'%server.server_port,apiKey='demo'),models=models)))
promptdir=TESTDIR+'/../src/session/'
def render(template,names):
 lines=[]
 if 'shell' in names:
  lines.append("- Prefer dedicated tools over shell commands; fall back to the shell when a tool cannot do what you need.")
  lines.append('- Do not chain shell commands with separators like `echo "====";` or `printf \'---\'`; the output becomes noisy in a way that makes the user\'s side of the conversation worse.')
 if 'write' in names:
  lines.append("- Use the write tool to create files or completely replace their content. Prefer using the edit tool for targeted changes.")
 if 'edit' in names:
  lines.append("- Use the edit tool for targeted changes to existing text files. It replaces the exact text in `oldString` with `newString`, and the values must differ. By default, `oldString` must occur exactly once. If it occurs multiple times, include more surrounding context to make it unique or set `replaceAll` to true to replace every occurrence.")
 if 'question' in names:
  lines.append("- When a decision or clarification genuinely needs the user's input, including at the end of a turn (such as choosing a direction, picking between plan options, or confirming an action that needs approval), use the `question` tool instead of asking in plain text. Do not ask unnecessary questions that you can resolve from the codebase or context.")
 # The original has no skill tool; this backend's own skill plugin adds one.
 if 'skill_manage' in names:
  lines.append(guidance_line('skill_manage'))
 return template.replace('${OPENCODE_TOOL_GUIDANCE}','\n'.join(lines))
def combine(text,rendered,mode):
 if mode=='override':return rendered
 if mode=='append':return text+'\n\n'+rendered
 newline=text.find('\n')
 if newline==-1:return text+'\n\n'+rendered
 head=text[:newline];tail=text[newline+1:].lstrip('\n')
 if not tail:return head+'\n\n'+rendered
 return head+'\n\n'+rendered.rstrip()+'\n\n'+tail
def expected(model_id,names,fragments):
 text=render(open(promptdir+'system.txt').read(),names)
 for fragment,mode in fragments:
  if fragment:text=combine(text,render(open(promptdir+fragment).read(),names),mode)
 return text
def astra_fragment(mid):
 low=mid.lower()
 if 'gpt-astra-latest' in low:return 'gpt-astra-6.3.txt','override'
 if any(p in low for p in ['gpt-6.2','gpt-6-2','gpt-62','gpt-latest','gpt-sol-latest','gpt-terra-latest']):return 'gpt-6.2.txt','override'
 if 'gpt' not in low:return None,None
 if 'astra' not in low:return 'gpt.txt','override'
 return 'gpt-astra.txt','override'
def system_of(mid):
 bodies.clear()
 sid=req('session',dict(model=dict(providerID='fixture',id=mid)))[1]['data']['id']
 c=h.HTTPConnection('127.0.0.1',port,timeout=8);c.request('GET','/api/event',headers=headers);r=c.getresponse();r.readline()
 assert req('session/'+sid+'/prompt',dict(text='probe'))[0]==200
 for _ in range(200):
  line=r.readline()
  if b'session.step.ended' in line:break
  if b'session.step.failed' in line:raise ValueError(line)
 c.close()
 body=bodies[-1];names=[t['function']['name'] for t in body.get('tools',[])]
 system=[m for m in body['messages'] if m['role']=='system'][0]['content']
 # The original's rule order: OpenAI, Anthropic, Arcee, Meta (ember then muse), Kimi.
 rules=[];fragment,mode=astra_fragment(mid)
 if fragment:rules.append((fragment,mode))
 if mid.startswith('claude'):rules.append(('anthropic.txt','append'))
 if mid.startswith('trinity'):rules.append(('trinity.txt','override'))
 if 'muse-ember' in mid:rules.append(('meta-ember.txt','after-first-line'))
 if 'muse' in mid:rules.append(('meta.txt','append'))
 if mid.startswith('kimi'):rules.append(('kimi.txt','append'))
 return system,expected(mid,names,rules)
with tempfile.TemporaryDirectory(dir=TMP) as root:
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=root,OPENCODE_DISABLE_FREE_MODELS="1",OPENCODE_CONFIG_CONTENT=json.dumps(cfg),'))
 try:
  line=p.stderr.readline()
  while line and not line.startswith(b'Listening'):line=p.stderr.readline()
  for mid in ['plain-probe','gpt-probe','claude-probe','trinity-probe','kimi-probe','muse-probe','muse-ember-probe']:
   system,want=system_of(mid)
   assert system.startswith(want+'\n'),mid+': prompt does not match the original files\n--- want ---\n'+want[:800]+'\n--- got ---\n'+system[:800]
   rest=system[len(want)+1:]
   assert rest.startswith('Here is some useful information about the environment'),mid+': environment block missing or misplaced:\n'+rest[:200]
   assert 'Working directory: '+root in rest and 'Is directory a git repo: no' in rest,mid+': environment block wrong:\n'+rest[:300]
  print('system prompts match the original files for base, gpt, claude, trinity, kimi, muse and muse-ember')
 finally:p.terminate();print(p.communicate()[1][:200]);server.shutdown()
