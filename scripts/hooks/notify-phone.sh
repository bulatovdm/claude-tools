#!/bin/bash

set -euo pipefail

readonly NOTIFY_CONFIG="${CLAUDE_NOTIFY_CONFIG:-$HOME/.claude/notify.env}"
readonly NOTIFY_STATE_DIR="${CLAUDE_NOTIFY_STATE_DIR:-/tmp/claude-notify}"
readonly DEFAULT_IDLE_NOTIFY_SECONDS=30
readonly DEFAULT_BACKGROUND_WAIT_LIMIT_SECONDS=900
readonly BACKGROUND_RECHECK_SECONDS=15
readonly WAITING_FOR_REPLY="💬 Waiting for your reply"
readonly WAITING_WITH_TASK_RUNNING="💬 Waiting for your reply (a background task is still running)"
readonly DEFAULT_NTFY_SERVER="https://ntfy.sh"
# ntfy shows the tag as an emoji before the title: ⚠️ marks a dialog that
# blocks Claude until you act, among the frequent "waiting for your reply".
readonly ACTION_REQUIRED_NTFY_TAG="warning"
readonly REQUEST_TIMEOUT_SECONDS=10
readonly SEND_ERROR_LOG="$NOTIFY_STATE_DIR/last-send-error"
readonly BACKGROUND_TASK_MARKER="shell-snapshots/snapshot-"
readonly MAX_PROCESS_DEPTH=10
readonly TRANSCRIPT_TAIL_LINES=200
# Claude Code re-appends title entries throughout the transcript, so the tail
# holds the current ones; grepping a multi-hundred-MB file takes seconds.
readonly TITLE_SEARCH_TAIL_BYTES=5000000
readonly ACTIVITY_SEARCH_TAIL_BYTES=2000000

# Only the notification type and project name leave the machine: Claude's
# message can contain commands and file paths, which may be private.
# idle_prompt is left out: Claude Code sends it after a fixed 60 s, so the
# Stop handler below reports a waiting reply on its own, shorter timer.
describe_notification() {
    local notification_type=$1 transcript=$2
    case "$notification_type" in
        permission_prompt)      describe_permission_prompt "$transcript" ;;
        elicitation_dialog)     echo "📝 MCP server asks for input" ;;
        elicitation_url_dialog) echo "🌐 MCP server asks to open a URL" ;;
        agent_needs_input)      echo "🙋 Background session needs input" ;;
        *)                      return 1 ;;
    esac
}

find_claude_pid() {
    local pid=$PPID depth
    for ((depth = 0; depth < MAX_PROCESS_DEPTH; depth++)); do
        [[ "$pid" -gt 1 ]] || return 1
        if [[ "$(basename "$(ps -o comm= -p "$pid")")" == "claude" ]]; then
            echo "$pid"
            return 0
        fi
        pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
    done
    return 1
}

list_process_tree() {
    local pid=$1 child
    echo "$pid"
    for child in $(pgrep -P "$pid"); do
        list_process_tree "$child"
    done
}

# A background server (dev server, etc.) is not something Claude waits on.
listens_on_tcp() {
    local pids
    pids=$(list_process_tree "$1" | paste -sd, -)
    lsof -a -nP -iTCP -sTCP:LISTEN -p "$pids" > /dev/null 2>&1
}

process_started_at() {
    LC_ALL=C date -j -f "%a %b %e %T %Y" "$(LC_ALL=C ps -o lstart= -p "$1" | sed 's/ *$//')" +%s 2> /dev/null
}

# Monitor streams stdout to Claude Code over a socket; a background Bash
# command writes it to a tasks/*.output file.
is_monitor() {
    [[ "$(lsof -a -p "$1" -d 1 -Ft 2> /dev/null | sed -n 's/^t//p')" != "REG" ]]
}

