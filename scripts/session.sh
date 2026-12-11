#!/bin/bash

set -euo pipefail

readonly SCRIPT_NAME=$(basename "$0")
readonly VERSION="1.3.1"
readonly HISTORY_FILE="$HOME/.claude/history.jsonl"
readonly PROJECTS_DIR="$HOME/.claude/projects"
readonly SESSION_CACHE_DIR="$HOME/.claude/statusline-cache"
# Covers a record that was still being written when the previous scan stopped
readonly TITLE_RESCAN_OVERLAP_BYTES=65536

readonly COLOR_GREEN="\033[32m"
readonly COLOR_YELLOW="\033[33m"
readonly COLOR_RED="\033[31m"
readonly COLOR_CYAN="\033[36m"
readonly COLOR_DIM="\033[2m"
readonly COLOR_ITALIC="\033[3m"
readonly COLOR_BOLD="\033[1m"
readonly COLOR_RESET="\033[0m"

show_help() {
    cat << EOF
Usage: $SCRIPT_NAME [OPTIONS]

Interactive session picker for Claude Code.
Reads ~/.claude/history.jsonl, groups by session, shows an interactive list.

Options:
    -a, --all           Show sessions from all projects
    -p, --project PATH  Show sessions for a specific project path
    -n, --limit N       Max sessions to show (default: 30)
    -l, --list          List sessions without interactive picker
    -h, --help          Show this help message
    -v, --version       Show version

Without flags, shows sessions for the current directory.

Examples:
    $SCRIPT_NAME                    # sessions for current project
    $SCRIPT_NAME --all              # all sessions across projects
    $SCRIPT_NAME --list             # non-interactive list
    $SCRIPT_NAME -n 50              # show up to 50 sessions

EOF
}

show_version() {
    echo "$SCRIPT_NAME version $VERSION"
}

die() {
    echo -e "${COLOR_RED}Error:${COLOR_RESET} $1" >&2
    exit 1
}

# Claude Code does not restore a session's own effort on resume — it replays
# the global effortLevel from settings.json, written by whichever session ran
# last. Read the actual level from the session transcript and pass it via
# --effort, which scopes it to this launch without touching the global file.
session_effort_level() {
    local sid=$1

    local transcript
    transcript=$(find "$PROJECTS_DIR" -maxdepth 2 -name "${sid}.jsonl" -type f 2>/dev/null | head -1) || true
    [[ -z "$transcript" ]] && return 0

    grep -o '"effort":"[a-z]*"' "$transcript" 2>/dev/null | tail -1 | sed 's/.*:"//; s/"$//' || true
}

# Thinking has no launch flag or env var, so the only handle is the global
# alwaysThinkingEnabled in settings.json. Restore it from the statusline's
# per-session cache in ~/.claude/statusline-cache (survives reboot).
restore_session_thinking() {
    local sid=$1
    local settings_file="$HOME/.claude/settings.json"

    [[ -f "$settings_file" ]] || return 0

    local thinking_cache="$SESSION_CACHE_DIR/thinking-${sid}"
    # Legacy location before the statusline cache moved out of /tmp
    [[ -f "$thinking_cache" ]] || thinking_cache="/tmp/claude-thinking-${sid}"
    [[ -f "$thinking_cache" ]] || return 0
    local thinking
    thinking=$(cat "$thinking_cache")
    [[ "$thinking" == "0" || "$thinking" == "1" ]] || return 0

    local updated
    updated=$(jq --arg thinking "$thinking" \
        '.alwaysThinkingEnabled = ($thinking == "1")' \
        "$settings_file" 2>/dev/null) || return 0
    [[ -z "$updated" ]] && return 0

    local tmp
    tmp=$(mktemp) || return 0
    echo "$updated" > "$tmp" && mv "$tmp" "$settings_file"

    local thinking_label="off"
    [[ "$thinking" == "1" ]] && thinking_label="on"
    echo -e "${COLOR_DIM}Restored thinking: ${thinking_label}${COLOR_RESET}"
}

launch_resume() {
    local sid=$1

    restore_session_thinking "$sid"

    local effort
    effort=$(session_effort_level "$sid")

    if [[ -n "$effort" ]]; then
        echo -e "${COLOR_DIM}Session effort: ${effort}${COLOR_RESET}"
        exec claude --effort "$effort" --resume "$sid"
    fi
    exec claude --resume "$sid"
}

