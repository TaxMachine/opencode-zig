import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
from pathlib import Path
s=Path(TESTDIR+'/check_work-verify.py').read_text();i=s.index('    calls=');j=s.index('    msg=',i);s=s[:i]+'''    assert not {'write','bash','edit','mcp'} & {t['function']['name'] for t in data['tools']};assert 'test instructions' in data['messages'][-1]['content']
    calls=[('write',dict(path='forbidden',content='no'))]
'''+s[j:];s=s.replace("  print(p.stderr.readline());sid=", "  d=Path(root)/'.opencode/skills/sample';d.mkdir(parents=True);(d/'SKILL.md').write_text('test instructions');print(p.stderr.readline());sid=").replace("{'directory':root}","{'directory':root,'agent':'plan'}").replace("req(base+'/prompt',dict(text='check workspace'))", "req('experimental/'+base+'/skill',dict(id='sample'))");s=s[:s.index('  assert open(root')]+'''  assert not os.path.exists(root+'/forbidden');assert 'Permission denied' in str(req(base+'/message'));assert req(base+'/agent',dict(agent='build'))[0]==204;assert req(base)[1]['data']['agent']=='build';print('skill activation, plan tool filtering, write denial, and build switch passed')
'''+s[s.index(' finally:'):];exec(s.replace("dict(id='sample'))[0]==200","dict(id='sample'))[0]==204"))
