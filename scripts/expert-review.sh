#!/bin/bash
# Usage: expert-review.sh <worktree-name> <model> <out-file>
# AiLaw expert-review loop: read-only reviewer, verdict + numbered findings, NO code edits.
WT="$1"; MODEL="$2"; OUT="$3"
cd ~/projects/AiLaw/.worktrees/"$WT" || exit 1
BRANCH=$(git branch --show-current)
PROMPT="You are a STRICT independent code reviewer. Work directory = the feature worktree, branch $BRANCH.
READ-ONLY: do NOT edit, create, delete or format ANY file. Do not run tests, builds, git mutations, or write anything to disk. Judge from 'git diff origin/main...HEAD' plus reading the relevant files in this worktree. No subagents, work sequentially.
The feature implements items from docs/reviews/ai-component-review-2026-12-01.md (read the relevant findings first). Product bar: Hebrew-first RTL UI, lawyer-user experience, no silent failures, no dead buttons, no lost user input.
Deliver to stdout ONLY:
1. VERDICT: APPROVED or CHANGES_REQUESTED (one line).
2. Numbered findings, each: [blocker|major|nit] file:line — what is wrong, why it matters to the user, the exact fix you would demand. Verify every claim by reading the file; no speculative findings. If the change is correct and complete, say so plainly and keep the list short."
opencode run -m "$MODEL" "$PROMPT" > "$OUT" 2>&1
