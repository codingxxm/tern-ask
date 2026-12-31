# Ask for Tern

English · [简体中文](README.zh-CN.md)

Select an error in a [Tern](https://stencil.so/tern) terminal and press **⌘Enter** on macOS or **Ctrl+Alt+A** on Windows and Linux. Ask opens beside your shell. You can review the proposed command, follow its output, run a check yourself and continue the conversation in the same pane.

**Ask 8.0.1** uses Tern’s native chat UI, Carly’s model setting and your local [omp](https://github.com/can1357/oh-my-pi) sign-in. It works with local shells, SSH sessions, interactive bastions and containers. The remote host needs no agent. [SSH Hosts](https://github.com/codingxxm/tern-ssh-hosts) is optional.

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

## Control sharing and attach text

Open **Sharing & permissions** in the source menu above the editor. Toggle automatic selections, the directory field and command requests separately. With terminal sharing off, resuming the chat will not attach selected text. You can still explicitly attach a selection or a snapshot once. Paths may appear in output, files or commands even with the directory field disabled. Ask separates contexts on a detected host or account change within a connection and pauses automatic sharing while identity is unresolved.

- **Text attachments.** Drop a local text file onto the focused Ask pane or use **Local file** with an absolute path, such as `/file /tmp/application.yml`. Pasting at least 1,200 bytes or eight line breaks while idle creates an attachment. Only the previewed content goes with your next question, in read-only mode.
- **Ranges and comparisons.** Use up to two regular UTF-8 files, each limited to 256 KiB and 5,000 lines. The default preview takes the last 120 lines or 11,000 bytes, whichever fits. Enter `/range 1 10-30` to select lines 10–30 in the first file. **Compare ranges** or `/diff` toggles the filtered diff. Review it before sharing. Filtering can miss sensitive details.
- **Follow up during a command.** While Ask runs a command, press Enter to queue one plain question. Withdraw it to edit. Ask rechecks the destination when the current turn ends. **Ask progress now** uses a separate session without tools, elapsed time and permitted recent command output. A changed target, cancellation or interruption prevents automatic submission. Questions during your own `tail -f` still work immediately.

## Watch logs and set alerts

Start `tail -f app.log` in the left pane, open Ask and choose **Watch output** (the waveform icon in a narrow split) or type `/watch`. You can hide the chat while it watches. Ask samples output without typing into the terminal. After Ctrl+C in the same local shell, you can keep asking about the error. Stop watching to let Ask recheck whether commands are available.

In **Samples**, the **Attach** button shows how many rows will fit. **Summary** counts severity levels and groups similar entries. Ask checks structured levels and common Chinese log markers. Java exceptions with the same headline can form separate groups when their causes or stack frames differ. Use each group’s first and last sample IDs to find the original rows.

Open **Summary → Trend** or type `/watch trend` to compare the previous minute with the latest one. Ask uses the time it received each row and excludes the initial screen. It lists changes in error and warning counts and highlights new error groups. If the watch has less than two minutes of data or samples are missing, it shows partial counts without judging the trend. **Attach trend** pins that comparison for your next question. A quiet log or a readiness message alone cannot confirm that a service has recovered.

| Goal | Type in Ask |
| --- | --- |
| Get one alert on error | `/watch alert error` |
| Match literal text or five consecutive rows containing 503 | `/watch alert text connection refused` or `/watch alert streak 5 503` |
| Wait for a readiness message or local command completion | `/watch alert ready` or `/watch alert done` |
| Show grouped issues or a two-minute comparison | `/watch summary` or `/watch trend` |
| Pin the summary, comparison, last 40 rows or a range | `/watch issues`, `/watch report`, `/watch attach` or `/watch 2-10` |
| Disarm, stop sampling or clear the watch | `/watch alert off`, `/watch stop` or `/watch clear` |

**Set a local alert.** Try “notify me when I see connection refused”. A recognized shortcut arms one local alert for new output. For a consecutive match, choose 2–100 rows. An invalid rule leaves the previous watch and any pinned sample intact. Check for **Waiting** to confirm the rule is active.

**Review an analysis request.** Try “Analyze errors and notify me” or `/watch propose auto streak 3 503`. Check the source and condition in **Review alert**. Choose **Edit** to change the proposed rule, **Notify only** to keep matching local, **Enable** to confirm, or **Esc** to cancel. An existing rule stays active until you replace it. A proposal by itself grants no model access.

**One-time analysis.** Confirming an automatic rule, clicking **Auto-analyze match once**, or entering `/watch alert auto error` authorizes one filtered excerpt from output received after that action. The separate model session has no command tools. Turning off terminal sharing revokes automatic analysis. A detected sampling gap or a fully redacted error match keeps the alert local. Click a background notification to return to the chat.

Ask samples about once a second and retains up to 600 rows and 96,000 bytes in memory. Fast output, screen clears and buffer limits can cause gaps. A detected login change stops the watch and clears the samples. Collapsing the card keeps sampling and alerts active. Click **×** and confirm to clear the watch. To pause sharing, open the terminal source menu above the input.

![A local log follower and filtered samples in Ask](docs/screenshots/watch-output.png)

## Trace an answer to its evidence

Open a citation to see a frozen, filtered sample with up to two lines on either side. Line numbers refer to the text sent for that turn. Local clues are labeled separately from model citations. Shared `traceId` values can connect lines across the panes you selected. A match alone does not establish causality.

## Check context and save findings

- **Review what was sent.** Expand the record below a question for the filtered text, time, source, command target and any redaction or truncation indicators. Overlapping screens show a new-line count. Older previews expire as memory fills. A manual `/ssh` binding pauses sharing from the original pane until you link it again. Ask handles `/cwd` and `/context` locally even in read-only mode.
- **Look further back.** Try `/scroll errors`, `/scroll find timeout` or `/scroll 10-80`. Line ranges refer to the same snapshot until refreshed. Paging preserves filters, with jumps to the earliest or latest match. Ask searches up to 2,000 rows and 64,000 characters of local scrollback. Confirm the preview to attach up to 200 rows and 12,000 bytes.
- **Compare terminals.** Use `/panes` or mention an `@ID` or `@tab-name` in your question. Choose up to four panes and remove individual references before sending. Ask reads only selected screens when you request a preview. Both scrollback and multi-pane snapshots require confirmation for a single read-only turn.
- **Diagnose a failure.** Choose **Explain failure**, **Suggest a fix** or **Next checks**. All three analyze the failure without running commands. When the remote exit status is unknown, Ask relies on visible error text.
- **Save and resume.** Open **… → Local history** to save once or turn on auto-save for this chat. Saving is off by default. Search by host, date and keywords. Continuing or branching replaces the current chat and draft, disables terminal sharing and clears grants. The next ordinary question includes the selected summaries even after a command such as `pwd` in the same shell.
- **Export Markdown.** Export the current chat or a saved record. The report separates consecutive investigations by host. Each turn keeps up to six checks, prioritizing the first failure and final verification, with an omission count. Check its conclusions. Clearing history leaves exported files in `reports/` under the plugin data directory.

History keeps the latest 12 turns per chat and up to 24 chats. The default retention is 7 days, adjustable to 1 or 30 days. Summaries exclude the raw terminal buffer, attachments and turns beginning with `!`. Later answers can refer to earlier content. Check for sensitive details before saving or sharing.

## Reuse a troubleshooting checklist

Open **… → Troubleshooting templates** to check an Apollo startup failure, database timeouts or service health. Create your own checklist or extract checks from successful commands on the current target. Extraction records intent without copying scripts, hosts or output. Edit or delete up to 20 local templates, each with up to 10 steps.

Review the target, directory and steps before using a template. Ask clears automatic grants and applies the usual approval rules. Read-only sessions can only analyze the available evidence.

## Review commands and permissions

![Ask showing the execution target, proposed command and approval controls](docs/screenshots/command-approval.png)

Check the **execution mode, host, directory and script**. Choose **Allow once** or **Deny**. **Edit command → Review changes** validates the edited script and requires a new decision. **Copy** leaves the command for you to run. **Insert in terminal** fills one line without pressing Enter, only at an unchanged, empty local prompt in the same directory.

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
| `/ssh work` · `/ssh user@host` | Bind a locally hosted pane to a background SSH destination. This resets the model session and permissions. Use an OpenSSH alias for custom ports or options. |

### SSH connection sharing

Background SSH targets the original login host. A nested login, activated environment or privilege change in the visible shell does not carry over. Ask the model to select the project interpreter or activate the environment and run the command in one script.

Ask uses `ssh -tt` with `ControlMaster=no`. A matching `ControlPath` or `-S` socket lets [OpenSSH reuse an existing connection](https://man.openbsd.org/ssh_config.5#ControlMaster). Otherwise it tries an independent login with `BatchMode=yes` and strict host key checking. Password-only hosts usually require an existing master. The server must allow another session with a pseudo-terminal and provide POSIX `sh`, `stty` and `printf`.

## Follow a running task

- Click a command to expand live output. Long results keep the beginning and end within 180 lines and 12 KiB. Ask counts omitted lines and flags gaps of unknown length when scrollback was lost.
- **Hide** keeps work running. Reopen Ask from the source terminal. When Tern is in the background, a notification for approval, completion or failure can take you back to the chat. Notifications contain only status text and depend on OS permissions. When another pane is active in Tern, Ask uses an in-app message.
- **Esc** hides an idle chat, cancels an edit, denies a pending command or stops waiting during execution. Hiding a foreground session revokes automatic execution there.
- **Interrupt command** requests Ctrl+C or stops the private PowerShell process tree on Windows. Ask continues tracking the outcome. **Stop waiting** detaches and the command may continue. Setup and model replies have timeouts, but submitted jobs have no execution deadline. Verify the outcome before retrying after a disconnect or SSH exit 255.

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
