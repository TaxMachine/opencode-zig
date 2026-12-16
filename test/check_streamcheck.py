import os
TESTDIR=os.path.dirname(os.path.abspath(__file__))
TMP=os.environ.get('ZIG_TEST_TMP') or ('/tmp/opencode' if os.path.isdir('/tmp/opencode') else None)
s=open(TESTDIR+'/lib/native.py').read();i=s.index('  if self.path');j=s.index('server=hs',i);s=s[:i]+'''  if self.path.endswith('/responses'): frames=[dict(type='response.output_text.delta',delta='ok'),dict(type='response.completed')]
  elif self.path.endswith('/messages'):frames=[dict(type='content_block_delta',delta=dict(type='text_delta',text='ok')),dict(type='message_stop')]
  elif self.path.endswith('/interactions'):frames=[dict(event_type='step.delta',delta=dict(type='text',text='ok')),dict(event_type='interaction.completed')]
  elif ':streamGenerateContent' in self.path:frames=[dict(candidates=[dict(content=dict(parts=[dict(text='ok')]),finishReason='STOP')])]
  else:frames=[dict(choices=[dict(delta=dict(content='ok'),finish_reason='stop')])]
  self.send_response(200);self.end_headers()
  for frame in frames:self.wfile.write(b'data: '+json.dumps(frame).encode()+b'\\n\\n')
''' +s[j:];exec(s)
