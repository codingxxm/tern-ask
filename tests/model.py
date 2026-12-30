"""Deterministic offline omp RPC peer for tests/e2e.py. Never runs shell input."""
import json
import os
from pathlib import Path
import sys
import time
def send(**frame):
    print(json.dumps(frame), flush=True)
def reply(text):
    send(type="message_update",assistantMessageEvent={"type":"text_delta","delta":text})
    send(type="prompt_result",id=active,status="completed")
scripts = {"run":"printf APPROVAL_A","long":"echo start-log; seq 1 350; echo final-error; exit 1","execute":"printf test-ok","reject":"printf should-not-run","interrupt":"sleep 20"}
scripts.update({"diagnose":"pwd","compound":"pwd; printf extra"})
scripts.update({"delayed":"sleep 0.4; echo safe","badexit":"sleep 0.4; exit 7", "attempt while busy":"printf blocked-write"})
turn = 0
tool_names = None
for line in sys.stdin:
    frame=json.loads(line)
    if frame["type"]=="set_host_tools":
        tool_names = [tool["name"] for tool in frame["tools"]]
        send(type="response",id=frame["id"],success=True)
    if frame["type"]=="prompt":
        turn+=1
        active=frame["id"]
        data=json.loads(frame["message"].split("\n",1)[1])
        q=data["question"]
        if data.get("watchAlert"):
            assert data["screenSource"]=="watch" and data["mode"]=="chat" and tool_names==[]
            assert "context" not in data and "redaction-fixture" not in data.get("screen","")
            assert "ERROR alert-sample" in data["screen"]
            reply("Verified isolated read-only alert")
        elif q == "check filters":
            screen=data["screen"]
            for expected in ("ERROR DB-304", "WARN ssh connection timeout", "ERROR token expired"):
                assert expected in screen, screen
            assert "fixture-raw" not in screen
            reply("Diagnostics preserved and credentials hidden")
        elif q == "cross check":
            assert data["mode"] == "ssh"
            if turn == 1:
                assert "screen" not in data and "dir" not in data.get("context", {})
                reply("Original screen withheld")
            else:
                assert "machine-A-only" in data["screen"]
                assert "Pane #" in data["screenOrigin"] and data["executionTarget"] == "fixture"
                reply("Separate source acknowledged")
        elif q == "Explain the command failure using the attached output. Identify the evidence and any uncertainty. Do not execute anything.":
            assert data["mode"] == "chat" and not tool_names
            assert data["screenSource"] == "last" and "exit 1\nERROR issue-707" in data["screen"], data
            reply("Explained exit 1 without execution")
        elif q == "omit these sources":
            assert data["mode"]=="chat" and tool_names==[] and not data.get("context") and not data.get("screen")
            reply("Private evidence stayed read-only")
        elif q == "history simulated failure":
            assert data["mode"] == "chat" and tool_names == []
            assert data["previousChat"][0]["question"] == "cache-fault-37"
            send(type="prompt_result", id=active, status="error")
        elif q == "history branch check":
            assert data["mode"] == "chat" and tool_names == []
            assert "screen" not in data and "context" not in data
            summary = data["previousChat"]
            assert len(summary) == 1 and summary[0]["question"] == "cache-fault-37"
            assert summary[0]["answer"] == "Answer 1 in local"
            assert "draft-kept" not in str(summary)
            reply("Restored a single read-only summary")
        elif q == "verify branch after tail":
            assert data["mode"] == "chat" and tool_names == [] and turn == 2
            assert not any(k in data for k in ("previousChat", "context", "screen"))
            reply("Previous chat retained without tools")
        elif q == "change login inside SSH":
            assert data["mode"] == "chat" and not tool_names
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                stream.write("[ops@node logs]$ ssh next\n[ops@next logs]$ tail -f app\nERROR different-host\n")
            time.sleep(0.1)
            reply("Simulated nested login")
        elif q == "before log":
            Path(os.environ["ASK_E2E_STREAM"]).write_text("INFO stream-sample-one\n")
            reply("Stream ready")
        elif q in ("analyze this log", "what changed"):
            assert data["mode"] == "chat" and tool_names == [], "busy terminal must not offer tools"
            screen = data.get("screen", "")
            assert "stream-sample-one" in screen
            if q == "analyze this log":
                assert "stream-sample-two" not in screen
                with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                    stream.write("password=redaction-fixture\nERROR stream-sample-two\n")
                # Give the real tail process time to flush the appended lines.
                # Tern's scenario "wait" advances virtual time only.
                time.sleep(0.1)
                reply("Received first sample")
            else:
                assert "stream-sample-two" in screen and "redaction-fixture" not in screen
                reply("Received fresh filtered sample")
        elif q == "after log":
            assert data["mode"] == "local" and tool_names == ["terminal_exec"]
            assert turn >= 4, "lost the conversation on Ctrl+C"
            reply("Local tools restored, retained " + str(turn - 1) + " earlier turns")
        elif q=="compare panes":
            assert data["mode"]=="chat" and not data.get("context") and tool_names==[]
            assert data["screenSource"]=="panes" and data["screen"].count("[@")==2
            assert "stream-A" in data["screen"] and "stream-B" in data["screen"]
            assert "private-A" not in data["screen"] and "private-B" not in data["screen"]
            reply("Verified two panes "+str(turn))
        elif q=="verify scrollback":
            assert data["mode"]=="chat" and not data.get("context") and tool_names==[]
            assert data["screenSource"]=="scroll" and "ERROR OLD-X105" in data["screen"]
            assert "fixture-redacted" not in data["screen"] and "Caused by" in data["screen"]
            reply("Verified approved scrollback "+str(turn))
        elif q=="inspect":
            reply("Attached %s sample=%s dir=%s"%(data.get("screenSource","none"),
                "sample-output" in data.get("screen",""), "dir" in data.get("context",{})))
        elif q in scripts:
            send(type="host_tool_call",id="it"+active,toolName="terminal_exec",arguments={"command":scripts[q]})
        else:
            reply("Answer %d in %s"%(turn,data["mode"]))
    elif frame["type"]=="host_tool_result":
        result=frame["result"]["content"][0]["text"]
        if q == "attempt while busy":
            assert frame["isError"] and tool_names == []
            reply("Rejected unavailable tool")
            continue
        if q=="run":
            reply("OUTPUT: "+result)
            continue
        if q=="long":
            assert frame["isError"] and result.startswith("exit 1\nstart-log\n"), result[:90]
            assert "[173 lines omitted]" in result and result.endswith("final-error"), result[-100:]
            reply("Verified log head gap tail and failure")
            continue
        reply("Result %d %s %s"%(turn,"failed" if frame["isError"] else "ok",result[-110:]))
