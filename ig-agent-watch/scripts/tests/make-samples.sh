#!/bin/bash
# Regenerates the neutral synthetic log samples used by run.sh. The structure mirrors real logs of three agent CLIs;
# the texts are invented. Usage: bash make-samples.sh <outdir>
OUT=${1:?outdir}; mkdir -p "$OUT"
python3 -I - "$OUT" <<'PY'
import json,sys
O=sys.argv[1]+'/'
j=lambda d: json.dumps(d,ensure_ascii=False)
def w(name,lines): open(O+name,'w').write("\n".join(lines)+"\n")
init=j({"type":"system","subtype":"init","cwd":"/wt","session_id":"s1","model":"model-a"})
user=j({"type":"user","message":{"role":"user","content":[{"type":"text","text":"The prompt quotes: usage limit, Too Many Requests, daemon unreachable, Operation not permitted. Just documentation."}]}})
say1=j({"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"First I read the spec and the previous author's change."}]},"session_id":"s1","timestamp_ms":1})
say2=j({"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"Done reading: I keep the previous fallback layout and do not start over."}]},"session_id":"s1","timestamp_ms":2})
think=j({"type":"thinking","subtype":"delta","text":"usage limit","session_id":"s1"})
rd=j({"type":"tool_call","subtype":"completed","call_id":"c1","tool_call":{"readToolCall":{"args":{"path":"/doc.md"},"result":{"success":{"content":"Exit codes: daemon unreachable 69. Example: You've hit your usage limit. rate limit. Operation not permitted."}}}}})
w('streamA-falsepos.jsonl',[init,user,say1,think,rd,say2])
w('streamA-real-quota.jsonl',[init,user,say1,j({"type":"result","subtype":"error","is_error":True,"result":"You've hit your usage limit. Please try again later."})])
sh=j({"type":"tool_call","subtype":"completed","call_id":"c2","tool_call":{"shellToolCall":{"args":{"command":"touch /x"},"result":{"success":{"stdout":"","stderr":"touch: /x: Operation not permitted","exitCode":1}}}}})
w('streamA-real-eperm.jsonl',[init,user,say1,sh,say2])
w('streamB-falsepos.jsonl',[
 j({"type":"session","sessionId":"d1"}),
 j({"type":"tool_call","callId":"k1","tool":"read","input":{"file_path":"/a.md"}}),
 j({"type":"tool_result","callId":"k1","status":"completed","result":"daemon unreachable 69 rate limit usage limit"}),
 j({"type":"text","text":"VERDICT: PASS\nSummary check: consistent"}),
 j({"type":"final","sessionId":"d1","reason":{"kind":"completed"},"text":"VERDICT: PASS\nSummary check: consistent"})])
fp='''Agent CLI v1
--------
user
The prompt mentions usage limit and Too Many Requests as plain documentation.
hook: SessionStart
hook: SessionStart Completed
codex
I will look at the gate tool usage first, then start editing.
hook: PreToolUse
exec
/bin/sh -lc 'gate --help'
 succeeded in 0ms:
Exit codes: same as the target command; refused 2; daemon unreachable 69; internal 70
%s
hook: PostToolUse
codex
Usage is clear, continuing with the edit.
tokens used
1234
'''
open(O+'plain-falsepos.stderr','w').write(fp % "Docs example: You've hit your usage limit / rate limit / Too Many Requests")
open(O+'plain-exec-error-line.stderr','w').write(fp % "ERROR: You've hit your usage limit. Try again later.\nERROR: 429 Too Many Requests")
q=fp.replace("tokens used\n1234\n","hook: PostToolUse Failed\nERROR: You've hit your usage limit. Try again at 1:02 AM.\nERROR: You've hit your usage limit. Try again at 1:02 AM.\ntokens used\n1234\n") % "Docs example."
open(O+'plain-real-quota.stderr','w').write(q)
PY
