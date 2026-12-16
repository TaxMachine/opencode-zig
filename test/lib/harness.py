"""Starts one server on a random port with an in-memory database.

Checks exec the prefix of this file and add their own environment through the
trailing `env=dict(os.environ,` argument.
"""
import os,subprocess as sp,secrets,http.client as h,base64,json,socket
with socket.socket() as sock:sock.bind(('127.0.0.1',0));port=sock.getsockname()[1]
pw=secrets.token_hex(24);headers={'Authorization':'Basic '+base64.b64encode(('opencode:'+pw).encode()).decode(),'Content-Type':'application/json'}
p=sp.Popen(['out/opencode-zig'],env=dict(os.environ,ZIG_PORT=str(port),ZIG_DB=':memory:',ZIG_SERVER_PASSWORD=pw),stderr=sp.PIPE)
def req(path,data=None):
 c=h.HTTPConnection('127.0.0.1',port,timeout=35);c.request('POST' if data else 'GET','/api/'+path,json.dumps(data) if data else None,headers);r=c.getresponse();raw=r.read();c.close();return r.status,json.loads(raw) if raw else None
