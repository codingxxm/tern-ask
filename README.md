# SSH Ask for Tern

English · [简体中文](README.zh-CN.md)

Press **`?`** at an empty SSH prompt to ask about the machine you’re connected to. Review a proposed command in Tern, watch its output stream into the chat, and keep using your terminal.

SSH Ask is a community plugin that extends [Tern](https://stencil.so/tern)’s **Carly** workflow to SSH. It uses Carly’s model setting, your local [omp](https://github.com/can1357/oh-my-pi) sign-in and Tern’s native chat UI. Each SSH chat has its own history, tool permissions and local omp process. There’s nothing to install on the SSH host.

## Quick start

1. In Tern, sign in to omp and select a tool-capable model in **Settings → Carly**. If the model field is blank, SSH Ask leaves the choice to omp. A new chat reads the setting on its first question.
2. Install the plugin on the computer running Tern.

   ```sh
   tern plugin install https://github.com/codingxxm/tern-ssh-ask
   tern plugin list
   ```

3. Connect as usual with `ssh your-host`. At the remote prompt, press `?` on its own. When the chat appears, try asking **How much space is left on the filesystem containing this directory?** If Tern doesn’t recognize the prompt, search for **SSH Ask** in its command palette.
4. Check the target, directory and script. Choose **Allow once** to run it or **Deny** to skip it. When the chat is idle, press **Esc** to return to SSH.

Tested on macOS with Tern 1.0.1 and omp 19.8.9. Local execution requires `omp` on Tern’s PATH with RPC host-tool support and OpenSSH at `/usr/bin/ssh`. The server must allow an additional SSH session with a pseudo-terminal and provide POSIX `sh`, `stty` and `printf`.

## Where the agent runs

![A local omp agent calls the configured model service. Approved commands run through OpenSSH on a private remote terminal. The foreground shell stays separate.](docs/architecture.svg)

- **Tern and Carly** supply the chat interface and model selection. Carly can also open an empty chat on the focused SSH pane with `await(plugins["ssh-ask"].open())` in its Lua tool. Opening the chat grants no command permissions. Carly’s main conversation, memory and general tools stay separate.
- **Local omp** manages the conversation. It exchanges messages with the plugin over RPC and contacts the configured model service, which may be local or hosted. The plugin starts omp with its built-in tools disabled and registers one tool, `ssh_exec`. The model proposes a script. The plugin derives the target from the original SSH launch command.
- **OpenSSH** starts a private terminal for each approved call. The script travels on standard input after the channel and directory are ready. Output streams to the chat. The agent receives the bounded result and exit status to answer or propose a follow-up. No script is typed into your interactive shell.

### How connection sharing works

SSH Ask runs `ssh -tt` with `ControlMaster=no`. OpenSSH can still attach to a matching master through a configured `ControlPath` or an explicit `-S` socket. The master carries a new channel over its existing connection. SSH Ask leaves the master’s lifetime to OpenSSH. [OpenSSH connection sharing](https://man.openbsd.org/ssh_config.5#ControlMaster)

If the socket is unavailable, SSH Ask attempts an independent login with `BatchMode=yes` and strict host key checking. Key or agent authentication can work here. A password-only login usually needs an existing master. Unrecognized launch commands, failed authentication and rejected PTY requests never fall back to typing into the foreground pane.

A shared connection still has separate shells. The target is the **original login host**. Nested SSH, containers, privilege changes, aliases and activated environments do not carry across. For a project task, try “Run the tests with the existing project interpreter, without installing dependencies.” The agent can select the interpreter or include activation and execution in a single script.

## Controls and data

| Control | Effect |
| --- | --- |
| `!` before a question | Omit screen text and the explicit directory for this turn. Earlier messages and command results can still contain them. |
| `/cwd ~/project` | Set the remote working directory for this chat. Absolute paths work too. |
| `/cwd -` · `/context auto` | Use the login directory or resume prompt-based detection. `/context` shows help. |
| **Allow all this session** | Authorize subsequent scripts in this chat, even while another tab is active. **Ask each time** restores individual review. |
| **Interrupt command** | Send Ctrl+C to this command’s private terminal and keep tracking the outcome. A program may ignore the signal. |
| **Stop waiting** | Detach from a submitted command. It may keep running. |

**Review the directory.** SSH Ask infers it from the current prompt on each question. An abbreviated or unrecognized path falls back to the login directory. If a selected directory is inaccessible, the plugin withholds the script. Changing directories resets session approval.

**Check what you share.** The first question can include up to 16 visible lines (4 KiB). Later questions can include the current directory. Questions, selected screen text and tool results may reach your model provider. Common secrets are filtered on a best-effort basis. Never include credentials or approve a command that prints them.

**Long commands** display elapsed time with no plugin execution deadline after submission. Connection setup and model replies have separate timeouts. Results are limited to 180 lines or 12 KiB. A disconnected channel or SSH status 255 can leave the outcome unknown. Check the host before retrying.

## Development

Install a checkout with `tern plugin install "$PWD"`. Add `--force` to replace an installed copy after closing open SSH Ask chats. Uninstall with `tern plugin remove ssh-ask`. The interface follows Tern’s locale, with English and Simplified Chinese catalogs.

Run the offline tests from the repository root with Lua 5.4 and a POSIX shell.

```sh
for test in tests/*.lua; do lua "$test" || exit 1; done
```

[MIT License](LICENSE) · An independent community plugin for Tern.