check_requirements() {
    if ! command -v jq &>/dev/null; then
        die "jq is required. Install: brew install jq"
    fi
    if [[ ! -f "$HISTORY_FILE" ]]; then
        die "History file not found: $HISTORY_FILE"
    fi
}

prune_stale_cache() {
    [[ -d "$SESSION_CACHE_DIR" ]] || return 0
    find "$SESSION_CACHE_DIR" -type f -mtime +30 -delete 2>/dev/null || true
}

build_session_list() {
    local filter_project="${1:-}"
    local limit="${2:-30}"

    # A substring match would let /a/site-agent pick up /a/site-agent-mcp
    local project_root="${filter_project%/}"
    [[ -n "$filter_project" && -z "$project_root" ]] && project_root="/"

    jq -r --arg proj "$project_root" '
        select(.sessionId != null and .sessionId != "")
        | select(
            ($proj == "") or ($proj == "/") or
            ((.project // "") as $p | $p == $proj or ($p | startswith($proj + "/")))
        )
        | [.sessionId, (.timestamp | tostring), (.project // ""), (.display // "" | .[:300] | gsub("[\t\n]"; " "))]
        | @tsv
    ' "$HISTORY_FILE" | awk -F'\t' '
    {
        sid = $1
        ts = $2
        proj = $3
        display = $4

        if (!(sid in first_ts) || ts + 0 < first_ts[sid] + 0) {
            first_ts[sid] = ts
        }
        if (!(sid in last_ts) || ts + 0 > last_ts[sid] + 0) {
            last_ts[sid] = ts
        }
        count[sid]++
        projects[sid] = proj

        if (!(sid in preview)) {
            if (display != "" && display != "/exit" && display != "/clear" && display != "/resume" && length(display) > 3) {
                preview[sid] = display
            }
        }
        if (display != "" && display != "/exit" && display != "/clear" && display != "/resume" && length(display) > 3) {
            if (!(sid in best_preview) || length(display) > length(best_preview[sid])) {
                if (length(display) > 5) {
                    best_preview[sid] = display
                }
            }
        }
    }
    END {
        for (sid in first_ts) {
            p = best_preview[sid]
            if (p == "") p = preview[sid]
            if (p == "") p = "(no preview)"
            printf "%s\t%s\t%s\t%d\t%s\t%s\n", last_ts[sid], first_ts[sid], sid, count[sid], projects[sid], p
        }
    }
    ' | sort -t$'\t' -k1 -rn | awk -v max="$limit" 'NR <= max'
}

format_timestamp() {
    local ts_ms="$1"
    local ts_sec=$((ts_ms / 1000))
    if [[ "$(uname)" == "Darwin" ]]; then
        date -r "$ts_sec" "+%Y-%m-%d %H:%M" 2>/dev/null || echo "unknown"
    else
        date -d "@$ts_sec" "+%Y-%m-%d %H:%M" 2>/dev/null || echo "unknown"
    fi
}

format_duration() {
    local first_ms="$1"
    local last_ms="$2"
    local diff_sec=$(( (last_ms - first_ms) / 1000 ))

    if [[ $diff_sec -lt 60 ]]; then
        echo "<1m"
    elif [[ $diff_sec -lt 3600 ]]; then
        echo "$((diff_sec / 60))m"
    else
        local h=$((diff_sec / 3600))
        local m=$(( (diff_sec % 3600) / 60 ))
        echo "${h}h${m}m"
    fi
}

print_wrapped_preview() {
    local text="$1"
    local padding="$2"
    local width="$3"
    local truncated="${4:-false}"

    while [[ ${#text} -gt 0 ]]; do
        if [[ ${#text} -le $width ]]; then
            local suffix=""
            if [[ "$truncated" == "true" ]]; then
                suffix="…"
            fi
            printf "%s\033[38;5;250m${COLOR_ITALIC}%s%s${COLOR_RESET}\n" "$padding" "$text" "$suffix"
            break
        fi
        printf "%s\033[38;5;250m${COLOR_ITALIC}%s${COLOR_RESET}\n" "$padding" "${text:0:$width}"
        text="${text:$width}"
    done
}

extract_project_name() {
    local full_path="$1"
    basename "$full_path" 2>/dev/null || echo "$full_path"
}

# /rename appends a new custom-title record, so the last one in the file wins.
# Transcripts are append-only and can reach hundreds of MB, so remember how far
# each one was scanned and read only the new tail next time.
unscanned_tail() {
    local transcript=$1
    local from_byte=$2

    # grep reading the file directly is several times faster than through a pipe
    if [[ $from_byte -le 0 ]]; then
        LC_ALL=C grep -F '"type":"custom-title"' "$transcript" || true
        return 0
    fi
    tail -c +$((from_byte + 1)) "$transcript"
}

latest_custom_title() {
    local transcript=$1
    local cache_file=$2

    local scanned_bytes=0 title=""
    if [[ -f "$cache_file" ]]; then
        IFS=$'\t' read -r scanned_bytes title < "$cache_file" || true
        [[ "$scanned_bytes" =~ ^[0-9]+$ ]] || scanned_bytes=0
    fi

    local size
    size=$(wc -c < "$transcript" | tr -d ' ')
    if [[ "$size" -lt "$scanned_bytes" ]]; then
        scanned_bytes=0
        title=""
    fi

    if [[ "$size" -gt "$scanned_bytes" ]]; then
        local rescan_from=$((scanned_bytes - TITLE_RESCAN_OVERLAP_BYTES))
        local tail_title
        tail_title=$(unscanned_tail "$transcript" "$rescan_from" \
            | grep -F '"type":"custom-title"' \
            | jq -r 'select(.type == "custom-title") | .customTitle // empty | gsub("[\t\n\r]"; " ")' 2>/dev/null \
            | tail -1) || true
        [[ -n "$tail_title" ]] && title=$tail_title
        printf '%s\t%s\n' "$size" "$title" > "$cache_file" 2>/dev/null || true
    fi

    printf '%s' "$title"
}

load_session_titles() {
    local session_ids_str="$1"

    mkdir -p "$SESSION_CACHE_DIR" 2>/dev/null || true

    local sid transcript title
    local IFS=','
    for sid in $session_ids_str; do
        for transcript in "$PROJECTS_DIR"/*/"${sid}.jsonl"; do
            [[ -f "$transcript" ]] || continue
            title=$(latest_custom_title "$transcript" "$SESSION_CACHE_DIR/title-${sid}")
            if [[ -n "$title" ]]; then
                printf '%s\t%s\n' "$sid" "$title"
            fi
            break
        done
    done
}

display_sessions() {
    local filter_project="$1"
    local limit="$2"
    local interactive="$3"

    local data
    data=$(build_session_list "$filter_project" "$limit")

    if [[ -z "$data" ]]; then
        echo -e "${COLOR_YELLOW}No sessions found.${COLOR_RESET}"
        if [[ -n "$filter_project" ]]; then
            echo -e "${COLOR_DIM}Project filter: $filter_project${COLOR_RESET}"
            echo -e "${COLOR_DIM}Try: $SCRIPT_NAME --all${COLOR_RESET}"
        fi
        exit 0
    fi

    local all_sids=""
    while IFS=$'\t' read -r _lt _ft sid _rest; do
        if [[ -n "$all_sids" ]]; then
            all_sids="${all_sids},${sid}"
        else
            all_sids="$sid"
        fi
    done <<< "$data"

    local titles_data
    titles_data=$(load_session_titles "$all_sids")

    local raw_dates=()
    local raw_durations=()
    local raw_msg_counts=()
    local raw_projects=()
    local raw_titles=()
    local raw_previews=()
    SESSION_IDS=()
    DISPLAY_LINES=()

    local max_title_len=0
    local max_proj_len=0

    while IFS=$'\t' read -r last_ts first_ts sid msg_count project preview; do
        SESSION_IDS+=("$sid")
        raw_dates+=("$(format_timestamp "$last_ts")")
        raw_durations+=("$(format_duration "$first_ts" "$last_ts")")
        raw_msg_counts+=("$msg_count")
        raw_projects+=("$(extract_project_name "$project")")

        local title=""
        if [[ -n "$titles_data" ]]; then
            title=$(echo "$titles_data" | awk -F'\t' -v s="$sid" '$1 == s { print $2; exit }')
        fi
        raw_titles+=("$title")

        preview="${preview//[$'\r\n']/ }"
        preview="${preview#"${preview%%[![:space:]]*}"}"
        raw_previews+=("$preview")

        if [[ ${#title} -gt $max_title_len ]]; then
            max_title_len=${#title}
        fi
        local pn
        pn=$(extract_project_name "$project")
        if [[ ${#pn} -gt $max_proj_len ]]; then
            max_proj_len=${#pn}
        fi
    done <<< "$data"

    if [[ $max_title_len -gt 35 ]]; then
        max_title_len=35
    fi
    if [[ $max_proj_len -gt 25 ]]; then
        max_proj_len=25
    fi

    local fixed_cols_width=34
    if [[ -z "$filter_project" ]]; then
        fixed_cols_width=$((fixed_cols_width + max_proj_len + 2))
    fi
    if [[ $max_title_len -gt 0 ]]; then
        fixed_cols_width=$((fixed_cols_width + max_title_len + 2))
    fi

    local preview_max=200
    PREVIEW_LINES=()
    PREVIEW_TRUNCATED=()

    local i
    for i in "${!SESSION_IDS[@]}"; do
        local title="${raw_titles[$i]}"
        local preview="${raw_previews[$i]}"

        if [[ ${#title} -gt $max_title_len && $max_title_len -gt 0 ]]; then
            title="${title:0:$((max_title_len - 1))}…"
        fi

        local truncated="false"
        if [[ ${#preview} -ge $preview_max ]]; then
            preview="${preview:0:$preview_max}"
            truncated="true"
        fi
        PREVIEW_LINES+=("$preview")
        PREVIEW_TRUNCATED+=("$truncated")

        local line
        if [[ -n "$filter_project" ]]; then
            if [[ $max_title_len -gt 0 ]]; then
                line=$(printf "%-16s %7s %4d msgs  %s" "${raw_dates[$i]}" "${raw_durations[$i]}" "${raw_msg_counts[$i]}" "$title")
            else
                line=$(printf "%-16s %7s %4d msgs" "${raw_dates[$i]}" "${raw_durations[$i]}" "${raw_msg_counts[$i]}")
            fi
        else
            if [[ $max_title_len -gt 0 ]]; then
                line=$(printf "%-16s %7s %4d msgs  %-${max_proj_len}s  %s" "${raw_dates[$i]}" "${raw_durations[$i]}" "${raw_msg_counts[$i]}" "${raw_projects[$i]}" "$title")
            else
                line=$(printf "%-16s %7s %4d msgs  %s" "${raw_dates[$i]}" "${raw_durations[$i]}" "${raw_msg_counts[$i]}" "${raw_projects[$i]}")
            fi
        fi
        DISPLAY_LINES+=("$line")
    done

    local total=${#SESSION_IDS[@]}
    local term_width
    term_width=${COLUMNS:-$(stty size 2>/dev/null | awk '{print $2}' || true)}
    term_width=${term_width:-$(tput cols 2>/dev/null || echo 120)}
    local padding="      "
    local wrap_width=$((term_width - ${#padding}))
    if [[ $wrap_width -lt 40 ]]; then
        wrap_width=40
    fi

    if [[ "$interactive" != "true" ]]; then
        echo -e "${COLOR_BOLD}Sessions${COLOR_RESET} ${COLOR_DIM}($total)${COLOR_RESET}"
        echo ""
        for i in "${!DISPLAY_LINES[@]}"; do
            local num=$((i + 1))
            printf "${COLOR_DIM}%2d${COLOR_RESET}  %s\n" "$num" "${DISPLAY_LINES[$i]}"
            if [[ -n "${PREVIEW_LINES[$i]}" ]]; then
                print_wrapped_preview "${PREVIEW_LINES[$i]}" "$padding" "$wrap_width" "${PREVIEW_TRUNCATED[$i]}" "${PREVIEW_TRUNCATED[$i]}"
            fi
            echo ""
        done
        echo ""
        echo -e "${COLOR_DIM}Resume: claude --resume <session-id>${COLOR_RESET}"
        return 0
    fi

    if command -v fzf &>/dev/null; then
        pick_with_fzf "$total"
    else
        pick_with_select "$total"
    fi
}

pick_with_fzf() {
    local total="$1"

    local fzf_input=""
    local i
    for i in "${!DISPLAY_LINES[@]}"; do
        local combined="${DISPLAY_LINES[$i]}"
        if [[ -n "${PREVIEW_LINES[$i]}" ]]; then
            combined="${combined}  ${PREVIEW_LINES[$i]}"
        fi
        fzf_input+="${SESSION_IDS[$i]}"$'\t'"${combined}"$'\n'
    done

    local selected
    selected=$(echo -n "$fzf_input" | fzf \
        --header="Select session (Enter to resume, Esc to cancel)" \
        --delimiter=$'\t' \
        --with-nth=2 \
        --no-multi \
        --height=~40% \
        --reverse \
        --ansi \
        2>/dev/null) || return 0

    local sid
    sid=$(echo "$selected" | cut -f1)

    if [[ -n "$sid" ]]; then
        echo -e "${COLOR_GREEN}Resuming session:${COLOR_RESET} ${COLOR_DIM}$sid${COLOR_RESET}"
        launch_resume "$sid"
    fi
}

pick_with_select() {
    local total="$1"
    local term_width
    term_width=${COLUMNS:-$(stty size 2>/dev/null | awk '{print $2}' || true)}
    term_width=${term_width:-$(tput cols 2>/dev/null || echo 120)}
    local padding="        "
    local wrap_width=$((term_width - ${#padding}))
    if [[ $wrap_width -lt 40 ]]; then
        wrap_width=40
    fi

    echo -e "${COLOR_BOLD}Sessions${COLOR_RESET} ${COLOR_DIM}($total)${COLOR_RESET}"
    echo ""

    local i
    for i in "${!DISPLAY_LINES[@]}"; do
        local num=$((i + 1))
        printf "  ${COLOR_CYAN}%2d${COLOR_RESET}  %s\n" "$num" "${DISPLAY_LINES[$i]}"
        if [[ -n "${PREVIEW_LINES[$i]}" ]]; then
            print_wrapped_preview "${PREVIEW_LINES[$i]}" "$padding" "$wrap_width" "${PREVIEW_TRUNCATED[$i]}"
        fi
        echo ""
    done

    echo ""
    echo -ne "${COLOR_BOLD}Enter number (or q to quit): ${COLOR_RESET}"
    read -r choice

    if [[ "$choice" == "q" || "$choice" == "" ]]; then
        return 0
    fi

    if ! [[ "$choice" =~ ^[0-9]+$ ]] || [[ "$choice" -lt 1 ]] || [[ "$choice" -gt "$total" ]]; then
        die "Invalid choice: $choice"
    fi

    local idx=$((choice - 1))
    local sid="${SESSION_IDS[$idx]}"

    echo -e "${COLOR_GREEN}Resuming session:${COLOR_RESET} ${COLOR_DIM}$sid${COLOR_RESET}"
    launch_resume "$sid"
}

main() {
    local filter_project=""
    local limit=30
    local interactive=true
    local show_all=false

    while [[ $# -gt 0 ]]; do
        case $1 in
            -h|--help)
                show_help
                exit 0
                ;;
            -v|--version)
                show_version
                exit 0
                ;;
            -a|--all)
                show_all=true
                shift
                ;;
            -p|--project)
                [[ -n "${2:-}" ]] || die "--project requires a path argument"
                filter_project="$2"
                shift 2
                ;;
            -n|--limit)
                [[ -n "${2:-}" ]] || die "--limit requires a number"
                limit="$2"
                shift 2
                ;;
            -l|--list)
                interactive=false
                shift
                ;;
            *)
                die "Unknown option: $1. Use --help for usage."
                ;;
        esac
    done

    check_requirements
    prune_stale_cache

    if [[ "$show_all" != "true" && -z "$filter_project" ]]; then
        filter_project="$(pwd)"
    fi

    display_sessions "$filter_project" "$limit" "$interactive"
}

main "$@"
