import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
s=open(TESTDIR+'/check_work-verify.py').read();i=s.index('    calls=');j=s.index('    msg=',i);s=s[:i]+'''    calls=[('read',dict(path='sample')),('ctx_search',dict(query='needle')),('ctx_stats',{})]
'''+s[j:];s=s.replace("  print(p.stderr.readline());sid=", "  open(root+'/sample','w').write('common text here\\n'*3000+'needle\\n');print(p.stderr.readline());sid=");s=s[:s.index('  assert open(root')]+'''  parts=req(base+'/message')[1]['data'][1]['content'];outputs=[json.loads(x['state']['content'][0]['text']) for x in parts if x['type']=='tool'];print('compacted',outputs[0]['bytes'],'to',len(outputs[0]['preview']),'bytes');assert outputs[0]['bytes']>50000 and 'needle' in str(outputs[1]) and outputs[2]['documents']==1;print('search recovered omitted text')
'''+s[s.index(' finally:'):];exec(s)
