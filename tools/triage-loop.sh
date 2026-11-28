#!/usr/bin/env bash
# Triage worker: takes runs from findings/forever/queue in order and gives each to a one-shot
# LLM CLI run, trying IRX_TRIAGE_MODELS in order (each falls through to the next when out of quota).
# Runs with no findings are marked clean without calling the CLI.
# With the claude backend the first pass is cheap (IRX_TRIAGE_MODELS, IRX_TRIAGE_EFFORT); a run whose report is
# not a plain "clean" verdict, or that touched the ledger, is triaged again from scratch by IRX_TRIAGE_ESCALATE.
# Backend (IRX_TRIAGE_CLI): agy (Antigravity), claude (Claude Code, print mode) or codex (Codex CLI, exec mode); default: agy if on PATH.
# Reports: findings/forever/triage/<run>.md; CLI transcripts: findings/forever/triage/<run>.log
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd); cd "$ROOT"
S=findings/forever; mkdir -p "$S/triage"; touch "$S/queue" "$S/triaged"
now() { date +%Y-%m-%dT%H:%M:%S%z; }
HOST=$(hostname -s)
CLI=${IRX_TRIAGE_CLI:-$(command -v agy >/dev/null && echo agy || echo claude)}
if [ "$CLI" = agy ]; then DEF_MODELS="gemini-4-argon-medium gemini-4-hydrogen-medium claude-opus-5-5-low"
elif [ "$CLI" = codex ]; then DEF_MODELS="gpt-6-sol"
else DEF_MODELS="claude-sonnet-5-5"; fi
EFFORT=${IRX_TRIAGE_EFFORT:-low}
ESCALATE=${IRX_TRIAGE_ESCALATE-claude-opus-5-5}
[ "$CLI" = claude ] || ESCALATE=""
MODELS=(${IRX_TRIAGE_MODELS:-$DEF_MODELS})
# Ledger edits happen in a separate worktree on the ledger base (the fuzzer's checkout is never touched);
# when triage adds ledger rows, the loop commits them on triage/<run> and, if gh is installed, opens a PR.
WT=${IRX_LEDGER_WT:-$HOME/src/irx-ledger}
BASE=${IRX_LEDGER_BASE:-origin/main}
HAVE_GH=$(command -v gh >/dev/null && echo 1 || echo 0)
out_of_quota() { grep -qiE "RESOURCE_EXHAUSTED|usage limit|hit your (usage )?limit|rate.limit|limit reached|credit balance|Not logged in|Please run /login" "$1"; }
while :; do
  run=$(grep -vxFf <(cut -d" " -f1 "$S/triaged") "$S/queue" | head -1)
  if [ -z "$run" ]; then sleep 60; continue; fi
  name=$(basename "$run")
  # fuzz-forever deletes run data 2 runs later; a run that is already gone cannot be triaged.
  if [ ! -d "$run" ]; then echo "$run gone $(now)" | tee -a "$S/triaged"; continue; fi
  n=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1])).get(\"findings\",0))" "$run/summary.json" 2>/dev/null || echo "?")
  if [ "$n" = 0 ]; then
    echo "$(now) $name: no findings" | tee "$S/triage/$name.md"
    echo "$run clean $(now)" >> "$S/triaged"; continue
  fi
  git -C "$WT" fetch -q origin main 2>/dev/null   # best effort: hosts without GitHub access use the last fetched base
  git -C "$WT" checkout -q --detach "$BASE" && git -C "$WT" reset -q --hard && git -C "$WT" clean -qfd
  taken=""
  [ "$HAVE_GH" = 1 ] && taken=$(for pr in $(gh pr list --state open --search "head:triage/" --json number -q ".[].number" 2>/dev/null); do gh pr diff "$pr" 2>/dev/null; done | grep -o "^+| IRX-[A-Z0-9]*-[0-9]*" | cut -c4- | sort -u | tr "\n" " ")
  # Without gh, ledger branches committed earlier on this host stand in for open PRs.
  [ "$HAVE_GH" = 0 ] && taken=$(git -C "$WT" for-each-ref --format="%(refname)" refs/heads/triage | while read -r r; do git -C "$WT" diff "$BASE" "$r" -- README.md; done | grep -o "^+| IRX-[A-Z0-9]*-[0-9]*" | cut -c4- | sort -u | tr "\n" " ")
  SCR=$(mktemp -d /tmp/irxtriage.XXXXXX)
  prompt="$(cat tools/triage-prompt.md)

