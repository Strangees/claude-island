# Claude Island

A Dynamic Island for the Mac notch that shows your [Claude Code](https://claude.com/claude-code) sessions live.

![Sessions page, usage page and collapsed island](screenshot-demo.png)

> **Unofficial.** Claude Island is a community project. It is not made, endorsed or supported by
> Anthropic. It reads Claude Code's local files and calls an undocumented usage endpoint, and any
> Claude Code update can change either one. See [Fragile parts](docs/ARCHITECTURE.md#fragile-parts).

## What it shows

- **Collapsed:** a spinning spark while a session works, a yellow bubble when one needs you, a green check when one is done, plus the number of active sessions.
- **Expanded (hover):** two pages. Swipe sideways, use the scroll wheel or click the dots to switch.
  - **Sessions:** the most important session and what it is doing right now, plus up to two others.
  - **Usage:** a ring with your plan's limit (the session limit if your plan has one, otherwise the weekly limit for all models; the same % and reset time as `/usage`), today's tokens, other plan limits such as a weekly per-model one, the last 7 days by model, and a bar per day.
- **Project threads:** threads in your claude.ai Projects show up as sessions too, labelled with the project name, with their current step and progress (e.g. 3/6).
- **Click a session:** opens Claude (desktop app sessions and project threads) or copies `cd <dir> && claude --resume <id>` (terminal sessions).
- **Right-click:** hook status and Quit.

## Requirements

- macOS 14 (Sonoma) or later. Works best on a Mac with a notch. Without one it sits at the top centre of the screen.
- The Swift toolchain: Xcode, or just the Command Line Tools (`xcode-select --install`). There is no Xcode project.
- Claude Code, run at least once so `~/.claude` exists.
- For the optional hooks: `jq`, preinstalled on macOS 15 and later, or `brew install jq`.

## Build and run

```bash
git clone https://github.com/Strangees/claude-island.git
cd claude-island
./build.sh
open "build/Claude Island.app"
```

The app has no Dock icon; it lives in the notch. To quit, right-click the island and choose **Quit Claude Island**.

To start it at login, copy `build/Claude Island.app` to `/Applications` and add it under
**System Settings → General → Login Items**.

The build is ad-hoc signed, not notarized. That is fine for an app you build yourself. If you
send the `.app` to someone else, macOS will block it the first time they open it. To allow it, they
open it once, then go to **System Settings → Privacy & Security** and click **Open Anyway**. Or they
can remove the download flag in Terminal:

```bash
xattr -dr com.apple.quarantine "Claude Island.app"
```

### Command-line flags

| Flag | What it does |
| --- | --- |
| `--demo` | Uses made-up sessions and usage instead of your real data. |
| `--expanded` | Keeps the island open (handy while working on the layout). |
| `--snapshot <file.png>` | Renders the sessions page, the usage page and the collapsed island to a PNG, then quits. Add `--demo` for the sample data. |

```bash
"build/Claude Island.app/Contents/MacOS/ClaudeIsland" --snapshot out.png --demo
```

## Where the data comes from

Everything is read locally, except the plan limits and project threads.

- `~/.claude/sessions/<pid>.json`: Claude Code's list of running sessions (status, name, cwd). Read every second.
- `~/.claude/projects/**/<session>.jsonl`: transcripts. The end of a transcript shows what a session is doing. Token usage is the sum over every reply in the last 8 days: input + cache writes + output, without cache reads. Read incrementally every 15 seconds.
- **Optional hooks** give instant, exact events (permission prompts, finished turns, running tools):

  ```bash
  ./install-hooks.sh              # adds hooks to ~/.claude/settings.json (backs it up first)
  ./install-hooks.sh --uninstall  # removes them
  ```

  Each hook POSTs its JSON to `http://127.0.0.1:47823/event`. If the app isn't running, `curl` fails at once and Claude carries on.

- **Plan limits** come from Anthropic's usage endpoint (the same data as `/usage` in Claude Code). The app uses
  the Claude Code login that Claude Code keeps in your Keychain (`Claude Code-credentials`, written when you run `claude`
  and `/login`). It checks every 5 minutes and when you open the usage page. When the token has expired, the
  app renews it the way Claude Code does and saves the new token back into that same Keychain entry. Tokens are
  never logged or sent anywhere but Anthropic. If you haven't signed in to Claude Code in a
  terminal, the limits are left out and the ring shows today's tokens instead.
- **Project threads** run in the cloud, so they come from the same API the Claude app's Threads panel uses:
  your Projects (`/v1/code/channels`) and each project's threads, read with the same Claude Code login every
  15 seconds. Threads that need you, have failed, are working or are idle are shown; resolved and archived
  threads are left out.

The first time, macOS may ask whether Claude Island can read the `Claude Code-credentials` Keychain item.
Choose **Deny** if you'd rather not, and everything except the plan limits and project threads still works.

## Uninstall

```bash
./install-hooks.sh --uninstall      # only if you installed the hooks
rm -rf "build/Claude Island.app" "/Applications/Claude Island.app"
```

The app stores no files or settings of its own.

## Troubleshooting

| Problem | What to check |
| --- | --- |
| No sessions show up | Is Claude Code new enough to write `~/.claude/sessions/*.json`? If not, install the hooks; sessions then show up through them. |
| "Hooks: none yet" in the right-click menu | Run `./install-hooks.sh`, then start a **new** Claude Code session (hooks are read at start-up). |
| Hooks installed but nothing arrives | Something else may be using port 47823. Run `lsof -i :47823`. The app logs `ClaudeIsland: could not listen…` in Console.app. |
| Usage ring shows tokens, not a % | No Claude Code login in the Keychain, the login has expired (run `claude` then `/login`), or the endpoint changed. |
| Island is in the wrong place | It goes on the first screen with a notch, else the main screen. Change displays and it moves itself. |

## Contributing

Pull requests are welcome. Start with [CONTRIBUTING.md](CONTRIBUTING.md), then read
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for how the code fits together and which outside formats it relies on.

## License

[MIT](LICENSE). "Claude" and "Claude Code" are trademarks of Anthropic, PBC. They are used here only to say what this app works with.
