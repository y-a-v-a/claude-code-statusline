#!/bin/bash

GREEN=$'\033[32m'
YELLOW=$'\033[33m'
RED=$'\033[31m'
CYAN=$'\033[36m'
RESET=$'\033[0m'
FIELD_SEP=$'\037'

CACHE_DIR="$HOME/.claude/statusline-cache"
BUDGET_FILE="$HOME/.claude/statusline-day-budget"
GIT_CACHE_MAX_AGE=5
BILLING_CACHE_MAX_AGE=60
PCT_SCALE=10000
FILENAME_UNSAFE='[^abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-]'

# The helpers assign to a named variable instead of printing, which saves a subshell per call.
to_int() {
    local val="${2%%.*}"
    if [[ "$val" =~ ^[0-9]{1,18}$ ]]; then
        printf -v "$1" '%d' "$((10#$val))"
    else
        printf -v "$1" '0'
    fi
}

is_int() {
    [[ "$1" =~ ^[0-9]{1,18}$ ]]
}

format_tokens() {
    if [ "$2" -ge 1000 ]; then
        printf -v "$1" '%dk' "$(($2 / 1000))"
    else
        printf -v "$1" '%d' "$2"
    fi
}

level_color() {
    if [ "$2" -ge 90 ]; then
        printf -v "$1" '%s' "$RED"
    elif [ "$2" -ge 70 ]; then
        printf -v "$1" '%s' "$YELLOW"
    else
        printf -v "$1" '%s' "$GREEN"
    fi
}

pct_to_scaled() {
    [[ "$2" =~ ^([0-9]{1,6})(\.([0-9]+))?$ ]] || return 1
    local whole=${BASH_REMATCH[1]} frac="${BASH_REMATCH[3]}0000"
    printf -v "$1" '%d' "$((10#$whole * PCT_SCALE + 10#${frac:0:4}))"
}

scaled_to_tenths() {
    local val=$2 sign=""
    if [ "$val" -lt 0 ]; then
        sign="-"
        val=$((-val))
    fi
    val=$(((val + PCT_SCALE / 20) / (PCT_SCALE / 10)))
    printf -v "$1" '%s%d.%d' "$sign" "$((val / 10))" "$((val % 10))"
}

utc_offset_at() {
    date -r "$1" +%z 2>/dev/null || date -d "@$1" +%z 2>/dev/null
}