Run directory: $run
Write your report to: $S/triage/$name.md
Ledger checkout: $WT (edit $WT/README.md only)
Ledger IDs already taken by open PRs: ${taken:-none}
Host: $HOST
Label: ${name%-*}
Scratch directory: $SCR (every temporary file goes here, never directly in /tmp; it is deleted when you finish)"
  # A target can add run-specific triage instructions (e.g. the PR it tests, ledger ID suffix).
  note="targets/${name##*-}/triage-note.md"
  [ -f "$note" ] && prompt="$prompt

$(cat "$note")"
  ok=0
  for MODEL in "${MODELS[@]}"; do
    echo "== triage $name ($n findings) cli=$CLI model=$MODEL $(now)"
    if [ "$CLI" = agy ]; then
      TMPDIR="$SCR" CLAUDE_CODE_TMPDIR="$SCR" timeout 3000 agy -p "$prompt" --model "$MODEL" --dangerously-skip-permissions --print-timeout 48m > "$S/triage/$name.log" 2>&1
    elif [ "$CLI" = codex ]; then
      TMPDIR="$SCR" timeout 3000 codex exec -m "$MODEL" -c model_reasoning_effort=low --dangerously-bypass-approvals-and-sandbox "$prompt" < /dev/null > "$S/triage/$name.log" 2>&1
    else
      TMPDIR="$SCR" CLAUDE_CODE_TMPDIR="$SCR" timeout 3000 claude -p "$prompt" --model "$MODEL" --effort "$EFFORT" --dangerously-skip-permissions < /dev/null > "$S/triage/$name.log" 2>&1
    fi
    rc=$?
    if [ "$rc" != 0 ] && out_of_quota "$S/triage/$name.log"; then echo "$(now) $name: $MODEL out of quota"; continue; fi
    ok=1; break
  done
  # The cheap pass only gets the last word on a clean run.
  if [ "$ok" = 1 ] && [ -n "$ESCALATE" ] && [ "$MODEL" != "$ESCALATE" ] && { ! head -8 "$S/triage/$name.md" 2>/dev/null | grep -qi "clean" || ! git -C "$WT" diff --quiet; }; then
    echo "== triage $name: not clean on $MODEL, again on $ESCALATE $(now)"
    mv -f "$S/triage/$name.md" "$S/triage/$name.$MODEL.md" 2>/dev/null; mv -f "$S/triage/$name.log" "$S/triage/$name.$MODEL.log" 2>/dev/null
    git -C "$WT" reset -q --hard; rm -rf "$SCR"; mkdir -p "$SCR"
    MODEL=$ESCALATE
    TMPDIR="$SCR" CLAUDE_CODE_TMPDIR="$SCR" timeout 3000 claude -p "$prompt" --model "$MODEL" --dangerously-skip-permissions < /dev/null > "$S/triage/$name.log" 2>&1
    rc=$?
  fi
  # Nothing a triage session leaves behind may pile up: /tmp is a small tmpfs on the runners.
  rm -rf "$SCR"
  find /tmp -maxdepth 1 \( -name "irxtriage.*" -o -name "sh-np.*" \) -user "$(id -un)" -mmin +120 -exec rm -rf {} + 2>/dev/null
  # Every model out of quota (or the CLI is logged out): leave the run queued and retry later instead of marking it triaged.
  if [ "$ok" = 0 ]; then echo "$(now) all models out of quota; retrying in 30 min"; sleep 1800; continue; fi
  echo "$run rc=$rc $(now)" | tee -a "$S/triaged"
  if ! git -C "$WT" diff --quiet; then
    br=triage/$name
    if git -C "$WT" checkout -q -B "$br" && git -C "$WT" commit -qam "Ledger: new candidates from $name (unattended triage, $MODEL)"; then
      if [ "$HAVE_GH" = 1 ] && git -C "$WT" push -qf origin "$br" \
        && gh pr create -R robertmorelli/irx --base main --head "$br" --title "Ledger: new candidates from $name" \
             --body "Unattended triage ($MODEL) of \`findings/$name\` on $HOST added ledger rows. Review the repros before merging.

$(head -c 60000 "$S/triage/$name.md")"; then
        echo "$(now) $name: opened ledger PR on $br"
      else
        echo "$(now) $name: ledger rows committed locally on $br in $WT (no PR opened)" | tee -a "$S/ledger-branches"
      fi
    else echo "$(now) $name: ledger commit FAILED"; fi
  fi
  [ -f "$S/triage/$name.md" ] && head -15 "$S/triage/$name.md"
done
