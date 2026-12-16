import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
import subprocess as sp,tempfile,os
with tempfile.TemporaryDirectory(dir=TMP) as root:
 repo=root+'/repo';os.mkdir(repo)
 def git(*args): sp.run(['git','-C',repo,*args],check=True,stdout=sp.DEVNULL)
 git('init','-q','-b','main');open(repo+'/file','w').write('a\n');git('add','file');git('-c','user.email=x@example.org','-c','user.name=test','commit','-m','start');open(repo+'/file','a').write('b\n')
 exec(open(TESTDIR+'/lib/harness.py').read().split('try:\n for l in p.stderr')[0].replace('env=dict(os.environ,','env=dict(HOME=repo,ZIG_CHAT_URL="http://127.0.0.1:1",'))
 try:
  print(p.stderr.readline());print(req('vcs'));print(req('vcs/branch'));print(req('vcs/diff'));print(req('worktree',dict(projectID='global',directory=root,name='child')));print(len(req('worktree')[1]))
 finally:p.terminate();print(p.communicate()[1][:160])
