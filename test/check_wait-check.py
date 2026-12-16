import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
s=open(TESTDIR+'/check_job-check.py').read().replace("   if command=='sleep 30':", "   if command=='printf hello':\n    assert req('experimental/session/'+sid+'/wait',{'test':True})[0]==204\n    assert not req('experimental/job')[1]['data'];print('wait returned 204 after shell finished')\n   if command=='sleep 30':");exec(s)
