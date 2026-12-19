# Security

Claude Island reads your Claude Code login token from the Keychain to fetch your plan limits, and
runs a small HTTP server on `127.0.0.1:47823` for Claude Code hooks. See
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md#privacy-and-security-notes) for details.

## Reporting a vulnerability

Please don't open a public issue. Use GitHub's **Report a vulnerability** button on the repository's
**Security** tab, which opens a private advisory. You should get a reply within a week.
