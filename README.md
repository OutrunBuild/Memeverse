# Memeverse

Foundry smart-contract protocol suite routed through `.harness/policy.json` and `script/harness/gate.sh`. The destructive-git hook guard requires Rust 1.93+ (builds and caches its release binary under `.harness/.runs/` on first run).

## Commands

Project commands:
- `npm run lint`
- `npm run build`
- `npm run test`
- `npm run gas:report`

Harness commands:
- `npm run gate:fast` — default local gate (fmt, lint, build, targeted tests, hygiene/containment/anchor/ADR checks)
- `npm run gate:full` — release-like local gate (adds full test suite and Slither)
- `npm run gate:ci` — CI gate (requires explicit scope / `--all`)
- `bash script/harness/gate.sh --classify-only --planned-files <path>...` — pre-edit classification and orchestration routing

Enable repository Git hooks with `git config core.hooksPath .githooks`.

## Governance & Documentation

- Session contract and routing rules: [AGENTS.md](AGENTS.md)
- Product Truth architecture and spec/implementation conformance: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- Verification profiles, commands, and automated checkers: [docs/VERIFICATION.md](docs/VERIFICATION.md)
- Control-file and artifact index: [docs/TRACEABILITY.md](docs/TRACEABILITY.md)
- Architecture Decision Records live in Git-tracked `docs/adr/` (`local_only: false`), may cite code freely, and are validated by `script/harness/check-adr.sh` (`adr_required_missing` is a non-blocking warning).

## Multi-Tool Support (Claude Code / Codex / ZCode / Antigravity)

The harness supports four workspace agent trees kept in sync by `script/harness/check-agent-role-sync.sh`:

| Piece | Claude Code | Codex | ZCode | Antigravity |
|---|---|---|---|---|
| Instructions | `AGENTS.md` + `CLAUDE.md` | `AGENTS.md` | `AGENTS.md` | `AGENTS.md` |
| Subagents | `.claude/agents/*.md` | `.codex/agents/*.toml` | `.zcode/agents/*.md` | `.agents/agents/*.md` |
| Hooks / Permissions | `.claude/settings.json` | — | `~/.zcode/cli/config.json` (user-scope, machine-local) | `.agents/hooks.json` + `.agents/hooks/` |

All seven role bodies (from `## Role` onward) are replicated identically across `.claude/agents/`, `.codex/agents/`, `.zcode/agents/`, and `.agents/agents/` in the same change.
