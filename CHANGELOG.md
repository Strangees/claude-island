# Changelog

All notable changes are listed here. Versions follow [Semantic Versioning](https://semver.org/).

## Unreleased

- First public release: MIT license, docs for contributors, and a CI build.

## 0.1.0

- Notch island with collapsed and expanded states for Claude Code sessions.
- Sessions page: featured session with live activity, up to two others, click to open or resume.
- Usage page: plan-limit ring (session or weekly) from Anthropic's usage endpoint, today's tokens,
  the last 7 days by model, and a bar per day.
- Optional Claude Code hooks (`install-hooks.sh`) for instant events.
- `--demo`, `--expanded` and `--snapshot` flags.