# Claude Code's own guidance: one awaited event is a background Bash command,
# a Monitor is a stream of events, in practice a listener re-armed every
# 30 min, which would mute the session for good. Only a Bash command started
# after your last prompt counts; older ones are leftovers (a forgotten
# until-loop). A task listening on TCP (a dev server) is never awaited.
is_awaited_task() {
    local task_pid=$1 last_prompt_at=$2
    [[ -n "$last_prompt_at" ]] || return 1
    is_monitor "$task_pid" && return 1
    listens_on_tcp "$task_pid" && return 1
    [[ "$(process_started_at "$task_pid")" -ge "$last_prompt_at" ]]
}

# Monitors and background Bash commands run as children of the claude process.
has_awaited_background_task() {
    local session_id=$1 claude_pid task_pid last_prompt_at
    claude_pid=$(find_claude_pid) || return 1
    last_prompt_at=$(cat "$NOTIFY_STATE_DIR/$session_id.prompted" 2> /dev/null || true)
    for task_pid in $(pgrep -P "$claude_pid" -f "$BACKGROUND_TASK_MARKER"); do
        is_awaited_task "$task_pid" "$last_prompt_at" && return 0
    done
    return 1
}

# Claude Code raises the same permission_prompt for a question with options
# and for a plan to approve; the tool call still waiting for its result tells
# them apart.
describe_permission_prompt() {
    case "$(find_unanswered_tool "$1")" in
        AskUserQuestion) echo "❓ Claude asks you a question" ;;
        ExitPlanMode)    echo "📋 Plan awaits your approval" ;;
        *)               echo "🔐 Needs permission" ;;
    esac
}

find_unanswered_tool() {
    local transcript=$1
    [[ -f "$transcript" ]] || return 0
    tail -n "$TRANSCRIPT_TAIL_LINES" "$transcript" | jq -rs '
        [.[] | select(.type == "user") | .message.content | arrays | .[]
             | select(.type == "tool_result") | .tool_use_id] as $answered
        | [.[] | select(.type == "assistant") | .message.content[]?
               | select(.type == "tool_use")] | last
        | select(. != null and (.id | IN($answered[]) | not)) | .name
    ' 2> /dev/null || true
}

waits_for_loop_wakeup() {
    local transcript=$1
    [[ -f "$transcript" ]] || return 1
    tail -n "$TRANSCRIPT_TAIL_LINES" "$transcript" | jq -rs '
        [.[] | select(.type == "assistant") | .message.content[]?
             | select(.type == "tool_use")] | last
        | select(.name == "ScheduleWakeup" and .input.stop != true) | .name
    ' 2>/dev/null | grep -q .
}

# A /rename title wins over the auto-generated one; the latest entry of each counts.
find_session_title() {
    local transcript=$1 title_entries title
    [[ -f "$transcript" ]] || return 0
    title_entries=$(tail -c "$TITLE_SEARCH_TAIL_BYTES" "$transcript" \
        | LC_ALL=C grep -F -e '"type":"custom-title"' -e '"type":"ai-title"' || true)
    title=$(grep -F '"type":"custom-title"' <<< "$title_entries" | tail -n 1 | jq -r '.customTitle // empty' 2>/dev/null || true)
    if [[ -z "$title" ]]; then
        title=$(grep -F '"type":"ai-title"' <<< "$title_entries" | tail -n 1 | jq -r '.aiTitle // empty' 2>/dev/null || true)
    fi
    echo "$title"
}


# claude -p runs (scripts, automations) end with Stop too, but nobody waits on them.
is_print_mode() {
    local claude_pid
    claude_pid=$(find_claude_pid) || return 1
    ps -o args= -p "$claude_pid" | grep -qE '(^| )(-p|--print)( |$)'
}

