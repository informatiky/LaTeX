#!/bin/bash
# auto-commit.sh — commit a git repo every COMMIT_INTERVAL seconds, push every PUSH_INTERVAL.
#
# Lives in <repo>/.automation/. The repo is the folder above it unless REPO_PATH is set,
# so the same file works unchanged for "02 Writing" and "07 LaTeX".
#
# Logging: when not run from a terminal (e.g. by launchd), the script appends to
# auto-commit.log (activity) and auto-commit.error.log (problems) next to itself,
# every line timestamped. From a terminal it prints to the terminal instead.
#
# Written for macOS's /bin/bash 3.2: no associative arrays or other bash 4+ features.

set -uo pipefail

# ---- Configuration (environment variables override the defaults) ----
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_PATH="${REPO_PATH:-$(dirname "$SCRIPT_DIR")}"
COMMIT_INTERVAL="${COMMIT_INTERVAL:-30}"          # seconds between commit checks
PUSH_INTERVAL="${PUSH_INTERVAL:-600}"             # seconds between pushes
REMOTE="${REMOTE:-origin}"
GIT_TIMEOUT="${GIT_TIMEOUT:-120}"                 # max seconds for a local git command (status/add/commit)
PUSH_TIMEOUT="${PUSH_TIMEOUT:-300}"               # max seconds for git push
STALE_LOCK_AGE="${STALE_LOCK_AGE:-300}"           # git locks older than this are removed if no git is running
LOG_OUT="${LOG_OUT:-$SCRIPT_DIR/auto-commit.log}"
LOG_ERR="${LOG_ERR:-$SCRIPT_DIR/auto-commit.error.log}"
LOG_MAX_LINES="${LOG_MAX_LINES:-5000}"            # lines kept per log file
TRIM_INTERVAL="${TRIM_INTERVAL:-3600}"            # seconds between log trims
NOTIFY_COMMIT_AFTER="${NOTIFY_COMMIT_AFTER:-12}"  # failed commit cycles before a notification (0 = off);
                                                  # 12 x 30 s = 6 min, longer than STALE_LOCK_AGE, so a
                                                  # stale lock the script clears by itself never notifies
NOTIFY_PUSH_AFTER="${NOTIFY_PUSH_AFTER:-6}"       # failed pushes before a notification (0 = off); 6 ≈ 1 hour

REPO_NAME="$(basename "$REPO_PATH")"

# Never wait for a username/password prompt; fail instead
export GIT_TERMINAL_PROMPT=0

# Under launchd, write the logs ourselves in append mode, so trimming them in place is safe
# however launchd opened its own files.
if [[ ! -t 1 ]]; then
    exec >>"$LOG_OUT" 2>>"$LOG_ERR"
fi

# ---- Logging ----
ts()   { date "+%Y-%m-%d %H:%M:%S"; }
info() { echo "[$(ts)] $*"; }
warn() { echo "[$(ts)] WARNING: $*" >&2; }
err()  { echo "[$(ts)] ERROR: $*" >&2; }
# Write a command's (possibly multi-line) output to the error log, indented under the error
err_output() {
    [[ -n "$1" ]] || return 0
    while IFS= read -r line; do echo "[$(ts)]     $line" >&2; done <<< "$1"
}

# macOS notification, in the background so it can never stall the loop.
# Does nothing where osascript is missing.
notify() {
    command -v osascript >/dev/null 2>&1 || return 0
    osascript -e 'on run argv' \
              -e 'display notification (item 1 of argv) with title (item 2 of argv)' \
              -e 'end run' "$1" "Auto-commit: $REPO_NAME" >/dev/null 2>&1 &
}

# ---- Failure tracking: notify once after N consecutive failures, and once on recovery ----
# Read indirectly in track()
# shellcheck disable=SC2034
{ FAILS_commit=0; NOTIFIED_commit=0; FAILS_push=0; NOTIFIED_push=0; }
# track <commit|push> <ok|fail> [threshold] [message]
track() {
    local name=$1 result=$2 threshold=${3:-0} msg=${4:-}
    local fails_var="FAILS_$name" notified_var="NOTIFIED_$name"
    local fails=${!fails_var} notified=${!notified_var}
    if [[ $result == ok ]]; then
        (( fails > 0 )) && info "$name working again after $fails failed attempt(s)."
        (( notified )) && notify "Working again ($name)."
        fails=0; notified=0
    else
        fails=$((fails + 1))
        if (( threshold > 0 && fails >= threshold && !notified )); then
            notify "$msg"
            notified=1
        fi
    fi
    printf -v "$fails_var" '%s' "$fails"
    printf -v "$notified_var" '%s' "$notified"
}

# ---- Helpers ----
# SIGTERM a process and everything it started (hooks, ssh, ...), children first so that
# none of them escape by being re-parented
kill_tree() {
    local child
    for child in $(pgrep -P "$1" 2>/dev/null); do kill_tree "$child"; done
    kill -TERM "$1" 2>/dev/null
}

