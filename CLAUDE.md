# Claude Island

macOS notch app showing Claude Code sessions. All code is in `Sources/main.swift`; `build.sh` builds
`build/Claude Island.app` with one `swiftc` call (no Xcode project, no dependencies).

- Build: `./build.sh` (must finish with no warnings).
- Check visuals: `"build/Claude Island.app/Contents/MacOS/ClaudeIsland" --snapshot /tmp/out.png --demo`, then look at the PNG.
- Read `docs/ARCHITECTURE.md` before touching parsing of `~/.claude` files, hooks or the usage endpoint.
- Never commit a snapshot without `--demo` or anything else holding real session data.
- Never log, store or send the OAuth token anywhere except `api.anthropic.com`.
