#!/bin/sh
# Tests for plugins/stemago-tools/hooks/scripts/block-destructive-commands.sh
#
#   sh tests/hooks/block-destructive-commands.test.sh
#
# Each case feeds the hook a PreToolUse input as Claude Code sends it and checks
# the decision: allow (exit 0, no output), ask (exit 0 with permissionDecision
# "ask") or block (exit 2). The fixture repo lives next to this script, not in a
# temp directory, because temp directories are safe roots of the hook. Needs jq
# and git.

set -u
TEST_DIR=$(cd "$(dirname "$0")" && pwd)
HOOK="$TEST_DIR/../../plugins/stemago-tools/hooks/scripts/block-destructive-commands.sh"

FX=$(mktemp -d "$TEST_DIR/.fixture.XXXXXX") || exit 1
trap 'rm -rf "$FX"' EXIT INT TERM

MAIN="$FX/main"            # normal repo, also the project of the worktree
WT="$MAIN/.claude/worktrees/wt"
OUTSIDE="$FX/outside"      # neither project nor temp
LEIT="$FX/leitstand"       # plain folder, no git (like ~/Projekte)
mkdir -p "$MAIN" "$OUTSIDE" "$LEIT"
(
    cd "$MAIN" && git init -q && git config user.email t@example.invalid && git config user.name t &&
    echo x > f && git add f && git commit -qm init && git worktree add -q "$WT" -b wt
) || { echo "fixture setup failed"; exit 1; }

PASS=0
FAIL=0

# run <expect allow|ask|block> <project dir> <cwd> <permission mode> <command> [label]
run() {
    expect="$1" project="$2" cwd="$3" mode="$4" cmd="$5" label="${6:-$5}"
    input=$(jq -n --arg c "$cmd" --arg d "$cwd" --arg m "$mode" \
        '{tool_name:"Bash", tool_input:{command:$c}, cwd:$d, permission_mode:$m, hook_event_name:"PreToolUse"}')
    # The ceiling keeps git from finding this repository above the fixture.
    out=$(printf '%s' "$input" | HOME="$FX/home" TMPDIR=/nonexistent-tmp GIT_CEILING_DIRECTORIES="$FX" \
        CLAUDE_PROJECT_DIR="$project" sh "$HOOK" 2>/dev/null)
    rc=$?
    if [ "$rc" -eq 2 ]; then got=block
    elif [ "$rc" -eq 0 ] && [ -z "$out" ]; then got=allow
    elif [ "$rc" -eq 0 ] && printf '%s' "$out" | grep -q '"permissionDecision":"ask"'; then got=ask
    else got="rc=$rc out=$out"
    fi
    if [ "$got" = "$expect" ]; then
        PASS=$((PASS + 1))
    else
        FAIL=$((FAIL + 1))
        printf 'FAIL [%s] expected %s, got %s\n' "$label" "$expect" "$got"
    fi
}

# Shorthands. Worktree session started with --worktree: project = main repo,
# cwd = worktree. Session started inside the worktree: project = worktree.
wt()      { run "$1" "$MAIN" "$WT" auto "$2" "${3:-wt: $2}"; }
wtself()  { run "$1" "$WT" "$WT" auto "$2" "${3:-wt-self: $2}"; }
repo()    { run "$1" "$MAIN" "$MAIN" auto "$2" "${3:-repo: $2}"; }
leit()    { run "$1" "$LEIT" "$LEIT" auto "$2" "${3:-leit: $2}"; }
bypass()  { run "$1" "$MAIN" "$MAIN" bypassPermissions "$2" "${3:-bypass: $2}"; }

NL='
'

