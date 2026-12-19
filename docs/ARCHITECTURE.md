# Architecture

Claude Island is one Swift file, `Sources/main.swift`, built into an app bundle by `build.sh`.
It has no dependencies beyond the macOS SDK (AppKit, SwiftUI, Network) and no Xcode project or
Swift package. That keeps the build to one `swiftc` call. If the file grows much more, splitting it
into a Swift package with several files is a reasonable next step.

## Code map

`main.swift` is laid out top to bottom in `// MARK:` sections:

| Section | Types | What it does |
| --- | --- | --- |
| Model | `SessionState`, `ClaudeSession`, `HookState`, `TranscriptInfo` | The data. `SessionState` order (attention < working < done < idle) is also the sort order. |
| Store | `SessionStore` | Polls the session registry every second, merges hook events, builds the sorted `sessions` list. Holds the demo data. |
| Transcript parsing | `parseTranscript`, `readTail`, `describeTool`, … | Reads the last 512 KB of a transcript to find the current activity, the last reply, the last prompt, the AI title and the git branch. |
| Hook server | `HookServer` | A tiny HTTP/1.1 server on `127.0.0.1:47823` that takes one JSON body per POST. |
| Usage | `UsageScanner`, `UsageSummary`, `prettyModel` | Reads token usage from every transcript changed in the last 8 days, incrementally (it remembers a byte offset per file). |
| Plan limits | `PlanFetcher`, `parseLimits`, `planName` | Reads the Claude Code login from the Keychain and calls the usage endpoint every 5 minutes. |
| Island geometry | `IslandUI`, `IslandPage` | Notch size, hover/expanded state, current page. |
| Views | `IslandRoot`, `CollapsedView`, `ExpandedView`, `SessionsPage`, `UsagePage`, … | SwiftUI. Sizes are fixed points to fit around the notch. |
| Window | `IslandPanel`, `AppDelegate` | A borderless, non-activating panel above the menu bar. Mouse tracking makes it click-through except where the island is drawn. Also handles `--snapshot`. |

### How a session's state is decided

1. **Registry** (`~/.claude/sessions/<pid>.json`). A file whose `pid` is no longer alive is skipped.
   `status` maps as follows: `busy`/`running`/`working` → working; `idle`/`ready`/`done` → done;
   anything else → needs you.
2. **Transcript**. While working, the last assistant block gives the activity ("Editing main.swift").
   A pending `AskUserQuestion` or `ExitPlanMode` tool call turns the state into "needs you".
3. **Hooks**, if installed. A hook event newer than the registry entry wins. A "needs you" from a
   hook is kept even while the registry still says busy, because permission prompts happen mid-turn.
4. A session that has been done for 15 minutes becomes idle. Idle sessions are not counted in the
   collapsed island.

Sessions are sorted by state, then most recent first. The first one is featured.

## Fragile parts

These are the outside formats the app relies on. None of these are stable public interfaces. When something stops working after a Claude Code
update, check this list first.

| What | Where in the code | Notes |
| --- | --- | --- |
| Session registry `~/.claude/sessions/<pid>.json` | `SessionStore.refresh` | Fields used: `sessionId`, `pid`, `cwd`, `status`, `statusUpdatedAt`/`updatedAt` (ms since epoch), `name`, `entrypoint` (`claude-desktop` for the desktop app). Internal to Claude Code, not documented. |
| Transcript `~/.claude/projects/<encoded-cwd>/<sessionId>.jsonl` | `transcriptURL`, `parseTranscript`, `UsageScanner.parseUsageLine` | One JSON object per line. Used: `type` (`user`, `assistant`, `last-prompt`), `message.content[]` blocks, `message.usage`, `message.model`, `message.id`, `timestamp`, `gitBranch`, `isSidechain`, `isMeta`, `aiTitle`, `lastPrompt`. The folder name is the cwd with every character that is not a letter, digit or `-` replaced by `-`. If that guess fails, every project folder is searched. |
| Hook payloads | `SessionStore.handleHook` | Documented by Anthropic: [Claude Code hooks](https://docs.claude.com/en/docs/claude-code/hooks). Used: `session_id`, `hook_event_name`, `cwd`, `transcript_path`, `prompt`, `tool_name`, `tool_input`, `message`, `notification_type`. |
| Keychain item `Claude Code-credentials` | `PlanFetcher.readCredentials` | Read with `/usr/bin/security find-generic-password -s "Claude Code-credentials" -w`. JSON with `claudeAiOauth.accessToken`, `subscriptionType`, `rateLimitTier`. |
| Usage endpoint `GET https://api.anthropic.com/api/oauth/usage` | `PlanFetcher.load`, `parseLimits` | Undocumented, called with headers `Authorization: Bearer <token>` and `anthropic-beta: oauth-2025-04-20`. Two reply shapes are handled: a newer `limits: [...]` list (with `kind`, `group`, `percent`/`percent_precise`, `resets_at`, `scope.model.display_name`, `scope_key`) and older top-level keys (`five_hour`, `seven_day`, `seven_day_opus`, … each with `utilization`, `resets_at`). `extra_usage` is shown only while `is_enabled` is true. |
| Plan name | `planName` | A `rateLimitTier` containing `20x` is shown as "Ultra"; otherwise `subscriptionType` is capitalised. |
| Model names | `prettyModel`, `modelColor` | `claude-opus-5-5-20260101` → "Opus 5.5". Colours are keyed on the family prefix (opus, sonnet, haiku, fable). Add new families to `modelColor`. |
| Desktop app bundle id | `AppDelegate.open` | `com.anthropic.claudefordesktop`. |

## Privacy and security notes

- The hook server binds to `127.0.0.1` only. It accepts any local POST, so another local process
  could send fake events. They only change what the island displays.
- The OAuth token is read fresh for each request, kept only in a local variable, and sent only to
  `api.anthropic.com`. Don't log it, store it or send it anywhere else.
- Transcripts can hold anything the user typed or Claude read. The app shows short excerpts on screen
  and never writes them anywhere. Keep it that way.

## Testing

There is no unit test target. To check a change:

1. `./build.sh` should finish with no warnings.
2. `--snapshot out.png --demo` renders every state with fixed data. Look at the PNG. If the change is
   visible, regenerate `screenshot-demo.png` the same way.
3. `--snapshot out.png` (no `--demo`) does the same with your real sessions and usage.
   **Don't commit that image.** It shows your own project names and prompts. `.gitignore` already excludes
   `screenshot-live.png` for this purpose.
4. Run the app with real Claude Code sessions, with and without hooks installed.

## Releasing

There is no release pipeline yet. The version lives in `build.sh` (`CFBundleShortVersionString`).
To publish a build: bump the version, update `CHANGELOG.md`, tag `vX.Y.Z`, then zip `build/Claude Island.app`
and attach it to a GitHub release. Builds are ad-hoc signed; notarizing needs an Apple Developer ID
and is not set up.