local_day() {
    [[ "$3" =~ ^([+-])([0-9]{2})([0-9]{2})$ ]] || return 1
    local offset=$((10#${BASH_REMATCH[2]} * 3600 + 10#${BASH_REMATCH[3]} * 60))
    printf -v "$1" '%d' "$((($2 ${BASH_REMATCH[1]} offset) / 86400))"
}

is_fresh() {
    local age=$((NOW - $1))
    [ "$NOW" -gt 0 ] && [ "$age" -ge 0 ] && [ "$age" -le "$2" ]
}

write_cache() {
    [ -d "$CACHE_DIR" ] || mkdir -p "$CACHE_DIR" 2>/dev/null
    { printf '%s\n' "$2" > "$1"; } 2>/dev/null
}

write_atomic() {
    { printf '%s\n' "$2" > "$1.$$" && mv -f "$1.$$" "$1"; } 2>/dev/null
}

read_git_state() {
    BRANCH="" STAGED=0 MODIFIED=0 ADDED=0 REMOVED=0
    local line head_oid="" added removed
    exec 3< <(GIT_OPTIONAL_LOCKS=0 git -C "$CURRENT_DIR" diff HEAD --numstat 2>/dev/null)
    while IFS= read -r line; do
        case "$line" in
            '# branch.oid '*) head_oid=${line#'# branch.oid '} ;;
            '# branch.head '*) BRANCH=${line#'# branch.head '} ;;
            [12u]' '*)
                [ "${line:2:1}" != "." ] && STAGED=$((STAGED + 1))
                [ "${line:3:1}" != "." ] && MODIFIED=$((MODIFIED + 1))
                ;;
        esac
    done < <(GIT_OPTIONAL_LOCKS=0 git -C "$CURRENT_DIR" status --porcelain=v2 --branch --untracked-files=no 2>/dev/null)
    [ "$BRANCH" = "(detached)" ] && BRANCH="@${head_oid:0:7}"
    while read -r added removed _; do
        is_int "$added" && ADDED=$((ADDED + 10#$added))
        is_int "$removed" && REMOVED=$((REMOVED + 10#$removed))
    done <&3
    exec 3<&-
}

if ! command -v jq > /dev/null 2>&1; then
    echo "[statusline: jq not found]"
    exit 0
fi

# One jq call for all fields. Every array element yields exactly one value, whatever the input types are.
DATA=""
[ -t 0 ] || DATA=$(jq -r '
    def at(p): try getpath(p / ".") catch null;
    def text: if type == "string" then explode | map(select(. >= 32 and (. < 127 or . > 159))) | implode else null end;
    def num: if type == "number" and (isnan | not) then . else null end;
    def cap: if . < 0 then 0 elif . > 1000000000000000 then 1000000000000000 else . end;
    def int: num | if . == null then 0 else floor | cap end;
    def opt(k): num | if . == null then "" else . * k | round | cap end;
    def usage(k): at("context_window.current_usage." + k) | int;
    select(type == "object") | [
        ((at("model.display_name") | text) // "unknown"),
        ((at("effort.level") | text) // ""),
        ((at("version") | text) // "?"),
        ((at("workspace.current_dir") | text) // "."),
        (at("context_window.used_percentage") | int),
        (at("cost.total_duration_ms") | int),
        (usage("input_tokens") + usage("cache_creation_input_tokens") + usage("cache_read_input_tokens")),
        usage("output_tokens"),
        (at("cost.total_cost_usd") | num | if . == null then 0 else . * 100 | round | cap end),
        (at("rate_limits.five_hour.used_percentage") | opt(1)),
        (at("rate_limits.seven_day.used_percentage") | opt(1)),
        (at("rate_limits.seven_day.used_percentage") | opt(10000)),
        (at("rate_limits.seven_day.resets_at") | opt(1)),
        (at("prompt_cache.caching_observed") == true),
        (at("prompt_cache.expires_at") | int),
        ((at("prompt_cache.ttl") | text) // ""),
        (at("prompt_cache.recache_tokens_if_cold") | int)
    ] | map(tostring) | join("\u001f")' 2>/dev/null)

if [ -z "$DATA" ]; then
    echo "[statusline: waiting for data]"
    exit 0
fi

IFS=$FIELD_SEP read -r MODEL_DISPLAY EFFORT_LEVEL VERSION CURRENT_DIR PCT DURATION_MS INPUT_TOTAL OUTPUT_TOKENS \
    COST_CENTS FIVE_HOUR_PCT SEVEN_DAY_PCT SEVEN_DAY_SCALED SEVEN_DAY_RESET \
    CACHE_OBSERVED CACHE_EXPIRES CACHE_TTL CACHE_RECACHE <<< "$DATA"

for name in PCT DURATION_MS INPUT_TOTAL OUTPUT_TOKENS COST_CENTS CACHE_EXPIRES CACHE_RECACHE; do
    to_int "$name" "${!name}"
done
is_int "$FIVE_HOUR_PCT" || FIVE_HOUR_PCT=""
is_int "$SEVEN_DAY_PCT" && is_int "$SEVEN_DAY_SCALED" || SEVEN_DAY_PCT=""
to_int WEEK_RESET "$SEVEN_DAY_RESET"

NOW="" NOW_OFFSET="" CURRENT_TIME=""
IFS='|' read -r NOW NOW_OFFSET CURRENT_TIME <<< "$(date '+%s|%z|%Y%m%d%H%M%S' 2>/dev/null)"
to_int NOW "$NOW"
CURRENT_TIME=${CURRENT_TIME//[^0-9]/}

[ "$PCT" -gt 100 ] && PCT=100
level_color BAR_COLOR "$PCT"
BAR_WIDTH=10
FILLED=$((PCT * BAR_WIDTH / 100))
BAR=""
for ((i = 0; i < BAR_WIDTH; i++)); do
    if [ "$i" -lt "$FILLED" ]; then
        BAR+="█"
    else
        BAR+="░"
    fi
done

format_tokens INPUT_FMT "$INPUT_TOTAL"
format_tokens OUTPUT_FMT "$OUTPUT_TOKENS"

DURATION_SEC=$((DURATION_MS / 1000))
MINS=$((DURATION_SEC / 60))
SECS=$((DURATION_SEC % 60))

# Display path relative to home directory (~/...)
if [ -n "$CURRENT_DIR" ] && [ "$CURRENT_DIR" != "/" ]; then
    if [ -n "$HOME" ] && [ "$CURRENT_DIR" = "$HOME" ]; then
        DIR_NAME="~"
    elif [ -n "$HOME" ] && [ "${CURRENT_DIR#"$HOME"/}" != "$CURRENT_DIR" ]; then
        DIR_NAME="~/${CURRENT_DIR#"$HOME"/}"
    else
        DIR_NAME="$CURRENT_DIR"
    fi
else
    DIR_NAME="/"
fi

# Git state is cached per directory. The cache holds its own timestamp and directory, so reading it needs no
# process, and a truncated or foreign file simply counts as stale. Branch is the last field: it may contain "|".
GIT_INFO=""
if [ -n "$CURRENT_DIR" ] && [ -d "$CURRENT_DIR" ]; then
    BRANCH="" STAGED=0 MODIFIED=0 ADDED=0 REMOVED=0
    GIT_CACHE_KEY=${CURRENT_DIR//$FILENAME_UNSAFE/_}
    [ "${#GIT_CACHE_KEY}" -gt 200 ] && GIT_CACHE_KEY=${GIT_CACHE_KEY: -200}
    GIT_CACHE="$CACHE_DIR/git-$GIT_CACHE_KEY"
    CACHED_AT="" CACHED_DIR=""
    if [ -r "$GIT_CACHE" ]; then
        {
            IFS='|' read -r CACHED_AT STAGED MODIFIED ADDED REMOVED BRANCH
            IFS= read -r CACHED_DIR
        } 2>/dev/null < "$GIT_CACHE"
    fi
    to_int CACHED_AT "$CACHED_AT"

    if [ "$CACHED_DIR" != "$CURRENT_DIR" ] || ! is_fresh "$CACHED_AT" "$GIT_CACHE_MAX_AGE"; then
        read_git_state
        write_cache "$GIT_CACHE" "$NOW|$STAGED|$MODIFIED|$ADDED|$REMOVED|$BRANCH"$'\n'"$CURRENT_DIR"
    fi

    BRANCH=${BRANCH//[[:cntrl:]]/}
    to_int STAGED "$STAGED"
    to_int MODIFIED "$MODIFIED"
    to_int ADDED "$ADDED"
    to_int REMOVED "$REMOVED"

    if [ -n "$BRANCH" ]; then
        GIT_STATUS=""
        [ "$STAGED" -gt 0 ] && GIT_STATUS="${GREEN}+${STAGED}${RESET}"
        [ "$MODIFIED" -gt 0 ] && GIT_STATUS="${GIT_STATUS}${YELLOW}~${MODIFIED}${RESET}"
        GIT_CHURN=""
        [ "$ADDED" -gt 0 ] && GIT_CHURN="${GREEN}+${ADDED}${RESET}"
        [ "$REMOVED" -gt 0 ] && GIT_CHURN="${GIT_CHURN}${RED}-${REMOVED}${RESET}"
        [ -n "$GIT_CHURN" ] && GIT_STATUS="${GIT_STATUS} ${GIT_CHURN}"
        GIT_INFO="  🌿 $BRANCH $GIT_STATUS"
    fi
fi

# Detect auth mode: when logged in on a subscription, the cost number is misleading.
# Read ~/.claude.json oauthAccount.billingType — "stripe_subscription" => hide cost.
IS_SUBSCRIPTION=0
BILLING_CACHE="$CACHE_DIR/billing"
CACHED_AT="" CACHED_SUBSCRIPTION=""
[ -r "$BILLING_CACHE" ] && { IFS='|' read -r CACHED_AT CACHED_SUBSCRIPTION; } 2>/dev/null < "$BILLING_CACHE"
to_int CACHED_AT "$CACHED_AT"
if [[ "$CACHED_SUBSCRIPTION" =~ ^[01]$ ]] && is_fresh "$CACHED_AT" "$BILLING_CACHE_MAX_AGE"; then
    IS_SUBSCRIPTION=$CACHED_SUBSCRIPTION
else
    if [ -r "$HOME/.claude.json" ]; then
        BILLING_TYPE=$(jq -r 'try (.oauthAccount.billingType | strings) catch empty' "$HOME/.claude.json" 2>/dev/null)
        [[ "$BILLING_TYPE" == *subscription* ]] && IS_SUBSCRIPTION=1
    fi
    write_cache "$BILLING_CACHE" "$NOW|$IS_SUBSCRIPTION"
fi

COST_SEGMENT=""
if [ "$IS_SUBSCRIPTION" -ne 1 ]; then
    printf -v COST_SEGMENT '  💰 $%d.%02d' "$((COST_CENTS / 100))" "$((COST_CENTS % 100))"
fi

LIMITS=""
LIMITS_SEGMENT=""
if [ -n "$FIVE_HOUR_PCT" ]; then
    level_color LIMIT_COLOR "$FIVE_HOUR_PCT"
    FIVE_HOUR_LEFT=$((FIVE_HOUR_PCT > 100 ? 0 : 100 - FIVE_HOUR_PCT))
    LIMITS="5h ${LIMIT_COLOR}${FIVE_HOUR_LEFT}%${RESET}"
fi
if [ -n "$SEVEN_DAY_PCT" ]; then
    level_color LIMIT_COLOR "$SEVEN_DAY_PCT"
    SEVEN_DAY_LEFT=$((SEVEN_DAY_PCT > 100 ? 0 : 100 - SEVEN_DAY_PCT))
    LIMITS="${LIMITS:+$LIMITS }7d ${LIMIT_COLOR}${SEVEN_DAY_LEFT}%${RESET}"
fi
[ -n "$LIMITS" ] && LIMITS_SEGMENT="  📊 ${LIMITS} left"

# Daily budget: spread what is left of the weekly limit evenly over the remaining calendar days.
# The weekly percentage at the start of today is kept in a state file, since the input only has the current value.
# Its second line caches the local day number of the reset, which saves a date call on every render.
BUDGET_SEGMENT=""
if [ -n "$SEVEN_DAY_PCT" ] && [ "$NOW" -gt 0 ] && [ "$WEEK_RESET" -gt "$NOW" ] && local_day TODAY "$NOW" "$NOW_OFFSET"; then
    SAVED_DAY="" SAVED_RESET="" SAVED_PCT="" SAVED_RESET_DAY=""
    if [ -r "$BUDGET_FILE" ]; then
        {
            IFS='|' read -r SAVED_DAY SAVED_RESET SAVED_PCT
            IFS= read -r SAVED_RESET_DAY
        } 2>/dev/null < "$BUDGET_FILE"
    fi
    to_int SAVED_RESET "$SAVED_RESET"
    RESET_DIFF=$((WEEK_RESET - SAVED_RESET))
    [ "$RESET_DIFF" -lt 0 ] && RESET_DIFF=$((-RESET_DIFF))

    SNAPSHOT_VALID=0
    START_SCALED=0
    [ "$SAVED_DAY" = "$TODAY" ] && [ "$RESET_DIFF" -le 3600 ] && pct_to_scaled START_SCALED "$SAVED_PCT" && SNAPSHOT_VALID=1

    RESET_DAY=""
    if [ "$SNAPSHOT_VALID" -eq 1 ] && [ "$RESET_DIFF" -eq 0 ] && is_int "$SAVED_RESET_DAY"; then
        to_int RESET_DAY "$SAVED_RESET_DAY"
    elif local_day RESET_DAY "$WEEK_RESET" "$(utc_offset_at "$WEEK_RESET")"; then
        if [ "$SNAPSHOT_VALID" -ne 1 ]; then
            START_SCALED=$SEVEN_DAY_SCALED
            local_day WEEK_START_DAY "$((WEEK_RESET - 7 * 86400))" "$(utc_offset_at "$((WEEK_RESET - 7 * 86400))")" \
                && [ "$WEEK_START_DAY" = "$TODAY" ] && START_SCALED=0
        fi
        printf -v START_PCT '%d.%04d' "$((START_SCALED / PCT_SCALE))" "$((START_SCALED % PCT_SCALE))"
        write_atomic "$BUDGET_FILE" "$TODAY|$WEEK_RESET|$START_PCT"$'\n'"$RESET_DAY"
    fi

    if [ -n "$RESET_DAY" ]; then
        DAYS_LEFT=$((RESET_DAY - TODAY))
        [ "$DAYS_LEFT" -lt 1 ] && DAYS_LEFT=1
        DAILY_SCALED=$(((100 * PCT_SCALE - START_SCALED) / DAYS_LEFT))
        USED_SCALED=$((SEVEN_DAY_SCALED - START_SCALED))
        [ "$USED_SCALED" -lt 0 ] && USED_SCALED=0
        LEFT_SCALED=$((DAILY_SCALED - USED_SCALED))
        if [ "$LEFT_SCALED" -lt 0 ]; then
            BUDGET_COLOR="$RED" BUDGET_LABEL="over"
            LEFT_SCALED=$((-LEFT_SCALED))
        elif [ "$((LEFT_SCALED * 4))" -le "$DAILY_SCALED" ]; then
            BUDGET_COLOR="$YELLOW" BUDGET_LABEL="left"
        else
            BUDGET_COLOR="$GREEN" BUDGET_LABEL="left"
        fi
        scaled_to_tenths DAILY_PCT "$DAILY_SCALED"
        scaled_to_tenths LEFT_PCT "$LEFT_SCALED"
        BUDGET_SEGMENT="  📅 ${BUDGET_COLOR}${LEFT_PCT}% ${BUDGET_LABEL}${RESET} of ${DAILY_PCT}%"
    fi
fi

# Prompt cache countdown: whole minutes until the cached conversation expires.
# Once cold, the next message re-processes the whole context (↻ tokens) at cache-write cost.
# Compares expires_at against the clock, so it needs statusLine.refreshInterval to tick while idle.
CACHE_SEGMENT=""
if [ "$CACHE_OBSERVED" = "true" ] && [ "$NOW" -gt 0 ]; then
    CACHE_LEFT=$((CACHE_EXPIRES - NOW))
    if [ "$CACHE_EXPIRES" -gt 0 ] && [ "$CACHE_LEFT" -gt 0 ]; then
        if [ "$CACHE_TTL" = "5m" ]; then
            CACHE_TTL_SEC=300
        else
            CACHE_TTL_SEC=3600
        fi
        CACHE_LEFT_PCT=$((CACHE_LEFT * 100 / CACHE_TTL_SEC))
        if [ "$CACHE_LEFT_PCT" -le 10 ]; then
            CACHE_COLOR="$RED"
        elif [ "$CACHE_LEFT_PCT" -le 25 ]; then
            CACHE_COLOR="$YELLOW"
        else
            CACHE_COLOR="$GREEN"
        fi
        if [ "$CACHE_LEFT" -ge 60 ]; then
            CACHE_LEFT_FMT="$((CACHE_LEFT / 60))m"
        else
            CACHE_LEFT_FMT="<1m"
        fi
        CACHE_SEGMENT="  🔥 ${CACHE_COLOR}${CACHE_LEFT_FMT}${RESET}"
    else
        CACHE_SEGMENT="  🧊 ${CYAN}cold${RESET}"
        if [ "$CACHE_RECACHE" -gt 0 ]; then
            format_tokens CACHE_RECACHE_FMT "$CACHE_RECACHE"
            CACHE_SEGMENT="${CACHE_SEGMENT} ↻${CACHE_RECACHE_FMT}"
        fi
    fi
fi

EFFORT_SEGMENT=""
[ -n "$EFFORT_LEVEL" ] && EFFORT_SEGMENT=" (${EFFORT_LEVEL})"

# Line 1: model, version, directory, git
# Line 2: context bar, cost (api only), duration, time
printf '%s\n%s\n' \
    "🤖 ${CYAN}${MODEL_DISPLAY}${EFFORT_SEGMENT}${RESET}  🎲 v${VERSION}  📁 ${DIR_NAME}${GIT_INFO}" \
    "${BAR_COLOR}${BAR}${RESET} 🧠 ${PCT}% (↓${INPUT_FMT} ↑${OUTPUT_FMT})${CACHE_SEGMENT}${COST_SEGMENT}${LIMITS_SEGMENT}${BUDGET_SEGMENT}  ⏱️ ${MINS}m${SECS}s  🕐 ${CURRENT_TIME}"
