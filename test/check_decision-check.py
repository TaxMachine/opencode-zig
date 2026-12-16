import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
s=open(TESTDIR+'/check_work-verify.py').read();i=s.index('    calls=');j=s.index('    msg=',i);s=s[:i]+'''    calls=[('read',dict(path='sample')),('decisions_ask',dict(evidence='sample',questions=[dict(name='needed',kind='predicate',instructions='Needed?')])),('decisions_stats',{})]
'''+s[j:];s=s.replace("   if data['messages']", """   if self.path.endswith('systemone'):
    assert data['model']=='judge';self.send_response(200);self.end_headers();self.wfile.write(b'{"answers":{"needed":{"type":"noul","noul":0.02}}}');return
   assert data['model']=='small',data['model']
   if data['messages']""");s=s.replace(' exec(open(',''' pick=lambda name:dict(providerID='fixture',id=name)
 cfg=dict(model='fixture/base',plugins=[dict(package='./decisions-governor',options=dict(decisionModel=pick('judge'),router=dict(enabled=True,rules=[dict(base=pick('base'),light=pick('small'),heavy=pick('heavy'))])))],providers=dict(fixture=dict(settings=dict(baseURL='http://127.0.0.1:%d'%server.server_port),models=dict(base={},small={},heavy={},judge=dict(type='decision')))))
 open(root+'/sample','w').write('unused '*1200)
 exec(open(''').replace('OPENCODE_CONFIG_CONTENT=json.dumps({"permissions":[dict(action="*",resource="*",effect="ask")]}),ZIG_CHAT_URL="http://127.0.0.1:%d"%server.server_port','OPENCODE_CONFIG_CONTENT=json.dumps(cfg),OPENCODE_DISABLE_FREE_MODELS="1"');s=s[:s.index('  assert open(root')]+'''  rows=req(base+'/message')[1]['data'];assert 'Output omitted' in str(rows) and '0.02' in str(rows);print('judgment and routing passed')
'''+s[s.index(' finally:'):];exec(s)
