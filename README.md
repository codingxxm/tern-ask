# Ask for Tern

English · [简体中文](README.zh-CN.md)

Select an error in a [Tern](https://stencil.so/tern) terminal and press **⌘Enter** on macOS or **Ctrl+Alt+A** on Windows and Linux. Ask opens beside your shell. You can review the proposed command, follow its output, run a check yourself and continue the conversation in the same pane.

**Ask 6.0.0** uses Tern’s native chat UI, Carly’s model setting and your local [omp](https://github.com/can1357/oh-my-pi) sign-in. It works with local shells, SSH sessions, interactive bastions and containers. The remote host needs no agent. [SSH Hosts](https://github.com/codingxxm/tern-ssh-hosts) is optional.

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

1. **Choose what to send.** Select text before opening or resuming an idle chat. With no selection, a new chat stages up to 16 visible lines (4 KiB). **Add context** lets you choose a selection, the recent screen or the last command. **Last command** needs an idle local shell with command records. It includes the exit status and any visible output whose boundaries Ask can identify.
2. **Preview the attachment.** The preview shows the filtered text for this turn. **Remove** or a leading `!` on your question omits both the attachment and the explicit directory for this turn. Previous messages and tool results stay in the model’s history. Review the preview for secrets that filtering may miss.
3. **Ask a question.** Try “Why did this fail? Check the current directory before suggesting a fix.” You can write a draft while Ask checks the SSH connection. Sending stays disabled until the check finishes.
4. **Continue in the terminal.** After a manual command finishes in the same local shell, Ask refreshes its directory and keeps your chat and draft. Manual commands invalidate pending approvals and automatic grants. A change of execution target starts a fresh model session. Earlier messages remain visible locally.

The shortcut reuses the chat for that source pane. A second terminal has its own conversation, even on the same host. **Full screen** and **Split view** keep the draft and history. Use **… → New chat** to start over or **End chat** to close it.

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
