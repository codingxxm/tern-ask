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
scripts["queued job"]="echo step-start; sleep 5; echo step-end"
scripts["progress race"]="echo started; for i in $(seq 1 100); do test -f progress.ready && break; sleep 0.02; done; sleep 0.08; echo final"
scripts["burst"]="seq 1 850; sleep 1; echo end-of-burst"
scripts["simulate disconnect"]="echo step-one; echo password=unshared; exit 255"
turn = 0
tool_names = None
for line in sys.stdin:
    frame=json.loads(line)
    if frame["type"]=="set_host_tools":
        stream_path = os.environ.get("ASK_E2E_STREAM")
        flag = Path(stream_path+".offline") if stream_path else None
        if flag and flag.exists():
            flag.unlink()
            send(type="response",id=frame["id"],success=False)
            continue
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
            if "ERROR DB traceId=4" in data["screen"]:
                assert "INFO before-hit" in data["screen"] and "INFO after-hit" in data["screen"]
                assert "traceId=3" not in data["screen"]
                reply("Verified bounded recurrence")
            else:
                assert "ERROR alert-sample" in data["screen"]
                reply("Verified isolated read-only alert")
        elif q.startswith("emit window "):
            rows={
                "count":["ERROR DB traceId=1","INFO heartbeat","ERROR DB traceId=2",
                         "INFO heartbeat","ERROR DB traceId=3"],
                "repeat":["INFO before-hit","ERROR DB traceId=4","INFO after-hit",
                          "password=redaction-fixture","INFO finished"],
                "new":["ERROR DB traceId=5","ERROR DNS traceId=6"],
                "healthy":['{"level":"INFO","healthy":true}'],
                "waiting":["INFO startup pending"],
            }[q[12:]]
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                stream.writelines(row+"\n" for row in rows)
            reply("Appended " + q[12:])
        elif q in ("emit gap","emit after gap"):
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                if q=="emit gap":
                    stream.writelines("INFO overflow-"+str(i)+"\n" for i in range(350))
                else:
                    stream.write("ERROR alert-sample\n")
            reply("Appended " + q[5:])
        elif q in ("emit ready false","emit ready true"):
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                stream.write(json.dumps({"level":"INFO","message":"service ready","ready":q.endswith("true")})+"\n")
            reply("Appended " + q[5:])
        elif q == "emit long error":
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                stream.write(json.dumps({"level":"ERROR","message":"服务失去连接"*32},ensure_ascii=False)+"\n")
            reply("Long JSON appended")
        elif q == "emit time prefix":
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                stream.write('2026-12-30T10:00:00.100Z {"level":"ERROR","message":"Database timeout"}\n')
            reply("Timestamped log appended")
        elif q == "inspect draft protection":
            assert "DEMO-PRINTED" in data["screen"] and "DEMO-UNSENT" not in data["screen"], data
            reply("Only printed content received")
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
        elif q.startswith("Follow this checklist for the current target"):
            assert data["mode"] == "local" and "Apollo startup failure" in q
            assert "6. List the evidence" in q and "draft-kept" not in q
            send(type="host_tool_call", id="plan-1", toolName="terminal_exec",
                 arguments={"command": "printf checklist-ok"})
        elif q == "seven checks":
            check_index = 1
            send(type="host_tool_call", id="check-1", toolName="terminal_exec", arguments={"command":"pwd"})
        elif q == "review health":
            send(type="message_end",messageId="health",message={
                "role":"assistant","usage":{"totalTokens":321},
                "content":[{"type":"text","text":"Confirmed reduced throughput\nError on checkout\nRuled out DNS\nPending host metrics\nNext step compare workloads\npassword=sample-secret"}]})
            send(type="prompt_result",id=active,status="completed")
        elif q == "verify handoff":
            assert data["mode"]=="chat" and tool_names==[] and turn==1
            assert "screen" not in data and "context" not in data
            handoff=data["previousChat"]
            assert len(handoff)==1 and handoff[0]["digest"] is True
            assert handoff[0]["question"]=="review health"
            assert "Ruled out DNS" in handoff[0]["answer"] and "Next step" in handoff[0]["answer"]
            assert all(k not in str(handoff) for k in ("sample-secret","RAW-PRIVATE","remote-only"))
            reply("Only one reviewed handoff was included")
        elif q == "verify turn branch":
            assert data["mode"] == "chat" and tool_names == []
            assert "context" not in data and "screen" not in data
            prior = data["previousChat"]
            assert len(prior)==2 and prior[0]["question"]=="cache-fault-37"
            assert prior[1]["question"]=="execute" and prior[1]["answer"]==""
            assert len(prior[1]["checks"])==1 and "exit 0" in prior[1]["checks"][0]
            reply("Only through the selected check")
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
        elif q == "check nested login":
            assert turn == 1 and data["mode"] == "chat" and not tool_names
            assert "different-host" in data["screen"] and "stream-sample" not in data["screen"]
            reply("Isolated current host and read-only conversation")
        elif q == "switch account only":
            assert data["mode"]=="chat" and not tool_names
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                stream.write("[newuser@next logs]$ tail -f other.log\nERROR account-boundary\n")
            time.sleep(0.2)
            reply("Changed account on same node")
        elif q == "check separate account":
            assert data["mode"]=="chat" and not tool_names and turn==1
            assert "account-boundary" in data["screen"] and "different-host" not in data["screen"]
            reply("New user isolated on same node")
        elif q == "change login inside SSH":
            assert data["mode"] == "chat" and not tool_names
            with Path(os.environ["ASK_E2E_STREAM"]).open("a") as stream:
                stream.write("[ops@api-worker-03 logs]$ ssh next\n[ops@next logs]$ tail -f app\nERROR different-host\n")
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
        elif q=="仅分析@2 日志":
            assert data["mode"]=="chat" and not tool_names and turn==1
            assert data["screenSource"]=="panes" and "first-pane-only" in data["screen"]
            reply("Approved from candidate")
        elif q=="仅分析@2的日志":
            assert data["mode"]=="chat" and tool_names==[]
            assert data.get("screenSource")=="panes" and "stream-A" in data["screen"]
            assert "stream-B" not in data["screen"] and turn==1
            reply("Verified corrected reference")
        elif q=="compare remaining":
            assert data["mode"]=="chat" and tool_names==[]
            assert data["screenSource"]=="panes" and data["screen"].count("[@")==1
            assert "stream-A" not in data["screen"] and "stream-B" in data["screen"]
            reply("Only retained pane was shared")
        elif q=="compare panes":
            assert data["mode"]=="chat" and not data.get("context") and tool_names==[]
            assert data["screenSource"]=="panes" and data["screen"].count("[@")==2
            assert "stream-A" in data["screen"] and "stream-B" in data["screen"]
            assert "private-A" not in data["screen"] and "private-B" not in data["screen"]
            match = data["evidence"]["traces"][0]
            assert match["id"] == "trace824" and len(match["lines"]) == 2
            rows = data["screen"].split("\n")
            assert all("trace824" in rows[n-1] for n in match["lines"])
            reply(f"Verified two panes {turn} [L{match['lines'][0]}]")
        elif q=="locate receipt":
            assert data["evidence"]["clues"]
            line = data["evidence"]["clues"][0]
            assert "ERROR evidence-421" in data["screen"].split("\n")[line-1]
            reply(f"Diagnostic sample [L{line}]")
        elif q == "verify unpinned block":
            assert data["screenSource"]=="blocks" and data["mode"]=="chat" and not tool_names
            assert "new-state" in data["screen"] and "stale-state" not in data["screen"]
            reply("Only current block received")
        elif q in ("verify selected block", "verify selected blocks"):
            assert data["screenSource"]=="blocks" and data["mode"]=="chat" and not tool_names
            assert "context" not in data and "recovered" in data["screen"]
            if q=="verify selected blocks":
                assert data["screen"].index("ERROR down") < data["screen"].index("recovered")
                assert "HTTP 503 → 200" in data["screen"]
                reply("Only compared outputs received")
            else:
                assert "ERROR down" not in data["screen"]
                reply("Only one output received")
        elif q=="verify refreshed filter":
            assert data["screenSource"]=="scroll" and data["mode"]=="chat" and not tool_names
            assert "TIMEOUT-test" in data["screen"] and "UNRELATED-FINAL-LINE" not in data["screen"]
            reply("Approved matches only")
        elif q=="verify scrollback":
            assert data["mode"]=="chat" and not data.get("context") and tool_names==[]
            assert data["screenSource"]=="scroll" and "ERROR OLD-X105" in data["screen"]
            assert "fixture-redacted" not in data["screen"] and "Caused by" in data["screen"]
            reply("Verified approved scrollback "+str(turn))
        elif q=="explain changes":
            assert data["mode"]=="chat" and not tool_names and not data.get("context")
            assert data["screenSource"]=="files"
            assert "+ 1  port: 81" in data["screen"] and "- 2  port: 80" in data["screen"]
            assert not any(w in str(data) for w in ("discarded-value","fixture-private","/private/"))
            reply("Received safe comparison only")
        elif data.get("progressCheck") and q=="please estimate":
            assert data["mode"]=="chat" and tool_names==[]
            send(type="message_update",assistantMessageEvent={"type":"text_delta","delta":"Partial estimate"})
            Path(os.environ["ASK_E2E_STREAM"]).with_name("progress.ready").touch()
            time.sleep(8)
            reply("Obsolete answer")
        elif data.get("progressCheck"):
            assert data["mode"]=="chat" and tool_names==[] and not data.get("context")
            assert data["screenSource"]=="command" and q=="is it slow"
            reply("Live check without tools")
        elif q=="slow answer":
            send(type="message_update",assistantMessageEvent={"type":"text_delta","delta":"Thinking aloud"})
            for i in range(6):
                time.sleep(0.055)
                send(type="message_update",assistantMessageEvent={"type":"text_delta","delta":"."})
            reply("Initial reply done")
        elif q=="frozen next":
            assert turn==2 and data["mode"]=="chat" and tool_names==[] and "queue-A" in data["screen"]
            reply("Frozen question second")
        elif q=="last next":
            assert turn==3 and data["mode"]=="local" and tool_names==["terminal_exec"]
            reply("Live question third")
        elif q=="after task":
            assert turn==2 and data["mode"]=="local"
            reply("Follow-up arrived after completion")
        elif q=="recover my question":
            assert "frozen-A" in data["screen"] and "unseen-B" not in data["screen"]
            reply("Retry kept original snapshot")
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
            if "User-approved" in result:
                assert "APPROVAL_AZ" in result and "unshared" not in result
                reply("Verified filtered edit")
                continue
            if "APPROVAL_AB" in result:
                assert "actual check is unconfirmed" in result and "printf" not in result
            reply("OUTPUT: "+result)
            continue
        if q=="simulate disconnect":
            assert frame["isError"] and "step-one" in result and "unshared" not in result and "Verify the outcome" in result
            reply("Received partial redacted output")
            continue
        if q=="seven checks":
            assert not frame["isError"]
            check_index += 1
            if check_index == 8:
                reply("All seven checks passed")
            else:
                send(type="host_tool_call", id="check-"+str(check_index), toolName="terminal_exec",
                     arguments={"command":"date" if check_index == 7 else "pwd"})
            continue
        if q=="long":
            assert frame["isError"] and result.startswith("exit 1\nstart-log\n"), result[:90]
            assert "[173 lines omitted]" in result and result.endswith("final-error"), result[-100:]
            reply("Verified log head gap tail and failure")
            continue
        reply("Result %d %s %s"%(turn,"failed" if frame["isError"] else "ok",result[-110:]))
