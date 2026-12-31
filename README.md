# Ask for Tern

English · [简体中文](README.zh-CN.md)

Select an error in a [Tern](https://stencil.so/tern) terminal and press **⌘Enter** on macOS or **Ctrl+Alt+A** on Windows and Linux. Ask opens beside your shell. You can review the proposed command, follow its output, run a check yourself and continue the conversation in the same pane.

**Ask 8.2.0** uses Tern’s native chat UI, Carly’s model setting and your local [omp](https://github.com/can1357/oh-my-pi) sign-in. It works with local shells, SSH sessions, interactive bastions and containers. The remote host needs no agent. [SSH Hosts](https://github.com/codingxxm/tern-ssh-hosts) is optional.

![Ask in split view with a terminal on the left and a command result and follow-up on the right](docs/screenshots/local-command-results.png)

*The screenshots use a demo project, scripted model replies and real local command output.*

## Install or upgrade

1. Sign in to omp on the computer running Tern. Make sure Tern can find `omp` on `PATH`. Select a tool-capable model in **Settings → Carly**, or leave it blank for omp’s default. Ask reads this setting on the first question in each new chat.
2. Install Ask and check that it appears as **Ready**.

   ```sh
   tern plugin install https://github.com/codingxxm/tern-ask
   tern plugin list
   ```

3. If needed, enable Ask in **Settings → Plugins** and run `tern plugin reload tern-ask`. Focus a terminal and use the shortcut or search for **Ask** in the command palette.

To upgrade, finish active jobs and end open Ask chats, including hidden ones. Then run `tern plugin install https://github.com/codingxxm/tern-ask --force`. If you still have the legacy SSH Ask plugin, remove it with `tern plugin remove ssh-ask` before installing Ask. The current action ID is `plugin.tern-ask.ask`.

Change the shortcut in **Settings → Keyboard**. On macOS, Ask adds its action after Tern’s built-in ⌘Enter actions when the plugin loads. Existing custom bindings for Ask or that shortcut take precedence. Reload the plugin after resetting the binding to restore the default.

## Follow a problem across commands

1. **Ask about the terminal beside the chat.** By default each question and follow-up includes a fresh snapshot of the source pane’s visible output, up to 60 lines and 8,000 bytes. Ask does not stream logs to the model between questions. While `tail -f` is running, try “What looks unusual here?” When more lines arrive, ask “What changed?”
2. **Choose what to share.** Click the eye icon beside **Recent screen** to preview the filtered output. Ask refreshes it when you send. To pin text for one turn, choose **Screen snapshot**, a selection or the last command. With sharing enabled, a selection takes priority on opening or resuming an idle chat unless another attachment is pinned. **Last command** needs an idle local shell with command records. It includes the exit status and any visible output whose boundaries Ask can identify.
3. **Pause sharing.** Start a question with `!` to omit the attachment and directory for one turn. **Recent screen → Turn off** stops automatic sharing until you choose **Link terminal**. Previous messages and tool results stay in the model’s history. Check for sensitive information that filtering may miss.
4. **Keep working in the shell.** You can ask questions while `tail -f`, `top` or `kubectl logs -f` runs. Foreground execution requires a recognizable idle prompt. If Ask cannot confirm one, it switches to read-only analysis and sends no keystrokes. After a manual command finishes in the same local shell, Ask refreshes its directory and keeps your chat and draft. Manual commands invalidate pending approvals and automatic grants. A change of execution target starts a fresh model session. Earlier messages remain visible locally.

The shortcut reuses the chat for that source pane. A second terminal has its own conversation, even on the same host. **Full screen** and **Split view** keep the draft and history. Click the down arrow beside **Send** to hide an idle chat. Use **… → New chat** to start over or **End chat** to close it.

### Find commands and terminals as you type

While idle, type `/` and filter by a command or label such as “watch”, “permissions” or “template”. Navigate with ↑↓, complete with Tab, dismiss with Esc, or click a result. Use `/permissions`, `/history` and `/templates` to open the corresponding panels. Picking a template by name opens a preview so you can check the steps and target before sending.

Type `@` to find panes by number or name. The list uses pane metadata only. Selecting a result inserts its `@ID`. Submit your question to preview and confirm what to attach.

## Control sharing and attach text

Automatic snapshots skip recognizable drafts in the shell editor. You can still attach selected text explicitly. Remote programs and custom prompts can blur the boundary between input and output. If the screen contains sensitive text, check the preview first or start the question with `!`.

Open **Sharing & permissions** in the source menu above the editor. Toggle automatic selections, the directory field and command requests separately. With terminal sharing off, resuming the chat will not attach selected text. You can still explicitly attach a selection or a snapshot once. Paths may appear in output, files or commands even with the directory field disabled. Ask separates contexts on a detected host or account change within a connection and pauses automatic sharing while identity is unresolved.

- **Text attachments.** Drop a local text file onto the focused Ask pane or use **Local file** with an absolute path, such as `/file /tmp/application.yml`. Pasting at least 1,200 bytes or eight line breaks while idle creates an attachment. Only the previewed content goes with your next question, in read-only mode.
- **Ranges and comparisons.** Use up to two regular UTF-8 files, each limited to 256 KiB and 5,000 lines. The default preview takes the last 120 lines or 11,000 bytes, whichever fits. Enter `/range 1 10-30` to select lines 10–30 in the first file. **Compare ranges** or `/diff` toggles the filtered diff. Review it before sharing. Filtering can miss sensitive details.
- **Queue follow-ups.** While Ask is answering or running a command, press Enter to queue up to five ordinary questions. Click the count to pause, reorder by dragging or using the arrows, edit or remove an item. **At send** takes a fresh sample if sharing is on. Switch to **Pin now** before queuing to keep a read-only snapshot. A target change, cancellation or interruption stops automatic delivery. Review the pending questions before resending.
- **Ask progress now** uses a separate session without tools, elapsed time and permitted recent output. If the command finishes first, you can review the partial reply and edit the progress question. Ask never resends it automatically. You can still ask directly about your own `tail -f`.

## Watch logs and set alerts

Run `tail -f app.log` in the left pane, open Ask and choose **Watch output** (the waveform in a narrow split) or type `/watch`. Ask samples output without typing into the terminal. Hiding the chat or collapsing the card keeps the watch active. After Ctrl+C in the same local shell, you can keep asking about the log. Stop watching to let Ask recheck whether commands are available.

**Try a deployment watch.** Open **Alert → More → Count** or say “Notify me after 3 matching errors in 5 minutes”. Check the terminal in **Review alert**, choose **Edit** to adjust the rule, then **Enable** to start or Esc to cancel. **Waiting** means the rule is active. Each watch has one single-use alert. Only new output can trigger it. The existing rule stays active until you confirm its replacement. Questions like “Tell me what this log means” still go to chat.

| Goal | Type in Ask |
| --- | --- |
| Match an error or literal text | `/watch alert error` or `/watch alert text connection refused` |
| Match 503 on five consecutive rows or three times in five minutes | `/watch alert streak 5 503` or `/watch alert window 5m 3 503` |
| Match three occurrences of the same error in five minutes | `/watch alert window 5m 3 same` |
| Get an alert if no readiness message arrives in two minutes | `/watch alert timeout 2m` |
| Watch for error types absent from the starting sample for ten minutes | `/watch alert new 10m` |
| Catch a recurrence of the last visible error in the current sample | `/watch alert repeat` |
| Wait for a passing health check, service readiness or local command completion | `/watch alert recovery`, `/watch alert ready` or `/watch alert done` |
| Show grouped issues or a two-minute comparison | `/watch summary` or `/watch trend` |
| Pin the summary, comparison, last 40 rows or a range | `/watch issues`, `/watch report`, `/watch attach` or `/watch 2-10` |
| Disarm, stop sampling or clear the watch | `/watch alert off`, `/watch stop` or `/watch clear` |

**How matching works.** Ask uses the time it receives each row. Use seconds (`s`) or minutes (`m`) from 1 second to 60 minutes. Counts range from 2 to 100. A rolling window allows unrelated lines between matches. `same` compares error headlines after removing common timestamps and request IDs. Use `error` instead to count all visible errors. A startup timeout means no readiness signal was seen. Missing samples or a gap make the result inconclusive. A `ready` value of `false` blocks a readiness alert. Recovery requires an explicit signal such as `healthy=true` or “health check passed”.

**Sharing and privacy.** Alerts in the table stay local by default. Try `/watch propose auto repeat` to review a one-time analysis request, then confirm or choose **Notify only**. **Auto-analyze match once** and `/watch alert auto error` also grant one analysis. A separate tool-free model session receives a filtered excerpt from output collected after approval. Count, new error, health check and recurrence alerts capture up to three lines on each side, waiting up to three seconds for the following rows. Turning off terminal sharing revokes automatic analysis. A gap after approval or a fully hidden error match keeps the alert local.

**Check the results.** **Summary**, alerts, `/scroll errors` and local clues share severity detection, including for timestamped JSON. For rows over 500 bytes, Ask hides the body but can still count a recognized error locally. Summary separates Java exceptions by cause and stack frame. Open **Summary → Trend** to compare the last two minutes, excluding the initial screen. Ask shows partial counts until it has two complete minutes and any gap has left the window.

Ask samples about once a second and retains up to 600 rows and 96,000 bytes in memory. Fast output, screen clears and buffer limits can cause gaps. A detected login change stops the watch and clears samples. Click a background notification to return to the chat. Click **×** and confirm to clear the watch.

![A local log follower and filtered samples in Ask](docs/screenshots/watch-output.png)

## Compare two command results

With an idle local shell, open **Recent screen → Command blocks** or enter `/blocks`. Pick one command to inspect its output or two to compare exit codes, HTTP status codes and changes in error lines in execution order. Confirm the preview for a single read-only question.

For a before-and-after check, select the first health check and choose **Pin baseline**. Run the check again in the same pane. Open `/blocks` and select the latest result to compare it with the baseline. The baseline stays in memory for this chat. Choose **Clear baseline** to remove it.

Ask keeps up to 32 command fingerprints and exit records per pane in memory. Opening the picker matches them to local scrollback. Each preview includes up to 96 output lines and 4,400 bytes. Differences cover only the visible excerpts. For SSH sessions or uncertain command boundaries, use `/scroll` to choose a range manually.

## Trace an answer to its evidence

Open a citation to see a frozen, filtered sample with up to two lines on either side. Line numbers refer to the text sent for that turn. Local clues are labeled separately from model citations. Shared `traceId` values can connect lines across the panes you selected. A match alone does not establish causality.

## Search, branch and hand off

While Ask is idle, press **⌘F** on macOS, open **… → Find in chat** or enter `/find traceId`. Search covers the questions, answers and command output still in this pane. The filter stays local. A custom ⌘F binding takes precedence.

- **Branch through here** starts a chat with redacted summaries through the selected message. **Edit in a branch** lets you reword the question and choose its original attachment, the current screen or no attachment. An expired preview cannot be reused.
- **… → Return to parent** restores the original messages and draft after you confirm discarding the child branch. Up to three nested branches stay in memory. Starting a new chat or closing the chat clears all branches. Branching stops active watches. Both directions start in chat-only mode with terminal sharing off and no inherited grants.
- **… → Usage & handoff** or `/summarize` shows local text sizes for chat, terminal, files and tools, plus the next attachment at preview time. A separate token count appears only when the provider reports a total for the last model message.
- Review the local handoff for one login at a time. Ask extracts findings, evidence, ruled-out causes, uncertainties and next steps from up to 12 recent turns. **Copy summary** copies that segment. **Continue with summary** starts a branch whose next ordinary question includes only the selected summary from the previous chat.

## Check context and save findings

- **Review what was sent.** Expand the record below a question for the filtered text, time, source, command target and any redaction or truncation indicators. Overlapping screens show a new-line count. Older previews expire as memory fills. A manual `/ssh` binding pauses sharing from the original pane until you link it again. Ask handles `/cwd` and `/context` locally even in read-only mode.
- **Look further back.** Try `/scroll errors`, `/scroll find timeout` or `/scroll 10-80`. Line ranges refer to the same snapshot until refreshed. Paging preserves filters, with jumps to the earliest or latest match. Refresh reruns the filter on a fresh snapshot. If nothing matches, the old result cannot be attached. Ask searches up to 2,000 rows and 64,000 characters of local scrollback. Confirm the preview to attach up to 200 rows and 12,000 bytes.
- **Compare terminals.** Use `/panes` or mention an `@ID` or `@tab-name` in your question. Choose up to four panes and remove individual references before sending. Mentioning a removed pane prompts you to review the selection again. Ask reads only selected screens when you request a preview. Both scrollback and multi-pane snapshots require confirmation for a single read-only turn.
- **Diagnose a failure.** Choose **Explain failure**, **Suggest a fix** or **Next checks**. All three analyze the failure without running commands. When the remote exit status is unknown, Ask relies on visible error text.
- **Save and resume.** Open **… → Local history** to save once or turn on auto-save for this chat. Saving is off by default. Search by host, date, template name and keywords. Restoring a saved chat or a saved branch replaces the current chat and draft, disables terminal sharing and clears grants. The next ordinary question includes the selected summaries even after a command such as `pwd` in the same shell.
- **Export Markdown.** Export the current chat or a saved record. The report separates logins, including account changes on one host. It uses opaque visit IDs to distinguish them. Each turn keeps up to six checks, prioritizing the first failure and final verification, with an omission count. Check its conclusions. Clearing history leaves exported files in `reports/` under the plugin data directory.

History keeps the latest 12 eligible turns per chat and up to 24 chats, independently of the 48-row display limit. The default retention is 7 days, adjustable to 1 or 30 days. Summaries exclude the raw terminal buffer, attachments and turns beginning with `!`. Later answers can refer to earlier content. Check for sensitive details before saving or sharing.

## Reuse a troubleshooting checklist

Open **… → Troubleshooting templates** to check an Apollo startup failure, database timeouts or service health. Create your own checklist or extract checks from successful commands in the current login. Switching accounts or hosts starts a new set of checks. Saved summaries retain the template name and version. Extraction records intent without copying scripts, hosts or output. Edit or delete up to 20 local templates, each with up to 10 steps.

Review the target, directory and steps before using a template. Ask clears automatic grants and applies the usual approval rules. Read-only sessions can only analyze the available evidence.

## Review commands and permissions

![Ask showing the execution target, proposed command and approval controls](docs/screenshots/command-approval.png)

Check the **execution mode, host, directory and script**. Choose **Allow once** or **Deny**. **Edit command → Review changes** validates the edited script and requires a new decision. **Copy** leaves the command for you to run. **Insert in terminal** fills one line without pressing Enter, only at an unchanged, empty local prompt in the same directory.

By default the tool result tells the model that the check changed and warns against interpreting it as the original command. To include the filtered revision, review it and turn on **Share this preview once** before approving. The command output itself can still reveal what ran.

Click the host or execution status to check what you are sharing, where commands will run and who approves them. **Pause sharing and commands** disables both. After a manual SSH binding, **Return to source** detects the original terminal again, clears grants and leaves automatic sharing off.

While idle, open the mode menu below the editor (default **Auto**) to check the target and available grants. **Auto** selects where commands run. It does not approve them. When auto-run is enabled, the toolbar shows its status and an **Ask each time** button to revoke it.

| Permission | What happens |
| --- | --- |
| **Chat only** | Choose this mode to ask questions without giving the model a command tool. |
| **Ask each time** | Review each script individually. This is the default for ordinary connections. |
| **Limited auto** | Automatically run only the seven exact queries below. Extra flags, pipes and combined commands still require review. |
| **Allow all this session** | Approve subsequent scripts for this chat. Background commands can run while another tab is active. Choose **Ask each time** to revoke the grant. |

Limited auto accepts `pwd`, `date`, `id`, `whoami`, `uname`, `uname -s` and `uname -a`. Ask maps each to a fixed absolute command. This option requires a non-Windows client and either a local background shell or an identified SSH session with a successful background probe. It is unavailable for manual `/ssh` targets and foreground execution.

### With SSH Hosts 0.3.0 or later

In [SSH Hosts](https://github.com/codingxxm/tern-ssh-hosts), edit a profile and choose **Ask default**. Save and reconnect through SSH Hosts. Ask checks the pane and running SSH command before showing the profile name and jump route. It identifies the host reported by a separate SSH probe when available.

**Production** profiles disable both automatic grants on matched connections. A saved name helps identify a route but does not verify a server. A manual `/ssh` binding is a separate target and does not inherit the saved profile’s policy.

## Where commands run

While idle, choose **Auto**, **Background**, **Current terminal** or **Chat only**. In read-only sessions the composer shows **Read-only** and the host name when available. Open the mode menu to see the full path for an abbreviated local directory. Changing the mode, target or working directory clears automatic grants.

| Effective mode | How Auto chooses it |
| --- | --- |
| **Local background** | An idle local shell. Each command starts a fresh process in the selected directory. |
| **Background SSH** | A direct or jump-host connection with no evidence that the background channel leads to a different host. |
| **Current terminal** | An interactive bastion, nested login, container shell, failed SSH probe or host mismatch. Approval sends a POSIX `sh` subshell command to the visible terminal. Avoid typing there while it runs. |
| **Chat only** | Ask cannot determine a suitable execution target. |

Ask checks foreground processes, prompt information and local shell history, and can run a read-only SSH probe. The history used for detection stays local. On macOS and Linux, Ask can also identify a wrapper with a single direct `ssh alias` child in its process group. If background SSH fails, Ask reports it. Switching to the foreground requires your choice.

| Chat command | Effect |
| --- | --- |
| `/context` | Show directory controls for the current background mode. |
| `/cwd /absolute/path` | Set a directory for background commands. SSH also accepts `~/project` and Windows accepts local drive paths. An inaccessible directory prevents execution. |
| `/cwd -` · `/context auto` | Return to the default directory or resume automatic directory detection. SSH uses the login directory when the prompt path is ambiguous. |
| `/ssh work` · `/ssh user@host` | Bind a locally hosted pane to a background SSH destination. This resets the model session and permissions. The remote login directory is the default. Set an explicit path with `/cwd`. Use an OpenSSH alias for custom ports or options. |
| `/ssh -` | Release the manual binding and detect the source terminal again. Review the target before turning sharing back on. |

### SSH connection sharing

Background SSH targets the original login host. A nested login, activated environment or privilege change in the visible shell does not carry over. Ask the model to select the project interpreter or activate the environment and run the command in one script.

Ask uses `ssh -tt` with `ControlMaster=no`. A matching `ControlPath` or `-S` socket lets [OpenSSH reuse an existing connection](https://man.openbsd.org/ssh_config.5#ControlMaster). Otherwise it tries an independent login with `BatchMode=yes` and strict host key checking. Password-only hosts usually require an existing master. The server must allow another session with a pseudo-terminal and provide POSIX `sh`, `stty` and `printf`.

## Follow a running task

- Click a command to expand live output. Long results keep the beginning and end within 180 lines and 12 KiB. Ask counts omitted lines and flags gaps of unknown length when scrollback was lost.
- **Hide** keeps work running. Reopen Ask from the source terminal. When Tern is in the background, a notification for approval, completion or failure can take you back to the chat. Notifications contain only status text and depend on OS permissions. When another pane is active in Tern, Ask uses an in-app message.
- **Esc** hides an idle chat, cancels an edit, denies a pending command or stops waiting during execution. Hiding a foreground session revokes automatic execution there.
- **Interrupt command** requests Ctrl+C or stops the private PowerShell process tree on Windows. Ask continues tracking the outcome. **Stop waiting** detaches and the command may continue. Submitted jobs have no execution deadline. If a foreground start marker scrolls out of view, wait for confirmation or check the terminal. When SSH exits with 255 after submission, Ask keeps available filtered output, marks the outcome as unknown and does not retry.
- **Model replies** time out after 120 seconds without progress. Incoming text restarts the timer. If the model fails to start, check the restored question and attachment before resending.

## Model and data flow

![How Ask sends questions to omp and runs approved background commands locally or over SSH](docs/architecture.svg)

Each chat uses its own local omp process. Ask disables omp’s built-in tools and exposes only `terminal_exec` in execution modes. Ask rechecks the source and target before execution. Questions, filtered attachments, directory information and bounded command results may reach your configured model provider. Avoid sharing credentials or approving commands that print them.

Carly’s Lua tool can open a separate chat with `await(plugins["tern-ask"].open())`. Carly’s own conversation and tools stay separate.

## Development

Use `tern plugin install "$PWD"` to install a checkout and `tern plugin remove tern-ask` to uninstall. The UI supports English and Simplified Chinese. Local execution uses `/usr/bin/script` and POSIX `sh` on macOS and Linux, or Windows PowerShell 5.1 on Windows.

Run the offline checks with Lua 5.4 and a POSIX shell.

```sh
for test in tests/*.lua; do lua "$test" || exit 1; done
```

For the full suite, run `python3 tests/e2e.py` from this directory on macOS with Tern 1.0.7, graphics support and shell integration. A sibling `tern-ssh-hosts` checkout enables the two-plugin tests. The runner prints the screenshot directory.

The suite uses native Tern panes in both themes, real local commands and isolated model, SSH and notification fixtures. Windows and Linux coverage is simulated.

[MIT License](LICENSE) · An independent community plugin for Tern.