echo "== worktree =="
wt allow "rm -rf tests/gmail-import/tmp"
wtself allow "rm -rf tests/gmail-import/tmp"
wt allow "rm -rf $WT/tests/tmp" "wt: absolute target"
wtself allow "rm -rf $WT/tests/tmp" "wt-self: absolute target"
wt allow "rm -rf ./build node_modules"
wt allow "cd '$WT' && rm -rf frontend/node_modules frontend/.next" "wt: quoted cd then relative"
wt allow "cd $WT/frontend && rm -rf node_modules .next" "wt: cd into subdir"
repo allow "cd $WT && rm -rf build" "repo: cd into worktree then relative"
wt allow "cd $WT && python3 - <<'EOF'${NL}p='x'${NL}s=open(p).read().replace(\"\$a\", \"\$b\")${NL}EOF${NL}rm -rf tests/gmail-import/tmp && php tests/gmail-import/test.php 2>&1 | grep -E \"x|y\" -A2" \
    "wt: case of 2026-11-30 (heredoc with \$, then rm)"
wt ask "rm -rf $WT" "wt: worktree root itself"
wtself ask "rm -rf $WT" "wt-self: worktree root itself"
repo ask "rm -rf .claude/worktrees/wt" "repo: worktree folder relative"
repo ask "rm -rf $MAIN/.claude/worktrees" "repo: all worktrees"
repo ask "rm -rf .claude" "repo: .claude with the worktrees"
repo ask "rm -rf .claude/worktrees/*" "repo: worktree glob"
wt ask "rm -rf .git" "wt: .git file of the worktree"
wt ask "rm -rf $MAIN/.git" "wt: .git of the main repo"
wt ask "rm -rf $MAIN" "wt: project root"
wt ask "rm -rf $OUTSIDE/x" "wt: outside"
wt ask "rm -rf ../x" "wt: parent"
wt ask "cd $OUTSIDE && rm -rf build" "wt: cd outside then relative"
wt allow "cd $WT; rm -rf build" "wt: cd with ; (old cwd is the worktree too)"
wt allow "cd $WT/a; rm -rf build" "wt: cd with ; inside worktree"
repo ask "cd $OUTSIDE; rm -rf build" "repo: cd with ; to outside"
run allow "$MAIN" "$OUTSIDE" auto "cd $WT && rm -rf x && rm -rf y" "cwd outside: && keeps the cd"
run ask "$MAIN" "$OUTSIDE" auto "cd $WT && rm -rf x || rm -rf y" "cwd outside: after || the old cwd counts"
run ask "$MAIN" "$OUTSIDE" auto "cd $WT${NL}rm -rf y" "cwd outside: cd may fail before a newline"
bypass block "rm -rf $OUTSIDE/x" "bypass: outside blocks"
run allow "$MAIN" "$WT" bypassPermissions "rm -rf tests/tmp" "bypass wt: relative inside"

echo "== normal repo, unchanged behaviour =="
repo allow "rm -rf build dist"
repo allow "rm -rf $MAIN/build"
repo allow "rm -rf \"$MAIN/build dir\"" "repo: quoted path with space"
repo allow "rm -f file.txt" "repo: not recursive"
repo allow "git rm -r old/" "repo: git rm"
repo allow "cd $MAIN && rm -rf build"
repo ask "rm -rf ." "repo: dot"
repo ask "rm -rf $MAIN" "repo: project root"
repo ask "rm -rf /etc/foo"
repo ask "rm -rf \$BUILD_DIR" "repo: variable"
repo ask "rm -rf ~/x" "repo: tilde"
repo ask "rm -rf *" "repo: top-level glob"
repo ask "rm -rf src/{a,b}" "repo: braces"
repo ask "rm -rf" "repo: no target"
repo ask "sudo rm -rf build" "repo: sudo"
repo ask "find . -name x -exec rm -rf {} \\;" "repo: find -exec"
repo ask "ls | xargs rm -rf" "repo: xargs"
repo ask "\\rm -rf $OUTSIDE" "repo: backslash rm"
repo ask "/bin/rm -rf $OUTSIDE" "repo: /bin/rm"
repo ask "RM -RF $OUTSIDE" "repo: upper case"
repo ask "rm -r -- $OUTSIDE" "repo: after --"
repo ask "rm build -r $OUTSIDE" "repo: flag after target"
repo ask "cd $MAIN && rm -rf x && cd $OUTSIDE && rm -rf y" "repo: second cd outside"
repo ask "(cd $OUTSIDE && rm -rf y)" "repo: cd in subshell"
leit allow "rm -rf foo" "leitstand: project without git, as before"
leit ask "rm -rf $OUTSIDE/foo" "leitstand: outside"
run ask "" "" auto "rm -rf foo" "no project, no cwd"
repo ask "rm -rf /" "repo: filesystem root"