# Monitor events and finished background tasks start a new turn without a
# prompt from you; such a turn writes user/assistant entries to the transcript.
session_resumed_since() {
    local transcript=$1 since=$2
    [[ -f "$transcript" ]] || return 1
    tail -c "$ACTIVITY_SEARCH_TAIL_BYTES" "$transcript" | jq -Rr --argjson since "$since" '
        fromjson? | select(.type == "user" or .type == "assistant") | .timestamp // empty
        | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601 | select(. > $since)
    ' 2>/dev/null | grep -q .
}

send_ntfy() {
    local title=$1 body=$2 tag=$3
    local payload
    payload=$(jq -nc --arg topic "$NTFY_TOPIC" --arg title "$title" --arg message "$body" --arg tag "$tag" \
        '{topic: $topic, title: $title, message: $message, priority: 4}
         + (if $tag == "" then {} else {tags: [$tag]} end)')
    curl -fsS --max-time "$REQUEST_TIMEOUT_SECONDS" \
        -H "Content-Type: application/json" \
        -d "$payload" "${NTFY_SERVER:-$DEFAULT_NTFY_SERVER}" > /dev/null
}

# A failed push (ntfy's daily quota answers 429) must not surface in Claude
# Code as a failed hook on every turn, nor stop the other channel: the error
# is kept in the state dir instead.
send_quietly() {
    local channel=$1
    shift
    local error
    error=$("$@" 2>&1) && return 0
    mkdir -p "$NOTIFY_STATE_DIR"
    printf '%s %s: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$channel" "$error" > "$SEND_ERROR_LOG" 2> /dev/null || true
}

send_telegram() {
    local title=$1 body=$2
    curl -fsS --max-time "$REQUEST_TIMEOUT_SECONDS" \
        --data-urlencode "chat_id=$TELEGRAM_CHAT_ID" \
        --data-urlencode "text=$title — $body" \
        "https://api.telegram.org/bot$TELEGRAM_BOT_TOKEN/sendMessage" > /dev/null
}

# The session's cwd follows every cd (packages/server/src), so the project is
# taken from where the session started, resolved to its repository root. A
# worktree is named after the repository it belongs to, plus its own name.
describe_project() {
    local project_dir=$1 git_paths common_dir top_level main_root
    git_paths=$(git -C "$project_dir" rev-parse --path-format=absolute --git-common-dir --show-toplevel 2> /dev/null) || {
        basename "$project_dir"
        return 0
    }
    common_dir=$(sed -n 1p <<< "$git_paths")
    top_level=$(sed -n 2p <<< "$git_paths")
    main_root=$top_level
    if [[ "$(basename "$common_dir")" == ".git" ]]; then
        main_root=$(dirname "$common_dir")
    fi

    if [[ "$top_level" != "$main_root" ]]; then
        echo "$(basename "$main_root") ($(basename "$top_level"))"
    else
        basename "$top_level"
    fi
}

notify() {
    local cwd=$1 transcript=$2 body=$3 ntfy_tag=${4:-}
    local title session_title
    title="Claude · $(describe_project "${CLAUDE_PROJECT_DIR:-${cwd:-$PWD}}")"
    session_title=$(find_session_title "$transcript")
    if [[ -n "$session_title" ]]; then
        title="$title · $session_title"
    fi

    if [[ -n "${NTFY_TOPIC:-}" ]]; then
        send_quietly ntfy send_ntfy "$title" "$body" "$ntfy_tag"
    fi
    if [[ -n "${TELEGRAM_BOT_TOKEN:-}" && -n "${TELEGRAM_CHAT_ID:-}" ]]; then
        send_quietly telegram send_telegram "$title" "$body"
    fi
}

handle_notification() {
    local cwd=$1 transcript=$2 notification_type=$3 body
    body=$(describe_notification "$notification_type" "$transcript") || return 0
    notify "$cwd" "$transcript" "$body" "$ACTION_REQUIRED_NTFY_TAG"
}

# The pending file holds a token of the latest Stop; a newer Stop or your
# prompt replaces or removes it, which cancels the earlier wait. While a
# background command Claude waits on runs, the report is held back: when it
# ends, Claude resumes and the next Stop reports instead. A command still
# running after the limit gets reported anyway.
handle_stop() {
    local cwd=$1 transcript=$2 session_id=$3
    is_print_mode && return 0

    local pending_file="$NOTIFY_STATE_DIR/$session_id.pending"
    local notified_file="$NOTIFY_STATE_DIR/$session_id.notified"
    local stopped_at token
    stopped_at=$(date +%s)
    token="$stopped_at-$$"
    mkdir -p "$NOTIFY_STATE_DIR"
    echo "$token" > "$pending_file"

    sleep "${IDLE_NOTIFY_SECONDS:-$DEFAULT_IDLE_NOTIFY_SECONDS}"

    local wait_limit=${BACKGROUND_WAIT_LIMIT_SECONDS:-$DEFAULT_BACKGROUND_WAIT_LIMIT_SECONDS}
    local body=$WAITING_FOR_REPLY waited remaining
    while true; do
        [[ "$(cat "$pending_file" 2> /dev/null)" == "$token" ]] || return 0
        session_resumed_since "$transcript" "$stopped_at" && return 0
        waits_for_loop_wakeup "$transcript" && return 0
        has_awaited_background_task "$session_id" || break

        waited=$(($(date +%s) - stopped_at))
        if ((waited >= wait_limit)); then
            body=$WAITING_WITH_TASK_RUNNING
            break
        fi
        remaining=$((wait_limit - waited))
        sleep $((remaining < BACKGROUND_RECHECK_SECONDS ? remaining : BACKGROUND_RECHECK_SECONDS))
    done

    rm -f "$pending_file"
    # One report per prompt: turns that a listener's events start later
    # would otherwise repeat it several times an hour.
    [[ -f "$notified_file" ]] && return 0
    touch "$notified_file"
    notify "$cwd" "$transcript" "$body"
}

# UserPromptSubmit also fires for prompts nobody typed: Monitor events,
# finished background commands and subagent reports (<task-notification>),
# and messages from other sessions. Counting them as yours made every
# listener event look like a reply.
is_typed_prompt() {
    local prompt=$1
    prompt="${prompt#"${prompt%%[![:space:]]*}"}"
    case "$prompt" in
        "<task-notification"* | "<cross-session-message"* | "Another Claude session sent a message"*) return 1 ;;
    esac
    return 0
}

