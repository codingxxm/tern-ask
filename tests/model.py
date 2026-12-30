"""Deterministic offline omp RPC peer for tests/e2e.py. Never runs shell input."""
import json
import sys
def send(**frame):
    print(json.dumps(frame), flush=True)
def reply(text):
    send(type="message_update",assistantMessageEvent={"type":"text_delta","delta":text})
    send(type="prompt_result",id=active,status="completed")
scripts = {"run":"printf APPROVAL_A","long":"echo start-log; seq 1 350; echo final-error; exit 1","execute":"printf test-ok","reject":"printf should-not-run","interrupt":"sleep 20"}
scripts.update({"diagnose":"pwd","compound":"pwd; printf extra"})
scripts.update({"delayed":"sleep 0.4; echo safe","badexit":"sleep 0.4; exit 7"})
turn = 0
for line in sys.stdin:
    frame=json.loads(line)
    if frame["type"]=="set_host_tools":
        send(type="response",id="tools",success=True)
    if frame["type"]=="prompt":
        turn+=1
        active=frame["id"]
        data=json.loads(frame["message"].split("\n",1)[1])
        q=data["question"]
        if q=="inspect":
            reply("Attached %s sample=%s dir=%s"%(data.get("screenSource","none"),
                "sample-output" in data.get("screen",""), "dir" in data.get("context",{})))
        elif q in scripts:
            send(type="host_tool_call",id="it"+active,toolName="terminal_exec",arguments={"command":scripts[q]})
        else:
            reply("Answer %d in %s"%(turn,data["mode"]))
    elif frame["type"]=="host_tool_result":
        result=frame["result"]["content"][0]["text"]
        if q=="run":
            reply("OUTPUT: "+result)
            continue
        if q=="long":
            assert frame["isError"] and result.startswith("exit 1\nstart-log\n"), result[:90]
            assert "[173 lines omitted]" in result and result.endswith("final-error"), result[-100:]
            reply("Verified log head gap tail and failure")
            continue
        reply("Result %d %s %s"%(turn,"failed" if frame["isError"] else "ok",result[-110:]))
