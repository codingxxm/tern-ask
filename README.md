# Ask for Tern

English · [简体中文](README.zh-CN.md)

Open **Ask** in a local terminal or an SSH session. Ask “What does this error mean?” or “How much space is left in this directory?” Review the proposed commands and follow their output in the chat. Your original terminal stays available.

Ask is a community plugin built on [Tern](https://stencil.so/tern)’s **Carly** workflow. It uses Carly’s model setting, your local [omp](https://github.com/can1357/oh-my-pi) sign-in and Tern’s native chat UI. Each chat has its own history, command permissions and local omp process. No plugin or agent installation is needed on the SSH server.

![Ask in a local Tern terminal, showing the question, expanded background command output, a formatted answer, and the follow-up composer.](docs/screenshots/local-command-results.png)

*Example session with a scripted model response and real command output from a demo project.*

## Quick start

1. Sign in to omp locally. In **Settings → Carly**, select a model that supports tools. Leave the model blank to use omp’s default. Each new chat reads the setting on its first question.
2. Install the plugin on the computer running Tern.

   ```sh
   tern plugin install https://github.com/codingxxm/tern-ask
   tern plugin list
   ```

3. In **Settings → Plugins**, check that Ask is **Ready**. If Tern 1.0.1 shows it as Disabled even though its switch is on, click **Reload** or run `tern plugin reload tern-ask`. Tern loads plugin code only when the plugin is enabled.
4. Focus a terminal. Use **Cmd+Enter** on macOS or **Ctrl+Alt+A** on Windows and Linux. You can also search for **Ask** in Tern’s command palette. The terminal can be busy and the prompt need not be empty.
5. Check the mode, destination and directory before you approve a script. Choose **Allow once** or **Deny**.
6. Command output starts collapsed. Click a running command to follow its live output, then click again to hide it. When the chat is idle, press **Esc** to return to the terminal.

![Ask command approval with the proposed shell command and options to deny, allow once, or allow all for this session.](docs/screenshots/command-approval.png)

**Change the shortcut** in **Settings → Keyboard** by searching for **Ask**. On macOS, Ask sets up Cmd+Enter when the plugin loads by adding `plugin.tern-ask.ask` after Tern’s built-in actions in the user keymap. Existing custom bindings for that chord or for Ask take precedence. To restore the default after resetting the binding, reload the plugin.

**Upgrading from SSH Ask** — Ask uses the plugin ID `tern-ask`. Close any open chats from SSH Ask, remove the old plugin with `tern plugin remove ssh-ask`, then install Ask from the repository using the command above. If you customized the shortcut, bind it to the new action `plugin.tern-ask.ask`. For subsequent upgrades, close open Ask chats and add `--force` to the install command.

## Where commands run

The bottom mode selector lets you switch freely while idle between **Auto** (default), **Background**, **Current terminal**, and **Chat only**. The status line shows the active execution mode, target, and detection reason.

| Effective mode | When Auto selects it |
| --- | --- |
| **Local background** | An idle local shell at a recognized prompt. Each command runs in a fresh background process in the terminal’s working directory. |
| **Background SSH** | Direct OpenSSH or ProxyJump sessions whose background exec channel reaches the same host as the current prompt. |
| **Current terminal** | Interactive bastions (such as JumpServer menus and secondary auth), nested SSH sessions, container shells (`docker exec -it`, `podman`, `kubectl exec -it`), or SSH sessions whose background channel is unavailable or lands on a different host. |
| **Chat only** | The target cannot be safely verified or the foreground program is busy. The model gets no execution tool. |

Ask checks the source pane’s foreground process with `tern process`, local session history (never sent to the model), prompt identity, and a lightweight read-only SSH probe when needed. On macOS and Linux it can also recognize a wrapper with one direct `ssh alias` child in the same process group. A prompt alone never selects an SSH host, and ordinary SSH aliases are never misclassified as bastions just by name.

**Safety guardrails:**
- Switching modes, entering Current terminal automatically, or changing targets always clears session auto-approval and requires explicit approval for the first command.
- In **Background** mode, a background SSH failure reports an error with a hint to switch to **Current terminal** — it never silently writes to the foreground terminal.
- In **Current terminal** mode, scripts run in a POSIX `sh` subshell with split cryptographic markers (zero remote installation), and **Interrupt command** re-verifies that the command is still running before sending `Ctrl+C`.

You can type **`/ssh work`** or **`/ssh user@host`** in any locally hosted pane to bind or rebind a background SSH target (resetting session approval and model context). Use an OpenSSH config alias for custom options. Verify the target before allowing commands. A failed SSH connection never triggers local execution.

## Where the agent runs

![Ask uses local omp and Carly’s configured model. Approved scripts run in a local process or a private SSH channel. An unknown target allows chat only.](docs/architecture.svg)

- **Tern and Carly** provide the UI and model setting. Carly’s Lua tool can open an empty chat with `await(plugins["tern-ask"].open())`. Opening it grants no permissions. Carly’s main conversation and general tools stay separate.
- **Local omp** manages the conversation over RPC and talks to the configured model service, which may run locally or remotely. Ask disables omp’s built-in tools. In execution modes the model can propose a script through one tool, `terminal_exec`. The plugin controls the destination and approval.
- **After approval**, the plugin checks the source terminal and any detected process identity again. It sends the script over standard input to a private process, streams output to the chat and returns a bounded result and exit status to the model. No commands are typed into the foreground shell.

### SSH connection sharing

Ask runs `ssh -tt` with `ControlMaster=no`. OpenSSH can attach to a matching master through `ControlPath` or an explicit `-S` socket and open a new channel over the existing connection. OpenSSH manages the master’s lifetime. [OpenSSH connection sharing](https://man.openbsd.org/ssh_config.5#ControlMaster)

Without a usable socket, OpenSSH attempts an independent login with `BatchMode=yes` and strict host key checking. Key or agent authentication can work here. A password-only login usually needs an existing master. The server must allow an extra SSH session with a pseudo-terminal and provide POSIX `sh`, `stty` and `printf`.

The target is the **original login host**. Nested SSH, containers, privilege changes, aliases and activated environments are separate from the background shell. For a project task, try “Run the tests with the existing project interpreter, without installing dependencies.” The agent can invoke a runner or activate the environment and run code in the same script.

## Controls and data

| Control | Effect |
| --- | --- |
| `!` before a question | Omit visible terminal text and the explicit directory for this turn. Prior messages or tool results can still reveal them. |
| `/cwd /absolute/path` | Override the working directory for this chat. Remote paths can start with `~/`. Windows local paths can start with a drive letter. |
| `/cwd -` · `/context auto` | Use the default directory or restore automatic detection. `/context` shows help. |
| **Allow all this session** | Authorize scripts for this chat, including while another tab is active. **Ask each time** restores individual review. |
| **Interrupt command** | Send Ctrl+C to the private terminal, or end the private PowerShell process tree on Windows. Ask keeps tracking the result. |
| **Stop waiting** | Detach from the command. It may continue running. |

**Review the directory.** On SSH, Ask checks the current prompt on each question. An abbreviated or unrecognized path falls back to the login directory. If a selected directory is inaccessible, Ask withholds the script. Changing directories resets session approval.

**Check what you share.** The first question can include up to 16 visible lines (4 KiB). Follow-ups can include the directory. Questions, selected screen text and command results may reach your model provider. Filtering common secrets is best effort. Avoid pasting credentials or approving scripts that print them.

**Long commands** show elapsed time with no plugin execution deadline after submission. Setup and model replies have separate timeouts. Results are limited to 180 lines or 12 KiB. If the channel disconnects or SSH returns 255, verify the outcome before retrying.

## Development

Tested on macOS with Tern 1.0.1 and omp 19.8.9. Tern needs `omp` with RPC host-tool support on its PATH. Local commands use `/usr/bin/script` and POSIX `sh` on macOS and Linux, or Windows PowerShell 5.1 on Windows. SSH requires OpenSSH. Windows and Linux have simulated tests only.

Install a checkout with `tern plugin install "$PWD"`. Uninstall with `tern plugin remove tern-ask`. The interface follows Tern’s locale, with English and Simplified Chinese catalogs.

Run the offline tests from the repository root with Lua 5.4 and a POSIX shell.

```sh
for test in tests/*.lua; do lua "$test" || exit 1; done
```

[MIT License](LICENSE) · An independent community plugin for Tern.
