# Contributing

Thanks for helping. Claude Island is small on purpose: one Swift file, one build script and no
dependencies. Please keep it that way unless there's a good reason.

## Getting started

```bash
./build.sh
"build/Claude Island.app/Contents/MacOS/ClaudeIsland" --expanded --demo   # run with sample data, kept open
```

Read [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) first. It maps the code and lists the outside
formats (Claude Code's files, hooks, the usage endpoint) that break most often.

## Before you open a pull request

- `./build.sh` finishes with **no warnings**.
- If the change is visible, regenerate the screenshot with sample data and include it:
  `"build/Claude Island.app/Contents/MacOS/ClaudeIsland" --snapshot screenshot-demo.png --demo`
- Never commit a snapshot taken without `--demo`, logs, or anything else that holds your real
  session names, paths, prompts or tokens.
- Update `README.md` and/or `docs/ARCHITECTURE.md` if you change what the app reads, shows or sends.
- Add a line under "Unreleased" in `CHANGELOG.md`.

## Style

- Follow the code around you: 4-space indent, short helpers, a `// MARK:` per section, and a comment
  wherever the *why* isn't obvious.
- UI text is short and plain ("Needs you", "Resume command copied").
- Nothing leaves the Mac except the plan-limit request to `api.anthropic.com`. Don't add analytics,
  update checks or other network calls without discussing it in an issue first.

## Reporting bugs

Open an issue with your macOS version, your Claude Code version (`claude --version`), whether hooks
are installed, and what you expected. If a Claude Code update broke something, a few redacted lines
from `~/.claude/sessions/*.json` or a transcript help a lot. Remove anything private first.
