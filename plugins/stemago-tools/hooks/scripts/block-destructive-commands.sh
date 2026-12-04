#!/bin/sh
# block-destructive-commands.sh
# PreToolUse Hook - Block destructive commands before execution
# Exit code 2 = BLOCK execution, exit code 0 = ALLOW execution.
# Exit code 0 with a permissionDecision "ask" JSON on stdout = the user confirms.
# stdout must stay empty unless that JSON is printed.

# Only blocked commands and commands sent to the user for confirmation are
# logged, in a file only the user can read: commands can contain paths and secrets.
LOG_DIR="${HOME}/.claude/logs"
LOG_FILE="${LOG_DIR}/stemago-tools-blocked-commands.log"
timestamp() { date '+%Y-%m-%d %H:%M:%S'; }

log() {
    ( umask 077; mkdir -p "$LOG_DIR" && echo "[$(timestamp)] $1" >> "$LOG_FILE" ) 2>/dev/null
}

# Read JSON input from stdin. The script passes it on with printf, never with
# echo: /bin/sh on macOS expands backslash escapes in echo, which turns the
# "\n" of a multi-line command into a raw newline, breaks the JSON and lets the
# command through unchecked.
INPUT_JSON=$(cat)

# Parse JSON using robust extraction (similar to test-driven-handoff.sh pattern)
TOOL_NAME=""
COMMAND=""
CWD=""
PERMISSION_MODE=""
SCRATCHPAD_DIR=""

# Try direct jq extraction first
if command -v jq >/dev/null 2>&1; then
    TOOL_NAME=$(printf '%s' "$INPUT_JSON" |jq -r '.tool_name' 2>/dev/null)
    COMMAND=$(printf '%s' "$INPUT_JSON" |jq -r '.tool_input.command // ""' 2>/dev/null)
    CWD=$(printf '%s' "$INPUT_JSON" |jq -r '.cwd // ""' 2>/dev/null)
    PERMISSION_MODE=$(printf '%s' "$INPUT_JSON" |jq -r '.permission_mode // ""' 2>/dev/null)
    SCRATCHPAD_DIR=$(printf '%s' "$INPUT_JSON" |jq -r '.scratchpad_dir // ""' 2>/dev/null)
fi

# Fallback to grep/sed if jq fails or returns null
if [ -z "$TOOL_NAME" ] || [ "$TOOL_NAME" = "null" ]; then
    TOOL_NAME=$(printf '%s' "$INPUT_JSON" |grep -o '"tool_name":"[^"]*"' | cut -d'"' -f4)
fi

if [ -z "$COMMAND" ] || [ "$COMMAND" = "null" ]; then
    COMMAND=$(printf '%s' "$INPUT_JSON" |grep -o '"command":"[^"]*"' | sed 's/.*"command":"\([^"]*\)".*/\1/')
fi

# Only check Bash tool commands
if [ "$TOOL_NAME" != "Bash" ]; then
    exit 0
fi

# Function to block command with reason
block_command() {
    local reason="$1"
    local command="$2"

    echo "🚫 BLOCKED: $reason" >&2
    echo "Command: $command" >&2
    echo "Use manual approval or sandbox environment for dangerous operations" >&2

    log "BLOCKED: $reason - Command: $command"
    exit 2  # Claude Code convention for blocking
}

# Reasons for a confirmation by the user, collected while the block checks run
# and sent at the end, so that a block always wins over a question.
ASK_REASONS=""
ask_reason() {
    ASK_REASONS="${ASK_REASONS:+$ASK_REASONS }$1"
}

