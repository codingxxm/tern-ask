# Ask for Tern

English · [简体中文](README.zh-CN.md)

Select an error in a [Tern](https://stencil.so/tern) terminal and press **⌘Enter** on macOS or **Ctrl+Alt+A** on Windows and Linux. Ask opens beside your shell. You can review the proposed command, follow its output, run a check yourself and continue the conversation in the same pane.

**Ask 7.0.1** uses Tern’s native chat UI, Carly’s model setting and your local [omp](https://github.com/can1357/oh-my-pi) sign-in. It works with local shells, SSH sessions, interactive bastions and containers. The remote host needs no agent. [SSH Hosts](https://github.com/codingxxm/tern-ssh-hosts) is optional.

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
2. **Choose what to share.** **Preview** shows the filtered screen now. Ask refreshes it when you send. To pin text for one turn, choose **Screen snapshot**, a selection or the last command. Selecting text before opening or resuming an idle chat gives it priority for that turn. **Last command** needs an idle local shell with command records. It includes the exit status and any visible output whose boundaries Ask can identify.
3. **Pause sharing.** Start a question with `!` to omit the attachment and directory for one turn. **Turn off** stops automatic sharing until you choose **Link terminal**. Previous messages and tool results stay in the model’s history. Check for sensitive information that filtering may miss.
4. **Keep working in the shell.** You can ask questions while `tail -f`, `top` or `kubectl logs -f` runs. Foreground execution requires a recognizable idle prompt. If Ask cannot confirm one, it switches to read-only analysis and sends no keystrokes. After a manual command finishes in the same local shell, Ask refreshes its directory and keeps your chat and draft. Manual commands invalidate pending approvals and automatic grants. A change of execution target starts a fresh model session. Earlier messages remain visible locally.

The shortcut reuses the chat for that source pane. A second terminal has its own conversation, even on the same host. **Full screen** and **Split view** keep the draft and history. Use **… → New chat** to start over or **End chat** to close it.

## Watch logs and set alerts

Start `tail -f app.log` in the left pane, open Ask and choose **Watch output** or type `/watch`. You can hide the chat while it watches. Ask samples output without typing into the terminal. After Ctrl+C in the same local shell, you can keep asking about the error. Stop watching to let Ask recheck whether commands are available.

Use **Samples** and **Summary** to switch views. **Attach** shows the number of lines that fit. Collapsing the watch card keeps sampling and alerts active. Click **×** to clear the watch after confirmation, or press **Esc** to cancel. While watching, open the terminal source menu above the input to turn off sharing.

| Goal | Type in Ask |
| --- | --- |
| Get one alert on error | `/watch alert error` |
| Match text or five consecutive rows containing 503 | `/watch alert text connection refused` or `/watch alert streak 5 503` |
| Wait for service readiness or local command completion | `/watch alert ready` or `/watch alert done` |
| Group repeated lines, count levels and see error context and Java stacks | `/watch summary` |
| Attach grouped issues, the last 40 rows or a range to your next question | `/watch issues`, `/watch attach` or `/watch 2-10` |
| Disarm, stop sampling or clear the watch | `/watch alert off`, `/watch stop` or `/watch clear` |

You can also type “notify me when I see connection refused”. One rule watches new output at a time. Matching stays local by default. **`/watch alert auto error` authorizes one automatic analysis** of a filtered excerpt in a separate model session with no command tools. If sharing is off or Ask detects a sampling gap, you only get a local alert. Click a background notification to return to the chat.

Ask samples about once a second and keeps up to 600 rows and 96,000 bytes in memory. Fast output, screen clears and buffer limits can cause gaps. Counts cover retained samples. A detected change of login, such as a nested SSH session, stops the watch and clears the samples. Readiness matches common log messages, so verify service health separately.

![A local log follower and filtered samples in Ask](docs/screenshots/watch-output.png)

## Check context and save findings

- **Review what was sent.** Expand the record below a question for the filtered text, time, source, command target and any redaction or truncation indicators. Overlapping screens show a new-line count. Older previews expire as memory fills. A manual `/ssh` binding pauses sharing from the original pane until you link it again. Ask handles `/cwd` and `/context` locally even in read-only mode.
- **Look further back.** Try `/scroll errors`, `/scroll find timeout` or `/scroll 10-80`. Ask searches up to 2,000 rows and 64,000 characters of local scrollback. Confirm the preview to attach up to 200 rows and 12,000 bytes.
- **Compare terminals.** Use `/panes` or mention an `@ID` or `@tab-name` in your question. Choose up to four panes. Ask reads only selected screens when you request a preview. Both scrollback and multi-pane snapshots require confirmation for a single read-only turn.
- **Diagnose a failure.** Choose **Explain failure**, **Suggest a fix** or **Next checks**. All three analyze the failure without running commands. When the remote exit status is unknown, Ask relies on visible error text.
- **Save and resume.** Open **… → Local history** to save once or turn on auto-save for this chat. Saving is off by default. Search by host, date and keywords. Continuing or branching replaces the current chat and draft, disables terminal sharing and clears grants. The next ordinary question includes the selected summaries.
- **Export Markdown.** Export the current chat or a saved record. The report summarizes possible causes, verification steps, commands and outcomes. Check its conclusions. Clearing history leaves exported files in `reports/` under the plugin data directory.

History keeps the latest 12 turns per chat and up to 24 chats. The default retention is 7 days, adjustable to 1 or 30 days. Summaries exclude the raw terminal buffer, attachments and turns beginning with `!`. Later answers can refer to earlier content. Check for sensitive details before saving or sharing.

## Review commands and permissions

![Ask showing the execution target, proposed command and approval controls](docs/screenshots/command-approval.png)

Check the **execution mode, host, directory and script**. Choose **Allow once** or **Deny**. **Edit command → Review changes** validates the edited script and requires a new decision. **Copy** leaves the command for you to run. **Insert in terminal** fills one line without pressing Enter, only at an unchanged, empty local prompt in the same directory.

| Permission | What happens |
| --- | --- |
| **Chat only** | Choose this mode to ask questions without giving the model a command tool. |
| **Ask each time** | Review each script individually. This is the default for ordinary connections. |
| **Limited auto** | Automatically run only the seven exact queries below. Extra flags, pipes and combined commands still require review. |
| **Allow all this session** | Approve subsequent scripts for this chat. Background commands can run while another tab is active. Choose **Ask each time** to revoke the grant. |

Limited auto accepts `pwd`, `date`, `id`, `whoami`, `uname`, `uname -s` and `uname -a`. Ask maps each to a fixed absolute command. This option requires a non-Windows client and either a local background shell or an identified SSH session with a successful background probe. It is unavailable for manual `/ssh` targets and foreground execution.

### With SSH Hosts 0.3.0 or later

In [SSH Hosts](https://github.com/codingxxm/tern-ssh-hosts), edit a profile and choose **Ask default**. Save and reconnect through SSH Hosts. Ask checks the pane and running SSH command before showing the profile name and jump route. It labels the host reported by SSH separately from a host inferred from the prompt.

**Production** profiles disable both automatic grants on matched connections. A saved name helps identify a route but does not verify a server. A manual `/ssh` binding is a separate target and does not inherit the saved profile’s policy.

## Where commands run

While idle, choose **Auto**, **Background**, **Current terminal** or **Chat only**. The status line shows the effective mode and why Ask chose it. Changing the mode, target or working directory clears automatic grants.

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