# Run git with a time limit: GIT_TIMEOUT, or PUSH_TIMEOUT for push.
# Sets OUT to its combined output and returns its exit code; 143 means it was stopped by the
# timeout (SIGTERM, which makes git remove its own lock files on the way out).
# Output goes to a file, not a pipe: a leftover child holding a pipe open would block us.
OUT=""
git_t() {
    local secs=$GIT_TIMEOUT pid watcher rc
    [[ $1 == push ]] && secs=$PUSH_TIMEOUT
    git "$@" >"$OUT_FILE" 2>&1 </dev/null &
    pid=$!
    ( trap 'kill "$s" 2>/dev/null; exit 0' TERM
      sleep "$secs" & s=$!
      wait "$s"
      kill_tree "$pid" ) >/dev/null 2>&1 &
    watcher=$!
    # A TERM from launchd interrupts wait; keep waiting so git always finishes cleanly
    wait "$pid"; rc=$?
    while kill -0 "$pid" 2>/dev/null; do wait "$pid"; rc=$?; done
    kill -TERM "$watcher" 2>/dev/null
    wait "$watcher" 2>/dev/null
    OUT=$(cat "$OUT_FILE" 2>/dev/null)
    return $rc
}

# Log a failed git command with its output; notes when it was stopped by the timeout
git_failed() {  # git_failed <what> <exit code> <output>
    if (( $2 == 143 )); then
        err "$1 timed out and was stopped:"
    else
        err "$1 failed (exit $2):"
    fi
    err_output "$3"
}

# True if any live git process is running on this machine (zombies hold no locks, so they
# don't count). macOS ps shows the full executable path in comm, Linux just the name.
git_running() {
    ps -axo stat=,comm= 2>/dev/null | awk '$1 !~ /^Z/ && $2 ~ /(^|\/)git$/ { found = 1 } END { exit !found }'
}

# Seconds since a file was last modified (GNU stat first, then BSD/macOS stat)
file_age() {
    local mtime
    mtime=$(stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null) || return 1
    echo $(( $(date +%s) - mtime ))
}

# Keep the last LOG_MAX_LINES lines of each log, rewriting the file in place
trim_logs() {
    local f tmp lines
    for f in "$LOG_OUT" "$LOG_ERR"; do
        [[ -f "$f" ]] || continue
        lines=$(wc -l < "$f" 2>/dev/null) || continue
        (( lines > LOG_MAX_LINES )) || continue
        tmp=$(mktemp) || continue
        tail -n "$LOG_MAX_LINES" "$f" > "$tmp" && cat "$tmp" > "$f"
        rm -f "$tmp"
    done
}

# Returns 1 if a git lock blocks this cycle. Removes locks older than STALE_LOCK_AGE
# when no git process is running anywhere (a git killed mid-write leaves its lock behind).
handle_locks() {
    local branch=$1 lock age blocked=0
    for lock in "$DOTGIT/index.lock" "$DOTGIT/HEAD.lock" "$DOTGIT/packed-refs.lock" \
                "$DOTGIT/refs/heads/$branch.lock" "$DOTGIT/refs/remotes/$REMOTE/$branch.lock"; do
        [[ -e "$lock" ]] || continue
        age=$(file_age "$lock") || age=0
        if (( age >= STALE_LOCK_AGE )) && ! git_running; then
            if rm -f "$lock"; then
                warn "Removed stale lock ${lock#"$REPO_PATH"/} (${age}s old, no git process running)."
            else
                err "Stale lock ${lock#"$REPO_PATH"/} could not be removed."
                blocked=1
            fi
        else
            warn "Lock ${lock#"$REPO_PATH"/} present (${age}s old); skipping this cycle."
            blocked=1
        fi
    done
    return $blocked
}

# Returns 1 if the repo is mid-merge/cherry-pick/revert (committing would finish it blindly)
repo_idle() {
    local f
    for f in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do
        if [[ -e "$DOTGIT/$f" ]]; then
            warn "$f exists (operation in progress); not committing until it is finished."
            return 1
        fi
    done
    return 0
}

commit_changes() {
    local rc hash stat
    # --untracked-files=normal: new files are seen even if status.showUntrackedFiles is off
    git_t status --porcelain --untracked-files=normal; rc=$?
    (( rc == 0 )) || { git_failed "git status" "$rc" "$OUT"; return 1; }
    [[ -z "$OUT" ]] && return 0                       # nothing changed; stay quiet

    git_t add --all; rc=$?
    (( rc == 0 )) || { git_failed "git add" "$rc" "$OUT"; return 1; }
    git diff --cached --quiet && return 0             # nothing actually staged

    git_t commit -q -m "Auto-commit: $(ts)"; rc=$?
    (( rc == 0 )) || { git_failed "git commit" "$rc" "$OUT"; return 1; }
    hash=$(git rev-parse --short HEAD)
    stat=$(git show --shortstat --format= HEAD | sed 's/^ *//')
    info "Committed $hash: $stat"
}