record_prompt() {
    local session_id=$1
    mkdir -p "$NOTIFY_STATE_DIR"
    rm -f "$NOTIFY_STATE_DIR/$session_id.pending" "$NOTIFY_STATE_DIR/$session_id.notified"
    date +%s > "$NOTIFY_STATE_DIR/$session_id.prompted"
}

main() {
    local input
    input=$(cat)

    [[ -f "$NOTIFY_CONFIG" ]] || exit 0
    # shellcheck source=/dev/null
    source "$NOTIFY_CONFIG"

    local event cwd transcript session_id
    event=$(jq -r '.hook_event_name // empty' <<< "$input")
    cwd=$(jq -r '.cwd // empty' <<< "$input")
    transcript=$(jq -r '.transcript_path // empty' <<< "$input")
    session_id=$(jq -r '.session_id // empty' <<< "$input")
    [[ -n "$session_id" ]] || exit 0

    case "$event" in
        Notification)
            handle_notification "$cwd" "$transcript" "$(jq -r '.notification_type // empty' <<< "$input")" ;;
        Stop)
            handle_stop "$cwd" "$transcript" "$session_id" ;;
        UserPromptSubmit)
            if is_typed_prompt "$(jq -r '.prompt // empty' <<< "$input")"; then
                record_prompt "$session_id"
            fi ;;
    esac
}

# On one line: bash reads a script as it runs, so if the file is replaced
# during the Stop wait, nothing after main is read from the new contents.
main; exit