echo "== rm only as a command =="
leit allow "python3 .claude/skills/dispatch/scripts/fleet.py start stemago-toolkit \"\$(cat <<'EOF'${NL}Beispiel: rm -rf tests/x && php test.php${NL}rm -rf /${NL}EOF${NL})\" --name x --mode auto" \
    "leit: fleet.py with rm -rf in heredoc"
repo allow "git commit -m \"fix: rm -rf build/ beim Aufräumen\"" "repo: commit message"
repo allow "git commit -m \"\$(cat <<'EOF'${NL}rm -rf /x entfernt${NL}EOF${NL})\"" "repo: commit message via heredoc"
repo allow "echo 'rm -rf /x'" "repo: single-quoted string"
repo allow "printf '%s\\n' \"rm -rf $OUTSIDE\"" "repo: double-quoted string"
repo allow "python3 tool.py \"Beispiel: rm -rf /x\"" "repo: argument of a script"
repo allow "cat <<'EOF' > notes.md${NL}rm -rf /x${NL}EOF" "repo: quoted heredoc"
repo allow "cat <<EOF > notes.md${NL}rm -rf /x${NL}EOF" "repo: unquoted heredoc without substitution"
repo allow "grep -n 'rm -rf' hooks/*.sh" "repo: grep pattern"
repo allow "echo x # rm -rf /" "repo: comment"
repo allow "cat <<'EOF'${NL}rm -rf /x${NL}EOF${NL}rm -rf build" "repo: heredoc then real safe rm"

echo "== stays suspicious =="
repo ask "bash -c \"rm -rf /x\"" "repo: bash -c"
bypass block "bash -c \"rm -rf /x\"" "bypass: bash -c blocks"
repo ask "sh -c 'rm -rf /x'" "repo: sh -c"
repo ask "bash -c rm\\ -rf\\ /x" "repo: bash -c with escaped blanks"
repo ask "sudo bash -c 'cd / && rm -rf x'" "repo: sudo bash -c"
repo ask "eval \"rm -rf /x\"" "repo: eval"
repo ask "echo \"rm -rf /x\" | sh" "repo: string piped to sh"
repo ask "sh <<'EOF'${NL}rm -rf /x${NL}EOF" "repo: heredoc into sh"
repo ask "bash <<< 'rm -rf /x'" "repo: here-string into bash"
repo ask "python3 -c \"import os; os.system('rm -rf /x')\"" "repo: python -c"
repo ask "ssh host 'rm -rf /srv/x'" "repo: ssh"
repo ask "echo x && rm -rf /x" "repo: rm after &&"
bypass block "echo x && rm -rf /x" "bypass: rm after && blocks"
repo ask "echo x; rm -rf /x" "repo: rm after ;"
repo ask "echo x${NL}rm -rf /x" "repo: rm on next line"
repo ask "true | rm -rf /x" "repo: rm in pipeline"
repo ask "echo \"\$(rm -rf /x)\"" "repo: command substitution in quotes"
repo ask "echo \`rm -rf /x\`" "repo: backticks"
repo ask "cat <<EOF${NL}\$(rm -rf /x)${NL}EOF" "repo: substitution in unquoted heredoc"
repo ask "echo \"unbalanced rm -rf /x" "repo: unparseable falls back to text match"

echo "== other rules unchanged =="
repo block "git reset --hard" "repo: git reset --hard"
repo block "sudo shutdown -h now" "repo: shutdown"
repo block "git push --force origin main" "repo: force push"

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