push_changes() {
    local branch=$1 ahead rc
    # Commits not yet on the remote; if the remote branch is unknown, count all of them
    ahead=$(git rev-list --count "refs/remotes/$REMOTE/$branch..HEAD" 2>/dev/null) \
        || ahead=$(git rev-list --count HEAD 2>/dev/null) || ahead=0
    (( ahead > 0 )) || return 0

    git_t push -q "$REMOTE" "$branch"; rc=$?
    if (( rc != 0 )); then
        git_failed "git push ($ahead unpushed commit(s))" "$rc" "$OUT"
        if [[ $OUT == *rejected* || $OUT == *"fetch first"* || $OUT == *non-fast-forward* ]]; then
            err "The remote has commits this Mac does not. Pull and merge by hand; this script never merges."
        fi
        return 1
    fi
    info "Pushed $ahead commit(s) to $REMOTE/$branch."
}

# ---- Startup ----
cd "$REPO_PATH" || { err "Cannot cd to $REPO_PATH"; exit 1; }
DOTGIT=$(git rev-parse --absolute-git-dir 2>/dev/null) || { err "$REPO_PATH is not a git repository"; exit 1; }

# One instance per repo (a second one would fight over git's locks). The PID file sits in the
# per-user temp folder, and a PID only counts if it is really this script (PIDs get reused).
PID_DIR="$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null)" || PID_DIR=""
[[ -d "$PID_DIR" ]] || PID_DIR="${TMPDIR:-/tmp}"
PIDFILE="${PID_DIR%/}/auto-commit-$(printf '%s' "$REPO_PATH" | cksum | cut -d' ' -f1).pid"
old_pid=$(cat "$PIDFILE" 2>/dev/null) || old_pid=""
if [[ $old_pid =~ ^[0-9]+$ ]] && (( old_pid != $$ )) && kill -0 "$old_pid" 2>/dev/null \
   && [[ "$(ps -p "$old_pid" -o command= 2>/dev/null)" == *auto-commit* ]]; then
    err "Already running for $REPO_PATH (PID $old_pid); exiting."
    exit 1
fi
echo $$ > "$PIDFILE"
OUT_FILE=$(mktemp) || { err "Cannot create a temp file"; exit 1; }
trap 'rm -f "$OUT_FILE"; [[ "$(cat "$PIDFILE" 2>/dev/null)" == "$$" ]] && rm -f "$PIDFILE"' EXIT

# On launchd stop or Ctrl-C: let a running git command finish, then exit cleanly
STOP=0
trap 'STOP=1' TERM INT

info "Started (PID $$) for $REPO_PATH: commit check every ${COMMIT_INTERVAL}s, push every ${PUSH_INTERVAL}s."

# The logs must be ignored by git, or each log line would show up as a change and get committed
for f in "$LOG_OUT" "$LOG_ERR"; do
    case "$f" in
        "$REPO_PATH"/*)
            if [[ -e "$f" ]] && ! git check-ignore -q -- "$f"; then
                warn "${f#"$REPO_PATH"/} is not ignored by git, so it will be committed every cycle. Add it to .gitignore."
            fi ;;
    esac
done

last_push=0    # 0 = push on the first cycle, so anything left from before a restart goes out right away
last_trim=0

# ---- Main loop ----
while (( !STOP )); do
    now=$(date +%s)

    if (( now - last_trim >= TRIM_INTERVAL )); then
        trim_logs
        last_trim=$now
    fi

    branch=$(git symbolic-ref --short -q HEAD)
    if [[ -z "$branch" ]]; then
        err "HEAD is detached (or a rebase is in progress); not committing or pushing."
        track commit fail "$NOTIFY_COMMIT_AFTER" "Not committing: HEAD is detached. See auto-commit.error.log."
    elif ! handle_locks "$branch"; then
        track commit fail "$NOTIFY_COMMIT_AFTER" "Commits blocked by a git lock. See auto-commit.error.log."
    elif ! repo_idle; then
        track commit fail "$NOTIFY_COMMIT_AFTER" "Not committing: a merge is in progress. See auto-commit.error.log."
    elif commit_changes; then
        track commit ok
    else
        track commit fail "$NOTIFY_COMMIT_AFTER" "Commits are failing. See auto-commit.error.log."
    fi

    # Push on its own schedule, even if this cycle's commit failed (earlier commits still go out)
    # (Skipped once a stop was requested: a slow push could outlast launchd's shutdown grace period.)
    if [[ -n "$branch" ]] && (( !STOP && now - last_push >= PUSH_INTERVAL )); then
        if push_changes "$branch"; then
            track push ok
        else
            track push fail "$NOTIFY_PUSH_AFTER" "Pushes have been failing for about an hour. See auto-commit.error.log."
        fi
        last_push=$now
    fi

    (( STOP )) && break
    sleep "$COMMIT_INTERVAL" &
    wait $! 2>/dev/null
    kill $! 2>/dev/null
done

info "Stopped."
