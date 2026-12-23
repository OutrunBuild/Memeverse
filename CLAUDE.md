@AGENTS.md

## Agent vs Skill Dispatch (Claude Code only)

Names under `.claude/agents/` (`solidity-implementer`, `process-implementer`, `spec-reviewer`, `logic-reviewer`, `security-reviewer`, `refinement-reviewer`, `verifier`) are **agents** — dispatch them with the Agent tool (`subagent_type`), never with the Skill tool (`Skill` is for slash-command/plugin skills only).

## Worktree Tooling (Claude Code only)

Keep worktrees under `.worktrees/` via `git worktree add .worktrees/<name>` (see `.harness/runtime/forge-build-and-worktree.md`). Do not use Agent `isolation: "worktree"` or `EnterWorktree`: both create worktrees under `.claude/worktrees/`, which `script/harness/prepare-worktree-libs.sh` ignores, breaking `lib/` setup for `forge` and `gate.sh`.