# Safe roots for recursive deletion, most specific first: the project, the git
# worktree the session runs in, the session scratchpad and the temp directories.
# The worktree counts only when it belongs to the same repository as the
# project (same git common dir), for example <project>/.claude/worktrees/<name>
# in a session started with --worktree.
safe_roots() {
    local top common_top common_proj
    printf '%s\n' "${CLAUDE_PROJECT_DIR:-}"
    if [ -n "$CWD" ] && [ -d "$CWD" ] && [ -n "${CLAUDE_PROJECT_DIR:-}" ] && command -v git >/dev/null 2>&1; then
        top=$(git -C "$CWD" rev-parse --show-toplevel 2>/dev/null)
        if [ -n "$top" ]; then
            common_top=$(git -C "$top" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
            common_proj=$(git -C "$CLAUDE_PROJECT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
            if [ -n "$common_top" ] && [ "$common_top" = "$common_proj" ]; then
                printf '%s\n' "$top"
            fi
        fi
    fi
    printf '%s\n' "$SCRATCHPAD_DIR" "/tmp" "/private/tmp" "${TMPDIR:-}"
}

# block-destructive-commands.awk reads the command like a shell (see its
# header): which words are commands, which are data in quotes or here-docs of
# other programs, and where a shell or interpreter runs text after all
# (bash -c, sh, eval, ssh, python -c ...). Most rules below run on its code
# view (CODE), so a quoted argument such as a prompt for fleet.py or a commit
# message triggers nothing. When the command cannot be parsed, every rule runs
# on the raw text as before.
# The safe roots cost two git calls; they are only needed for an rm candidate.
RM_CANDIDATE=0
ROOTS=""
if printf '%s' "$COMMAND" | tr -d "\"'\\\\" | tr '\n' ' ' | grep -qiE 'rm.*-'; then
    RM_CANDIDATE=1
    ROOTS=$(safe_roots)
fi
AWK_FILE="$(dirname "$0")/block-destructive-commands.awk"
ANALYSIS=""
if [ -r "$AWK_FILE" ]; then
    ANALYSIS=$(printf '%s' "$COMMAND" | HOOK_CWD="$CWD" HOOK_ROOTS="$ROOTS" awk -f "$AWK_FILE" 2>/dev/null)
fi
PARSED=0
case "$ANALYSIS" in
    "RM "*) PARSED=1 ;;
esac
# has <line>: the analysis contains this line.
has() { printf '%s\n' "$ANALYSIS" | grep -qxF "$1"; }
if [ "$PARSED" -eq 1 ]; then
    CODE=$(printf '%s\n' "$ANALYSIS" | sed -n 's/^CODE //p')
else
    CODE="$COMMAND"
fi

# Check for filesystem destruction patterns
check_filesystem_destruction() {
    # Recursive deletion is handled last, in check_recursive_delete.

    # Format commands: mkfs.* anywhere, 'format' only as the command word. A bare
    # 'format\s+' also matched options and tools such as '--format "%h"' or
    # 'clang-format file.c'.
    if printf '%s\n' "$CODE" | grep -qiE "mkfs\.|(^|[;&|(])[[:space:]]*(sudo[[:space:]]+)?format([[:space:]]|$)"; then
        block_command "filesystem formatting command" "$COMMAND"
    fi

    # Direct device writing
    if printf '%s\n' "$COMMAND" | grep -qiE "dd\s+.*of=/dev/"; then
        block_command "direct device writing with dd" "$COMMAND"
    fi

    # System directory modifications (redirections: raw text, the code view
    # drops redirection targets)
    if printf '%s\n' "$COMMAND" | grep -qE ">\s*/etc/|>\s*/boot/|>\s*/sys/|>\s*/proc/"; then
        block_command "writing to critical system directories" "$COMMAND"
    fi
}

# Check for git destructive operations
check_git_destruction() {
    # Force clean working directory
    if printf '%s\n' "$CODE" | grep -qiE "git\s+clean\s+.*-.*f.*d|git\s+clean\s+.*-.*d.*f"; then
        block_command "git force clean removes untracked files" "$COMMAND"
    fi

    # Force push (can overwrite remote history)
    if printf '%s\n' "$CODE" | grep -qiE "git\s+push\s+.*--force"; then
        block_command "git force push can overwrite remote history" "$COMMAND"
    fi

    # Rebase with force
    if printf '%s\n' "$CODE" | grep -qiE "git\s+rebase\s+.*--force"; then
        block_command "git force rebase can lose commits" "$COMMAND"
    fi
}

# git reset --hard loses uncommitted changes, and only those: with a clean
# working tree (git status --porcelain empty, untracked files included) in
# every repository it runs in, it runs. Otherwise, or when the directory is
# unknown (eval, ssh, wrapper, -C $VAR), the user confirms.
check_git_reset() {
    local dirs d st dirty
    if [ "$PARSED" -eq 1 ]; then
        dirs=$(printf '%s\n' "$ANALYSIS" | sed -n 's/^RESET //p')
    elif printf '%s\n' "$COMMAND" | grep -qiE "git\s+(.*\s)?reset\s+(.*\s)?--hard"; then
        dirs="?"
    else
        dirs=""
    fi
    [ -z "$dirs" ] && return 0

    dirty=0
    while IFS= read -r d; do
        if [ "$d" = "?" ] || [ ! -d "$d" ] || ! command -v git >/dev/null 2>&1; then
            dirty=1; break
        fi
        if ! st=$(GIT_OPTIONAL_LOCKS=0 git -C "$d" status --porcelain --untracked-files=normal 2>/dev/null); then
            dirty=1; break
        fi
        if [ -n "$st" ]; then
            dirty=1; break
        fi
    done <<EOF
$dirs
EOF
    if [ "$dirty" -eq 1 ]; then
        ask_reason "git reset --hard with uncommitted changes, or in a repository the hook cannot determine: they would be lost."
    fi
}

# DROP DATABASE/TABLE/SCHEMA and TRUNCATE TABLE count only when a SQL client
# (mysql, mariadb, psql, sqlite3, prisma db execute ...) or a shell runs the
# text, not in grep patterns, here-docs into files or commit messages.
# Throwaway names (*_tmp, *_test, *scratch*) on a local server run; anything
# else, or a remote host (-h/--host, URL, ssh), the user confirms.
check_database_destruction() {
    if [ "$PARSED" -eq 1 ]; then
        if has "SQLDEL"; then
            block_command "delete all rows statement" "$COMMAND"
        fi
        if has "SQL ASK"; then
            ask_reason "SQL DROP or TRUNCATE on a database that is not a local throwaway database (*_tmp, *_test, *scratch*)."
        fi
        return 0
    fi

    if printf '%s\n' "$COMMAND" | grep -qiE "delete\s+from.*where\s+1\s*=\s*1"; then
        block_command "delete all rows statement" "$COMMAND"
    fi
    if printf '%s\n' "$COMMAND" | grep -qiE "drop\s+(database|table|schema)|truncate\s+table"; then
        ask_reason "SQL DROP or TRUNCATE in a command the hook cannot parse."
    fi
}

# Check for docker/container destruction
check_container_destruction() {
    # Docker system prune
    if printf '%s\n' "$CODE" | grep -qiE "docker\s+system\s+prune\s+(.*\s)?(-[a-z]*f|--force)"; then
        block_command "docker force system prune removes all unused data" "$COMMAND"
    fi

    # Docker remove all containers (needs the $( ), so raw text)
    if printf '%s\n' "$COMMAND" | grep -qiE "docker\s+rm\s+.*\$\(docker\s+ps"; then
        block_command "docker remove all containers command" "$COMMAND"
    fi

    # Kubernetes force delete
    if printf '%s\n' "$CODE" | grep -qiE "kubectl\s+delete\s+.*--force"; then
        block_command "kubectl force delete can cause data loss" "$COMMAND"
    fi
}

# Check for network/download risks (Anthropic recommends blocking curl/wget).
# Raw text on purpose: these rules look at redirections and pipes.
check_network_risks() {
    local cmd="$COMMAND"

    # curl downloads to sensitive locations
    if printf '%s\n' "$cmd" | grep -qiE "curl\s+.*>\s*/etc/|curl\s+.*>\s*/usr/|curl\s+.*>\s*/bin/"; then
        block_command "curl download to system directories" "$cmd"
    fi

    # wget downloads to sensitive locations
    if printf '%s\n' "$cmd" | grep -qiE "wget\s+.*-O\s*/etc/|wget\s+.*-O\s*/usr/|wget\s+.*-O\s*/bin/"; then
        block_command "wget download to system directories" "$cmd"
    fi

    # Piping untrusted content directly (Anthropic warns against this)
    if printf '%s\n' "$cmd" | grep -qiE "curl\s+.*\|\s*(sh|bash|zsh)|wget\s+.*\|\s*(sh|bash|zsh)"; then
        block_command "piping downloaded content to shell is dangerous" "$cmd"
    fi
}

# Check for process/system destruction
check_system_destruction() {
    # System shutdown/reboot: only as the command word. A bare 'shutdown\s+' also
    # matched subcommands such as 'xcrun simctl shutdown <device>', and 'halt\s+'
    # matched any text ending in "halt", for example a commit message with "Inhalt".
    if printf '%s\n' "$CODE" | grep -qiE "(^|[;&|(])[[:space:]]*(sudo[[:space:]]+)?(shutdown|reboot|halt|poweroff)([[:space:]]|$)"; then
        block_command "system shutdown/reboot command" "$COMMAND"
    fi

    # chmod 777 on system directories
    if printf '%s\n' "$COMMAND" | grep -qE "chmod\s+777\s+/"; then
        block_command "chmod 777 on system directories is dangerous" "$COMMAND"
    fi

    # Base64-decoded content that a shell or interpreter runs
    # (base64 -d | sh, bash -c "$(base64 -d ...)", eval, python -c with b64decode).
    # Mentioning base64 in a quoted argument or a bash -c that only decodes
    # into a file is no longer enough.
    if [ "$PARSED" -eq 1 ]; then
        if has "B64"; then
            block_command "base64-decoded content runs in a shell or interpreter" "$COMMAND"
        fi
    elif printf '%s\n' "$COMMAND" | grep -qiE "bash\s+-c\s+.*base64|sh\s+-c\s+.*base64"; then
        block_command "suspicious encoded bash execution" "$COMMAND"
    fi
}

# Recursive deletion (rm -r / -R / -rf / -fr / --recursive, any flag order).
# The awk analysis counts rm only as a command, not inside quoted arguments or
# here-docs of other commands (unless a shell or interpreter runs that text),
# and resolves relative targets against the session cwd or a preceding
# 'cd /absolute/path'. Inside the project, its worktree, the scratchpad or a
# temp directory it runs. Anywhere else, or when the targets cannot be
# resolved, the user confirms it.
check_recursive_delete() {
    [ "$RM_CANDIDATE" -eq 1 ] || return 0

    if [ "$PARSED" -eq 1 ]; then
        has "RM ASK" || return 0
    elif ! printf '%s\n' "$COMMAND" | grep -qiE '(^|[;&|(/]|[[:space:]])rm([[:space:]][^;&|]*)?[[:space:]](-[A-Za-z]*[rR]|--recursive)'; then
        # Not parseable: fall back to the plain text match.
        return 0
    fi

    ask_reason "Recursive deletion (rm -r) outside the project, its worktree, the session scratchpad and temp directories, of a whole worktree, or with targets the hook cannot resolve."
}

# Run all destructive command checks. Blocks exit at once; questions are
# collected and asked at the end.
check_filesystem_destruction
check_git_destruction
check_database_destruction
check_container_destruction
check_network_risks
check_system_destruction
check_git_reset
check_recursive_delete

if [ -n "$ASK_REASONS" ]; then
    # In permission modes where nobody is asked, a question becomes a block.
    case "$PERMISSION_MODE" in
        bypassPermissions|dontAsk)
            block_command "$ASK_REASONS" "$COMMAND"
            ;;
    esac
    log "ASK: $ASK_REASONS - Command: $COMMAND"
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"ask","permissionDecisionReason":"%s Please confirm."}}\n' "$ASK_REASONS"
    exit 0
fi

# If we get here, command is safe to execute
exit 0
