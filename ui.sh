#!/usr/bin/env bash
# ==============================================================================
# ui.sh — dialogs and config helpers shared by install.sh and menu.sh
#
# Dialogs: whiptail when it is installed and there is a terminal, plain prompts otherwise
# (or with UI_PLAIN=true). With NON_INTERACTIVE=true nothing is asked: every question
# returns its default. Prompts and dialogs go to the terminal (UI_TTY, /dev/tty by default),
# answers go to stdout, so  value=$(ui_input "Bucket" "")  works in both modes.
#
# Config helpers: conf_set, normalize_endpoint, the S3 certificate check (s3_cert_check).
# They log through log/log_ok/log_warn, which the sourcing script defines.
# ==============================================================================

UI_TTY="${UI_TTY:-/dev/tty}"
UI_BACKTITLE="${UI_BACKTITLE:-docker-backup-s3}"
UI_TITLE=""      # title of the following dialogs (ui_title sets it)
# Text shown at the top of the next dialog (ui_note adds to it). A file, not a variable: dialogs run
# inside $(…), and a variable cleared there would stay set in the script. Created by ui_init with
# mktemp (a random name, owned by us — the scripts run as root, and a guessable /tmp path could be
# a symlink planted by someone else), emptied rather than deleted, removed on exit.
UI_NOTE_FILE=""
UI_MODE=""       # whiptail | plain | none — set by ui_init

ui_init() {
    if [[ "${NON_INTERACTIVE:-false}" == "true" ]]; then
        UI_MODE="none"
    elif [[ "${UI_PLAIN:-false}" != "true" && "${TERM:-dumb}" != "dumb" ]] \
         && command -v whiptail >/dev/null 2>&1 && { : <"$UI_TTY"; } 2>/dev/null; then
        UI_MODE="whiptail"
    else
        UI_MODE="plain"
    fi
    if [[ "$UI_MODE" == "whiptail" ]]; then
        # The same colors everywhere: Ubuntu's newt palette turns the blue parts magenta. These are newt's own
        # defaults for exactly those parts. A palette of the admin's own (NEWT_COLORS, NEWT_COLORS_FILE) wins.
        if [[ -z "${NEWT_COLORS:-}" && -z "${NEWT_COLORS_FILE:-}" ]]; then
            export NEWT_COLORS='root=white,blue checkbox=lightgray,blue entry=lightgray,blue label=blue,lightgray actlistbox=lightgray,blue helpline=white,blue roottext=white,blue emptyscale=,blue disentry=blue,lightgray'
        fi
        if UI_NOTE_FILE="$(mktemp "${TMPDIR:-/tmp}/docker-backup-ui.XXXXXX" 2>/dev/null)"; then
            # Our own EXIT trap only if the script has none (it would replace the script's one)
            [[ -z "$(trap -p EXIT)" ]] && trap 'rm -f "$UI_NOTE_FILE"' EXIT
        else
            UI_MODE="plain"   # no temp file — no notes in dialogs; plain prompts print them right away
        fi
    fi
    # Plain prompts read from one descriptor, opened once: answers typed ahead (or a file in tests)
    # are read line by line instead of the first line every time
    if [[ "$UI_MODE" != "none" ]] && { exec {UI_IN}<"$UI_TTY"; } 2>/dev/null; then :
    else UI_IN=0; fi
}

# "\n" written in a text becomes a line break (so callers can write "line one\n\nline two")
_ui_nl() {
    printf '%s' "${1//\\n/$'\n'}"
}

# Text without ANSI colors and leading spaces (prompts in the scripts are indented for plain mode)
_ui_clean() {
    _ui_nl "$1" | sed -e 's/\x1b\[[0-9;]*m//g' -e '1s/^[[:space:]]*//'
}

# Dialog size: enough for the text, no more than the terminal. usage: _ui_size <text> [list rows] [width needed]
# 76 columns, or wider when a list line needs it (a long endpoint), up to the terminal's width.
_ui_size() {
    local text="$1" rows="${2:-0}" need="${3:-0}" lines cols
    lines="$(tput lines 2>/dev/null <"$UI_TTY" || echo 24)"; cols="$(tput cols 2>/dev/null <"$UI_TTY" || echo 80)"
    UI_W=$(( need > 76 ? need : 76 ))
    (( UI_W > cols - 4 )) && UI_W=$(( cols - 4 ))
    local n; n="$(printf '%s\n' "$text" | fold -w $(( UI_W - 4 )) | wc -l)"
    UI_H=$(( n + rows + 8 ))
    (( UI_H > lines - 2 )) && UI_H=$(( lines - 2 ))
    UI_LIST=$(( rows < UI_H - n - 7 ? rows : UI_H - n - 7 ))
    (( UI_LIST < 1 )) && UI_LIST=1
    return 0
}

# _ui_list_width <fields per entry> <tag> <item> […] — the dialog width the longest entry needs: tag, item,
# and whiptail's frame, margins and gap (12)
_ui_list_width() {
    local per="$1" w=0 l; shift
    while (( $# >= 2 )); do
        l=$(( ${#1} + ${#2} + 12 )); (( l > w )) && w=$l
        shift "$(( $# < per ? $# : per ))"
    done
    printf '%s' "$w"
}

# Text of the next dialog: pending notes, then the prompt itself
_ui_text() {
    local t; t="$(_ui_clean "$1")"
    if [[ -n "$UI_NOTE_FILE" && -s "$UI_NOTE_FILE" ]]; then
        t="$(cat "$UI_NOTE_FILE")"$'\n\n'"${t}"
        : > "$UI_NOTE_FILE"
    fi
    printf '%s' "$t"
}

# Runs whiptail: dialog on the terminal, answer to stdout. Exit code is whiptail's (0 OK, 1 Cancel, 255 Esc).
_ui_whiptail() {
    # An array, not ${UI_TITLE:+--title "$UI_TITLE"}: with IFS=$'\n\t' that would be one word
    local -a title_opt=()
    [[ -n "$UI_TITLE" ]] && title_opt=(--title "$UI_TITLE")
    # shellcheck disable=SC2094 # the terminal, not a file: dialog drawn to it, keys read from it
    whiptail --backtitle "$UI_BACKTITLE" ${title_opt[@]+"${title_opt[@]}"} "$@" 2>&1 >"$UI_TTY" <"$UI_TTY"
}

# ui_title <text> — section heading: a title for the next dialogs, a bold line in plain mode
ui_title() {
    UI_TITLE="$(_ui_clean "$1")"
    [[ "$UI_MODE" == "plain" ]] && printf '%s\n' "${C_BOLD:-}${UI_TITLE}${C_RESET:-}"
    return 0
}

# ui_note <text> — an explanation for the next question: printed dimmed in plain mode,
# shown above the question in whiptail
ui_note() {
    case "$UI_MODE" in
        plain) printf '%s\n' "${C_DIM:-}$*${C_RESET:-}" ;;
        whiptail) printf '%s\n' "$(_ui_clean "$*")" >> "$UI_NOTE_FILE" ;;
    esac
    return 0
}

# ui_later <text> — like ui_note, but only for dialogs: in plain mode the text has already been
# printed by the log line next to it, so it is not repeated
ui_later() {
    [[ "$UI_MODE" == "whiptail" ]] && ui_note "$@"
    return 0
}

# ui_wait <text> — "wait, loading": a box that stays on the screen until the next dialog replaces it. For the
# moments the script asks S3 or docker and the answer takes seconds; without it the menu is gone and the bare
# terminal looks hung. Plain mode prints a dim line.
ui_wait() {
    case "$UI_MODE" in
        whiptail) local t; t="$(_ui_clean "$1")"; _ui_size "$t"; _ui_whiptail --infobox "$t" "$(( UI_H > 8 ? 8 : UI_H ))" "$UI_W" >/dev/null || true ;;
        plain)    printf '%s\n' "${C_DIM:-}$(_ui_clean "$1")${C_RESET:-}" >&2 ;;
    esac
    return 0
}

# ui_msg <text> — a message to read and confirm
ui_msg() {
    case "$UI_MODE" in
        whiptail) local t; t="$(_ui_text "$1")"; _ui_size "$t"; _ui_whiptail --scrolltext --msgbox "$t" "$UI_H" "$UI_W" ;;
        plain)    printf '%s\n' "$(_ui_nl "$1")" ;;
    esac
    return 0
}

# ui_yesno <question> [y|n] — 0 yes, 1 no
ui_yesno() {
    local prompt="$1" default="${2:-n}" ans
    case "$UI_MODE" in
        none) [[ "$default" == "y" ]]; return ;;
        whiptail)
            local t; t="$(_ui_text "$prompt")"; _ui_size "$t"
            if [[ "$default" == "y" ]]; then _ui_whiptail --yesno "$t" "$UI_H" "$UI_W" >/dev/null
            else _ui_whiptail --defaultno --yesno "$t" "$UI_H" "$UI_W" >/dev/null; fi
            return ;;
    esac
    local hint="[y/N]"; [[ "$default" == "y" ]] && hint="[Y/n]"
    read -r -u "$UI_IN" -p "$(_ui_nl "$prompt") $hint: " ans
    ans="${ans:-$default}"
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" ]]
}

# ui_input <prompt> [default] — a line of text. Exit code 1 if the dialog was cancelled.
ui_input() {
    local prompt="$1" default="${2:-}" var
    case "$UI_MODE" in
        none) printf '%s' "$default"; return 0 ;;
        whiptail)
            local t; t="$(_ui_text "$prompt")"; _ui_size "$t"
            var="$(_ui_whiptail --inputbox "$t" "$UI_H" "$UI_W" "$default")" || return 1
            printf '%s' "$var"; return 0 ;;
    esac
    if [[ -n "$default" ]]; then read -r -u "$UI_IN" -p "$prompt [${default}]: " var
    else read -r -u "$UI_IN" -p "$prompt: " var; fi
    printf '%s' "${var:-$default}"
}

# ui_password <prompt> — hidden input. Exit code 1 if cancelled.
ui_password() {
    local prompt="$1" var
    case "$UI_MODE" in
        none) return 0 ;;
        whiptail)
            local t; t="$(_ui_text "$prompt")"; _ui_size "$t"
            var="$(_ui_whiptail --passwordbox "$t" "$UI_H" "$UI_W")" || return 1
            printf '%s' "$var"; return 0 ;;
    esac
    read -rs -u "$UI_IN" -p "$prompt: " var
    echo >&2
    printf '%s' "$var"
}

# ui_menu <text> <tag> <item> [<tag> <item>…] — one choice; prints the tag. 1 if cancelled.
# UI_DEFAULT=<tag> preselects an item.
ui_menu() {
    local text="$1"; shift
    local n=$(( $# / 2 )) choice i
    case "$UI_MODE" in
        none) printf '%s' "${UI_DEFAULT:-$1}"; return 0 ;;
        whiptail)
            local t; t="$(_ui_text "$text")"; _ui_size "$t" "$n" "$(_ui_list_width 2 "$@")"
            local -a def=()
            [[ -n "${UI_DEFAULT:-}" ]] && def=(--default-item "$UI_DEFAULT")
            _ui_whiptail ${def[@]+"${def[@]}"} --menu "$t" "$UI_H" "$UI_W" "$UI_LIST" "$@"
            return ;;
    esac
    local -a tags=() items=()
    while (( $# >= 2 )); do tags+=("$1"); items+=("$2"); shift 2; done
    [[ -n "$text" ]] && printf '%s\n' "$(_ui_nl "$text")" >&2
    for i in "${!tags[@]}"; do printf '  %2d) %s\n' "$((i + 1))" "${items[$i]}" >&2; done
    while true; do
        read -r -u "$UI_IN" -p "Choice [1-${n}, q = back]: " choice || return 1
        [[ "$choice" == "q" || "$choice" == "Q" ]] && return 1
        if [[ -z "$choice" && -n "${UI_DEFAULT:-}" ]]; then printf '%s' "$UI_DEFAULT"; return 0; fi
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( choice >= 1 && choice <= n )); then
            printf '%s' "${tags[$((choice - 1))]}"; return 0
        fi
        printf 'Enter a number from 1 to %d.\n' "$n" >&2
    done
}

# ui_checklist <text> <tag> <item> <on|off> […] — several choices; prints tags, one per line.
# 1 if cancelled.
ui_checklist() {
    local text="$1"; shift
    local n=$(( $# / 3 )) input i part a b
    case "$UI_MODE" in
        none)
            while (( $# >= 3 )); do [[ "$3" == "on" ]] && printf '%s\n' "$1"; shift 3; done; return 0 ;;
        whiptail)
            local t; t="$(_ui_text "$text")"; _ui_size "$t" "$n" $(( $(_ui_list_width 3 "$@") + 4 ))
            _ui_whiptail --separate-output --checklist "$t" "$UI_H" "$UI_W" "$UI_LIST" "$@"
            return ;;
    esac
    local -a tags=() items=()
    while (( $# >= 3 )); do tags+=("$1"); items+=("$2"); shift 3; done
    [[ -n "$text" ]] && printf '%s\n' "$(_ui_nl "$text")" >&2
    for i in "${!tags[@]}"; do printf '  %2d) %s\n' "$((i + 1))" "${items[$i]}" >&2; done
    while true; do
        read -r -u "$UI_IN" -p "Choice (3 / 1,3,5 / 1-4 / all, q = back): " input || return 1
        [[ "$input" == "q" || "$input" == "Q" ]] && return 1
        [[ "$input" == "all" ]] && { printf '%s\n' "${tags[@]}"; return 0; }
        local -a picked=() parts=()
        local ok=true
        IFS=',' read -ra parts <<< "${input// /}"
        for part in "${parts[@]}"; do
            if [[ "$part" =~ ^([0-9]+)-([0-9]+)$ ]]; then a="${BASH_REMATCH[1]}"; b="${BASH_REMATCH[2]}"
            elif [[ "$part" =~ ^[0-9]+$ ]]; then a="$part"; b="$part"
            else ok=false; break; fi
            (( a >= 1 && b <= n && a <= b )) || { ok=false; break; }
            for (( i = a; i <= b; i++ )); do picked+=("${tags[$((i - 1))]}"); done
        done
        if $ok && (( ${#picked[@]} )); then printf '%s\n' "${picked[@]}" | awk '!seen[$0]++'; return 0; fi
        printf 'Use numbers 1-%d, commas and hyphens, or all.\n' "$n" >&2
    done
}

# ui_pause — wait for Enter after a script has printed its output
ui_pause() {
    [[ "$UI_MODE" == "none" ]] && return 0
    local _
    read -r -u "$UI_IN" -p "Press Enter to return to the menu..." _ || true
}

# ==============================================================================
# CONFIG HELPERS
# ==============================================================================

# Normalizes an endpoint: trims whitespace, adds https:// if no scheme is
# given, removes the trailing slash. Prints the result to stdout.
# usage: ep=$(normalize_endpoint "$ep")
normalize_endpoint() {
    local url="$1"
    # trim whitespace on both ends
    url="${url#"${url%%[![:space:]]*}"}"; url="${url%"${url##*[![:space:]]}"}"
    [[ -z "$url" ]] && { printf ''; return; }
    # add the scheme if missing (s3.domain.com -> https://s3.domain.com)
    if [[ ! "$url" =~ ^https?:// ]]; then
        url="https://${url}"
    fi
    # remove the trailing slash (https://s3.x.com/ -> https://s3.x.com)
    url="${url%/}"
    printf '%s' "$url"
}

# ==============================================================================
# PROXY TO THE STORAGES
# ==============================================================================
# A proxy is entered in parts — the address, a login, a password — and kept in backup.conf as one URL:
# http://user:password@host:3128, the login and the password percent-encoded (aws-cli decodes them).
# S3_PROXY — for every storage; <ROLE>_S3_PROXY — the storage's own, or "none" (straight even with S3_PROXY).

# proxy_valid <value> — aws can use it: empty, "none" or http(s)://[user[:password]@]host[:port][/].
# Not SOCKS: aws-cli has no SOCKS support, and such a value would fail every upload with an obscure error.
_PROXY_RE='^https?://([^@/[:space:]]+@)?([^@/:[:space:]]+|\[[0-9A-Fa-f:.]+\])(:[0-9]{1,5})?/?$'
proxy_valid() {
    [[ -z "$1" || "$1" == none || "$1" =~ $_PROXY_RE ]]
}

# proxy_masked <url> — the URL without its password, for logs and screens: http://user:***@host:3128
proxy_masked() {
    # Up to the LAST @: a password may carry one too, and all of it must be hidden
    if [[ "$1" =~ ^([a-zA-Z]+://[^:/@]+):.*@([^@]*)$ ]]; then printf '%s:***@%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
    else printf '%s' "$1"; fi
}

# proxy_urlenc <text> — percent-encoding of a login or a password: anything but A-Z a-z 0-9 . _ ~ - , byte by byte.
# The bytes come from od, not from bash's characters: "LC_ALL=C makes bash count bytes" does not hold on musl (Alpine),
# where a non-ASCII password came out encoded wrong.
proxy_urlenc() {
    local IFS=$' \t\n' out="" h c ch
    for h in $(printf '%s' "$1" | od -An -v -tx1); do
        c=$(( 16#$h ))
        if (( (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 45 || c == 46 || c == 95 || c == 126 )); then
            printf -v ch "\\x$h"; out+="$ch"
        else
            out+="%${h^^}"
        fi
    done
    printf '%s' "$out"
}
proxy_urldec() { local s="${1//+/%2B}"; printf '%b' "${s//%/\\x}"; }

# proxy_build <address> [login] [password] — the URL to keep. The address: host:port, or with http:// / https://
# (http:// is assumed). Prints nothing for an empty address.
proxy_build() {
    local addr; addr="$(trim "$1")"
    [[ -z "$addr" ]] && return 0
    [[ "$addr" == *://* ]] || addr="http://${addr}"
    addr="${addr%/}"
    local scheme="${addr%%://*}" hostport="${addr#*://}"
    # A whole URL pasted into the address, login included, with the login field left empty — kept as typed
    if [[ -z "${2:-}" && "$hostport" == *@* ]]; then printf '%s://%s' "${scheme,,}" "$hostport"; return 0; fi
    hostport="${hostport##*@}"   # otherwise the fields give the login
    if [[ -n "${2:-}" ]]; then
        printf '%s://%s%s@%s' "${scheme,,}" "$(proxy_urlenc "$2")" "${3:+:$(proxy_urlenc "$3")}" "$hostport"
    else
        printf '%s://%s' "${scheme,,}" "$hostport"
    fi
}

# proxy_split <url> — the parts of a kept URL: PROXY_ADDR (scheme://host:port), PROXY_USER, PROXY_PASS (decoded)
proxy_split() {
    local u="$1" rest cred
    PROXY_ADDR=""; PROXY_USER=""; PROXY_PASS=""
    [[ -z "$u" || "$u" == none ]] && return 0
    rest="${u#*://}"
    if [[ "$rest" == *@* ]]; then
        cred="${rest%@*}"; rest="${rest##*@}"
        PROXY_USER="$(proxy_urldec "${cred%%:*}")"
        [[ "$cred" == *:* ]] && PROXY_PASS="$(proxy_urldec "${cred#*:}")"
    fi
    PROXY_ADDR="${u%%://*}://${rest}"
    return 0
}

# proxy_wizard [current URL] — asks the address, a login and a password one at a time; the URL goes to PROXY_URL
# (empty when the address was left empty — "no proxy"). 1 if cancelled.
proxy_wizard() {
    local cur="${1:-}" addr user pass shown
    proxy_split "$cur"
    shown="${PROXY_ADDR#http://}"
    while true; do
        ui_note "The proxy's address: host:port, e.g. proxy.example.com:3128 (http:// is assumed;"
        ui_note "https://… only if the proxy itself speaks TLS). SOCKS proxies are not supported by aws-cli."
        ui_note "Empty — no proxy."
        addr="$(ui_input "  Proxy address" "$shown")" || return 1
        addr="$(trim "$addr")"
        if [[ -z "$addr" ]]; then PROXY_URL=""; return 0; fi
        ui_note "A login, if the proxy asks for one. Empty — no login."
        user="$(ui_input "  Login" "$PROXY_USER")" || return 1
        user="$(trim "$user")"; pass=""
        if [[ -n "$user" ]]; then
            if [[ -n "$PROXY_PASS" && "$user" == "$PROXY_USER" ]]; then
                pass="$(ui_password "  Password (hidden input; empty — keep the current one)")" || return 1
                [[ -z "$pass" ]] && pass="$PROXY_PASS"
            else
                pass="$(ui_password "  Password (hidden input; empty — none)")" || return 1
            fi
        fi
        PROXY_URL="$(proxy_build "$addr" "$user" "$pass")"
        proxy_valid "$PROXY_URL" && return 0
        ui_note "⚠ \"$(proxy_masked "$PROXY_URL")\" is not a proxy address: host:port, e.g. proxy.example.com:3128."
        [[ "$UI_MODE" == "none" ]] && return 1
        shown="$addr"
    done
}

# proxy_route_line <route> <url> — "through the common proxy host:3128", "straight" — for menus and status
proxy_route_line() {
    case "$1" in
        common) printf 'through the common proxy %s' "$(proxy_masked "$2")" ;;
        own)    printf 'through its own proxy %s' "$(proxy_masked "$2")" ;;
        *)      printf 'straight, no proxy' ;;
    esac
}

# Trims whitespace on both ends (a common copy-paste mistake). usage: v=$(trim "$v")
trim() {
    local s="$1"
    s="${s#"${s%%[![:space:]]*}"}"; s="${s%"${s##*[![:space:]]}"}"
    printf '%s' "$s"
}

# Writes a variable's value to the config (CONF_FILE).
# usage: conf_set VAR VALUE [--raw|--allow-empty]
#   --raw          write without quotes (for numbers)
#   --allow-empty  write even an empty value (to "reset the option")
#
# The value is escaped before substitution: there used to be a bare
# "sed -i "s|^VAR=.*|VAR=\"$VALUE\"|"" here, and any "&" in the value inserted
# the whole matched text into the config, while "|" broke the sed expression itself. This bit
# on webhook URLs, where "&" is common.
conf_set() {
    local var="$1" val="$2" mode="${3:-}"
    local conf="${CONF_FILE:?CONF_FILE is not set}"

    [[ -z "$val" && "$mode" != "--allow-empty" ]] && return 0
    [[ -f "$conf" ]] || return 0

    # The config is sourced by bash: a value with " $ ` or \ (a password, say) goes in single quotes,
    # otherwise bash would expand or cut it. The rest stays in double quotes, like the template.
    local line
    if [[ "$mode" == "--raw" ]]; then
        line="${var}=${val}"
    elif [[ "$val" == *[\"\$\`\\]* ]]; then
        line="${var}='${val//\'/\'\\\'\'}'"
    else
        line="${var}=\"${val}\""
    fi

    # The line is missing (config older than the template) — sed would silently do nothing and the value would be lost
    if ! grep -q "^${var}=" "$conf"; then
        printf '%s\n' "$line" >> "$conf"
        return 0
    fi

    # Escape what sed treats specially in the right-hand side of s|…|…|
    local esc="$line"
    esc="${esc//\\/\\\\}"     # backslash
    esc="${esc//|/\\|}"       # delimiter
    esc="${esc//&/\\&}"       # "the whole matched text"
    sed -i "s|^${var}=.*|${esc}|" "$conf"
}

# System CA bundle: Debian/Ubuntu, then the RHEL family. Prints the path.
system_ca_bundle() {
    local f
    for f in /etc/ssl/certs/ca-certificates.crt /etc/pki/tls/certs/ca-bundle.crt; do
        [[ -s "$f" ]] && { printf '%s' "$f"; return 0; }
    done
    return 1
}

# One head-bucket the way the backup will do it: only these keys and options, no ~/.aws and no stray
# AWS_* from the environment. Prints aws output (stderr); the exit code is aws's.
# usage: _s3_probe <access> <secret> <region> <endpoint> <bucket> <addressing> [aws options…]
_s3_probe() {
    local access="$1" secret="$2" region="$3" endpoint="$4" bucket="$5" addressing="$6"
    shift 6
    local -a cmd=(aws --endpoint-url "$endpoint" "$@" --cli-connect-timeout 10 --cli-read-timeout 20
                  s3api head-bucket --bucket "$bucket")
    command -v timeout >/dev/null 2>&1 && cmd=(timeout 60 "${cmd[@]}")
    # Exported in a subshell, not `env KEY=value …`: the keys would be on env's command line (ps).
    (
        unset AWS_PROFILE AWS_SESSION_TOKEN AWS_CA_BUNDLE
        export AWS_ACCESS_KEY_ID="$access" AWS_SECRET_ACCESS_KEY="$secret" \
            AWS_DEFAULT_REGION="${region:-us-east-1}" AWS_S3_ADDRESSING_STYLE="$addressing" \
            AWS_CONFIG_FILE=/dev/null AWS_SHARED_CREDENTIALS_FILE=/dev/null AWS_MAX_ATTEMPTS=2 \
            AWS_REQUEST_CHECKSUM_CALCULATION="${AWS_REQUEST_CHECKSUM_CALCULATION:-when_required}" \
            AWS_RESPONSE_CHECKSUM_VALIDATION="${AWS_RESPONSE_CHECKSUM_VALIDATION:-when_required}"
        # The storage's proxy (S3_CUR_PROXY — the caller sets it): `timeout aws` runs the binary, past the aws()
        # wrapper in lib.sh, so it is handed over here, inside this subshell only.
        if [[ -n "${S3_CUR_PROXY:-}" ]]; then
            export HTTPS_PROXY="$S3_CUR_PROXY" https_proxy="$S3_CUR_PROXY" HTTP_PROXY="$S3_CUR_PROXY" http_proxy="$S3_CUR_PROXY"
        fi
        # shellcheck disable=SC2069 # on purpose: only stderr goes to the caller
        "${cmd[@]}" 2>&1 >/dev/null
    )
}

# The last meaningful line of aws output (without urllib3 SSL warnings)
_s3_probe_reason() {
    printf '%s\n' "$1" | grep -v -E 'InsecureRequestWarning|urllib3|^[[:space:]]*$' | tail -1
}

# ==============================================================================
# STORAGE WIZARD — shared by the installer and the menu
# ==============================================================================
# store_wizard <role> <label> <example endpoint> [current values from ST] — asks for one storage's
# connection settings, checks the bucket and the certificate, keeps the answers in ST["role:FIELD"].
# Current ST values are offered as defaults (the secret too: empty input keeps it).
# store_save <role> — writes ST["role:*"] to CONF_FILE.
declare -A ST=()
store_wizard() {
    local role="$1" title="$2" example="$3" key secret ep ep_raw region bucket addr
    ui_note "Access/Secret are issued by the S3 provider in its storage control panel."
    key="$(ui_input "  Access Key" "${ST[$role:ACCESS_KEY]:-}")" || return 1
    if [[ -n "${ST[$role:SECRET_KEY]:-}" ]]; then
        secret="$(ui_password "  Secret Key (hidden input; empty — keep the current one)")" || return 1
        [[ -z "$secret" ]] && secret="${ST[$role:SECRET_KEY]}"
    else
        secret="$(ui_password "  Secret Key (hidden input)")" || return 1
    fi
    ep="$(ui_input "  Endpoint (e.g. ${example})" "${ST[$role:ENDPOINT]:-}")" || return 1
    region="$(ui_input "  Region (required: as your provider names it, e.g. us-east-1, ru-1, default)" "${ST[$role:REGION]:-us-east-1}")" || return 1
    bucket="$(ui_input "  Bucket name (create it beforehand in the provider's panel)" "${ST[$role:BUCKET]:-}")" || return 1

    key="$(trim "$key")"; secret="$(trim "$secret")"; region="$(trim "$region")"; bucket="$(trim "$bucket")"
    # Normalize the endpoint (add https:// if no scheme is given)
    ep_raw="$ep"
    ep="$(normalize_endpoint "$ep")"
    [[ -n "$ep_raw" && "$ep_raw" != "$ep" ]] && ui_note "Endpoint normalized to: ${ep}"

    ui_note "Bucket addressing style: path = endpoint/bucket (universal), virtual = bucket.endpoint. If unsure — keep path."
    if [[ "$UI_MODE" == "whiptail" ]]; then
        local cur="${ST[$role:ADDRESSING_STYLE]:-path}"
        addr="$(UI_DEFAULT="$cur" ui_menu "Addressing style" path "endpoint/bucket (universal)" virtual "bucket.endpoint")" || return 1
    else
        addr="$(ui_input "  Addressing style (path/virtual)" "${ST[$role:ADDRESSING_STYLE]:-path}")" || return 1
    fi
    case "$addr" in path|virtual) ;; *) addr="path" ;; esac

    if [[ -z "$key" || -z "$secret" || -z "$ep" || -z "$region" || -z "$bucket" ]]; then
        log_warn "${title}: some fields are empty — fill in ${role^^}_S3_* later in ${CONF_FILE}"
        ui_later "⚠ ${title}: some fields are empty — fill in ${role^^}_S3_* later in ${CONF_FILE}"
    fi

    # Whether aws trusts the certificate — checked, not asked (see s3_cert_check). Through the storage's proxy, if
    # it has one (<ROLE>_S3_PROXY, else S3_PROXY; "none" — straight): without it a closed host fails the check.
    local S3_CUR_PROXY="${ST[$role:PROXY]:-${S3_PROXY:-}}"
    [[ "$S3_CUR_PROXY" == none ]] && S3_CUR_PROXY=""
    ui_wait "Checking access to ${title}…"
    s3_cert_check "$title" "$key" "$secret" "$region" "$ep" "$bucket" "$addr"
    [[ -n "$CERT_REPORT" ]] && ui_later "$CERT_REPORT"

    ST["$role:ACCESS_KEY"]="$key"; ST["$role:SECRET_KEY"]="$secret"; ST["$role:ENDPOINT"]="$ep"
    ST["$role:REGION"]="$region"; ST["$role:BUCKET"]="$bucket"; ST["$role:ADDRESSING_STYLE"]="$addr"
    # Other options the user put into OPTS_EXTRA stay; only --ca-bundle follows the check, and only
    # when the check reached a verdict (a timeout says nothing about the certificate)
    local opts="${ST[$role:OPTS_EXTRA]:-}"
    if [[ -n "$CERT_DECIDED" ]]; then
        opts="$(printf '%s' "$opts" | sed -E 's/--ca-bundle[ =]+[^ ]+//g; s/  +/ /g')"
        opts="$(trim "${opts} ${CERT_OPTS}")"
    fi
    ST["$role:OPTS_EXTRA"]="$opts"
    return 0
}

store_save() {
    local role="$1" p="${1^^}_S3" f
    if [[ "$role" != "primary" ]]; then
        # Disabled — write that explicitly instead of keeping what was in the config
        if [[ "${ST[$role:ENABLED]:-false}" != "true" ]]; then
            conf_set "${p}_ENABLED" "false"
            return 0
        fi
        conf_set "${p}_ENABLED"  "true"
        conf_set "${p}_REQUIRED" "${ST[$role:REQUIRED]:-false}"
    fi
    for f in ACCESS_KEY SECRET_KEY ENDPOINT REGION BUCKET ADDRESSING_STYLE; do
        conf_set "${p}_${f}" "${ST[$role:$f]:-}"
    done
    conf_set "${p}_OPTS_EXTRA" "${ST[$role:OPTS_EXTRA]:-}" --allow-empty
    # The route to it: empty — the common S3_PROXY (or straight), "none" — straight, a URL — its own proxy.
    # An old config without the line gets it only when there is something to say.
    if [[ -n "${ST[$role:PROXY]:-}" ]] || grep -q "^${p}_PROXY=" "${CONF_FILE:?}" 2>/dev/null; then
        conf_set "${p}_PROXY" "${ST[$role:PROXY]:-}" --allow-empty
    fi
}

# A line of the certificate check report: logged now and collected in CERT_REPORT,
# so a dialog can show it afterwards. usage: _cert_say ok|warn|info <text>
_cert_say() {
    local level="$1"; shift
    case "$level" in
        ok)   log_ok "$*";   CERT_REPORT+="✓ $*"$'\n' ;;
        warn) log_warn "$*"; CERT_REPORT+="⚠ $*"$'\n' ;;
        *)    log "    $*";   CERT_REPORT+="  $*"$'\n' ;;
    esac
    return 0
}

# Checks whether aws trusts the S3 certificate and picks the option for *_OPTS_EXTRA.
# Asking about it is pointless: the answer is unknown at install time (answering "no" once left
# a copy at one S3-compatible provider broken: aws from snap lacks the GlobalSign Root R46 root, while the system
# bundle has it). So we try: without options, on CERTIFICATE_VERIFY_FAILED —
# with the system CA bundle. --no-verify-ssl is never set: without verification the storage can be
# spoofed. A truly self-signed one — put its root into /usr/local/share/ca-certificates/.
# No aws or empty fields — skip quietly (stays empty, as by default).
# usage: s3_cert_check <label> <access> <secret> <region> <endpoint> <bucket> <addressing>
# Result — in CERT_OPTS (empty — no options needed); the report — in CERT_REPORT;
# CERT_DECIDED=yes when the check reached a verdict (reachable, with or without the system bundle).
s3_cert_check() {
    local label="$1" access="$2" secret="$3" region="$4" endpoint="$5" bucket="$6" addressing="$7"
    local out rc bundle
    CERT_OPTS=""; CERT_REPORT=""; CERT_DECIDED=""
    type -P aws >/dev/null 2>&1 || return 0
    [[ -n "$access" && -n "$secret" && -n "$endpoint" && -n "$bucket" ]] || return 0

    out="$(_s3_probe "$access" "$secret" "$region" "$endpoint" "$bucket" "$addressing")" && rc=0 || rc=$?
    if (( rc == 0 )); then
        CERT_DECIDED="yes"
        _cert_say ok "${label}: bucket ${bucket} is reachable"
        return 0
    fi
    if [[ "$out" != *CERTIFICATE_VERIFY_FAILED* ]]; then
        if (( rc == 124 )); then
            _cert_say warn "${label}: endpoint ${endpoint} did not respond within 60 s"
        else
            _cert_say warn "${label}: bucket check failed — $(_s3_probe_reason "$out")"
        fi
        _cert_say info "Check the keys, endpoint, bucket and addressing style; later — validate-config.sh"
        return 0
    fi

    if ! bundle="$(system_ca_bundle)"; then
        _cert_say warn "${label}: aws does not trust the certificate, and no system CA bundle was found"
        _cert_say info "Install the ca-certificates package and add --ca-bundle <bundle> to backup.conf"
        return 0
    fi
    out="$(_s3_probe "$access" "$secret" "$region" "$endpoint" "$bucket" "$addressing" --ca-bundle "$bundle")" && rc=0 || rc=$?
    if [[ "$out" == *CERTIFICATE_VERIFY_FAILED* ]]; then
        _cert_say warn "${label}: the certificate is rejected even with the system CA bundle — not writing the option"
        _cert_say info "If the certificate is self-signed: its root into /usr/local/share/ca-certificates/, then"
        _cert_say info "update-ca-certificates and --ca-bundle ${bundle} in backup.conf"
        return 0
    fi
    CERT_OPTS="--ca-bundle ${bundle}"; CERT_DECIDED="yes"
    _cert_say ok "${label}: aws does not trust the certificate out of the box, it does with the system CA bundle; writing ${CERT_OPTS}"
    if (( rc != 0 )); then
        _cert_say warn "${label}: but the bucket check itself failed — $(_s3_probe_reason "$out")"
        _cert_say info "Check the keys, bucket and addressing style; later — validate-config.sh"
    fi
    return 0
}

# ==============================================================================
# Notification settings — shared by install.sh and the menu.
# The wizards keep the answers in NT[VAR] (VAR = the backup.conf name); notify_save writes them.
# A test message goes through lib.sh in a separate bash with only these settings (NOTIFY_LIB — its path).
# ==============================================================================
NT_KEYS=(EMAIL_TO SMTP_HOST SMTP_SECURITY SMTP_PORT SMTP_USER SMTP_PASSWORD SMTP_FROM
         SLACK_WEBHOOK_URL TEAMS_WEBHOOK_URL PAGERDUTY_ROUTING_KEY PAGERDUTY_REGION NTFY_URL NTFY_TOKEN
         NOTIFY_WEBHOOK_URL NOTIFY_WEBHOOK_FORMAT TELEGRAM_BOT_TOKEN TELEGRAM_CHAT_ID APPRISE_URLS)
declare -A NT=()

# notify_load — the current values (from the sourced config) into NT
notify_load() {
    local k
    for k in "${NT_KEYS[@]}"; do NT[$k]="${!k:-}"; done
    NT[NOTIFY_WEBHOOK_FORMAT]="${NT[NOTIFY_WEBHOOK_FORMAT]:-auto}"
    NT[SMTP_SECURITY]="${NT[SMTP_SECURITY]:-starttls}"
    NT[PAGERDUTY_REGION]="${NT[PAGERDUTY_REGION]:-us}"
    return 0
}

PD_TEST_ASK="Send a test incident to PagerDuty? It is resolved at once, but whoever is on call gets paged."

# notify_label <channel> — its name for people
notify_label() {
    case "$1" in
        email) printf 'Email' ;; slack) printf 'Slack' ;; teams) printf 'Microsoft Teams' ;;
        pagerduty) printf 'PagerDuty' ;; ntfy) printf 'ntfy' ;; webhook) printf 'Webhook' ;;
        telegram) printf 'Telegram' ;; apprise) printf 'Apprise' ;; *) printf '%s' "$1" ;;
    esac
}

# notify_save — NT into CONF_FILE (empty values too: that is how a channel is turned off)
notify_save() {
    local k
    for k in "${NT_KEYS[@]}"; do conf_set "$k" "${NT[$k]:-}" --allow-empty; done
}

# _nt_clear <channel> — turn a channel off in NT
_nt_clear() {
    local k
    case "$1" in
        email)     for k in EMAIL_TO SMTP_HOST SMTP_PORT SMTP_USER SMTP_PASSWORD SMTP_FROM; do NT[$k]=""; done
                   NT[SMTP_SECURITY]="starttls" ;;
        slack)     NT[SLACK_WEBHOOK_URL]="" ;;
        teams)     NT[TEAMS_WEBHOOK_URL]="" ;;
        pagerduty) NT[PAGERDUTY_ROUTING_KEY]=""; NT[PAGERDUTY_REGION]="us" ;;
        ntfy)      NT[NTFY_URL]=""; NT[NTFY_TOKEN]="" ;;
        webhook)   NT[NOTIFY_WEBHOOK_URL]=""; NT[NOTIFY_WEBHOOK_FORMAT]="auto" ;;
        telegram)  NT[TELEGRAM_BOT_TOKEN]=""; NT[TELEGRAM_CHAT_ID]="" ;;
        apprise)   NT[APPRISE_URLS]="" ;;
    esac
}

# notify_probe <channel> — a test message with the NT settings. 0 if delivered; the error on stdout.
notify_probe() {
    local ch="$1" lib="${NOTIFY_LIB:-${SCRIPT_DIR:-.}/lib.sh}"
    command -v curl >/dev/null 2>&1 || { echo "curl is not installed"; return 1; }
    # The settings go to the inner bash exported, not as `env KEY=value` arguments: the token and the
    # SMTP password would be on its command line, seen by any user of the host in ps.
    (
        local k
        export NOTIFY_NAME="${NOTIFY_NAME:-}"
        for k in "${NT_KEYS[@]}"; do export "$k=${NT[$k]:-}"; done
        # shellcheck disable=SC2016 # $1/$2 belong to the inner bash
        bash -c 'source "$1" >/dev/null 2>&1 || { echo "cannot load $1"; exit 1; }
            notify_test "$2" 2>&1 >/dev/null' "${0##*/}" "$lib" "$ch"   # $0 = the caller: "Sent by docker-backup-s3"
    )
}

# notify_hint <channel> <error> — a note on what usually causes this error
notify_hint() {
    case "$1:$2" in
        telegram:*"chat not found"*)
            ui_note "💡 The chat ID is wrong, or nobody has started the bot yet: open the bot in Telegram and press Start." ;;
        telegram:*Unauthorized*|telegram:*"Not Found"*)
            ui_note "💡 The token is wrong or revoked: copy it again from @BotFather." ;;
        telegram:*blocked*|telegram:*Forbidden*|telegram:*"not a member"*)
            ui_note "💡 The bot is blocked, or it is not in the group: unblock it, or add it to the group." ;;
        slack:*"HTTP 403"*|slack:*"HTTP 404"*|slack:*"HTTP 410"*)
            ui_note "💡 The webhook URL is wrong, or it was removed (or its channel archived): add a new one in the Slack app." ;;
        teams:*"HTTP 400"*)
            ui_note "💡 The workflow rejected the card: create it from the template \"Post to a channel when a webhook request is received\"." ;;
        teams:*"HTTP 401"*|teams:*"HTTP 403"*|teams:*"HTTP 404"*)
            ui_note "💡 The URL is wrong, or the workflow was turned off or deleted: copy its URL again." ;;
        ntfy:*"HTTP 401"*|ntfy:*"HTTP 403"*)
            ui_note "💡 The topic is protected: give an access token that may publish to it (ntfy: Account → Access tokens)." ;;
        apprise:*"not installed"*)
            ui_note "💡 Install it: pip install apprise (or apt install apprise), then send the test again." ;;
        pagerduty:*"HTTP 400"*)
            ui_note "💡 PagerDuty rejected the event: the integration key is wrong. It is the Events API v2 key of a service integration." ;;
        pagerduty:*"HTTP 429"*)
            ui_note "💡 PagerDuty limits how often events come in: try again in a minute." ;;
        webhook:*"HTTP 400"*)
            ui_note "💡 The receiver rejected the payload: pick its format explicitly (discord / slack / json)." ;;
        webhook:*"HTTP 401"*|webhook:*"HTTP 403"*|webhook:*"HTTP 404"*)
            ui_note "💡 The URL or its token is wrong, or the webhook was deleted." ;;
        email:*"Login denied"*|email:*535*)
            ui_note "💡 Wrong login or password (Gmail, Outlook and others need an app password)." ;;
        email:*connect*|email:*"timed out"*)
            ui_note "💡 The server or port is unreachable: check them; many hosting providers block outgoing port 25." ;;
        email:*SSL*|email:*certificate*)
            ui_note "💡 TLS failed: tls is for port 465, starttls for 587." ;;
    esac
    return 0
}

# _nt_verify <channel> <where to look> — sends a test message.
# 0: keep the settings (delivered, kept anyway, or turned off); 1: enter them again.
_nt_verify() {
    local ch="$1" where="$2" err
    [[ "${NON_INTERACTIVE:-false}" == "true" ]] && return 0
    if err="$(notify_probe "$ch")"; then
        ui_note "✓ The test message was sent — check ${where}."
        return 0
    fi
    ui_note "✗ ${err:-unknown error}"
    notify_hint "$ch" "$err"
    ui_yesno "Enter the settings again?" y && return 1
    ui_yesno "Keep these settings anyway?" n || _nt_clear "$ch"
    return 0
}

# The wizards: 0 when done (an empty first answer turns the channel off), 1 if cancelled.
slack_wizard() {
    local url
    ui_title "Slack"
    ui_note "api.slack.com/apps → Create New App → Incoming Webhooks → on → Add New Webhook → pick the channel → copy the URL."
    while true; do
        url="$(ui_input "  Webhook URL (empty — no Slack)" "${NT[SLACK_WEBHOOK_URL]:-}")" || return 1
        url="$(trim "$url")"
        [[ -z "$url" ]] && { _nt_clear slack; return 0; }
        if ! [[ "$url" == https://hooks.slack.com/* ]]; then
            ui_note "✗ A Slack webhook URL starts with https://hooks.slack.com/ (for Mattermost or another receiver use the webhook)"
            [[ "${NON_INTERACTIVE:-false}" == "true" ]] && { _nt_clear slack; return 0; }
            continue
        fi
        NT[SLACK_WEBHOOK_URL]="$url"
        _nt_verify slack "the Slack channel" && return 0
    done
}

teams_wizard() {
    local url
    ui_title "Microsoft Teams"
    ui_note "In the channel: ⋯ → Workflows → \"Post to a channel when a webhook request is received\" → Add workflow → copy the URL."
    ui_note "(Office 365 connectors — the old \"Incoming Webhook\" — are retired by Microsoft: use a workflow.)"
    while true; do
        url="$(ui_input "  Workflow URL (empty — no Teams)" "${NT[TEAMS_WEBHOOK_URL]:-}")" || return 1
        url="$(trim "$url")"
        [[ -z "$url" ]] && { _nt_clear teams; return 0; }
        if ! [[ "$url" == https://* ]]; then
            ui_note "✗ The URL must start with https://"
            [[ "${NON_INTERACTIVE:-false}" == "true" ]] && { _nt_clear teams; return 0; }
            continue
        fi
        NT[TEAMS_WEBHOOK_URL]="$url"
        _nt_verify teams "the Teams channel" && return 0
    done
}

ntfy_wizard() {
    local url token
    ui_title "ntfy"
    ui_note "Push to a phone with the ntfy app: subscribe to a topic there, then give its URL here — https://ntfy.sh/<topic> or your own server."
    ui_note "On ntfy.sh anyone who knows a topic's name can read it: pick a long, random one, or use a protected topic and a token."
    while true; do
        url="$(ui_input "  Topic URL (empty — no ntfy)" "${NT[NTFY_URL]:-}")" || return 1
        url="$(trim "$url")"; url="${url%/}"
        [[ -z "$url" ]] && { _nt_clear ntfy; return 0; }
        if ! [[ "$url" =~ ^https?://[^/]+/.+ ]]; then
            ui_note "✗ A topic URL looks like https://ntfy.sh/<topic>"
            [[ "${NON_INTERACTIVE:-false}" == "true" ]] && { _nt_clear ntfy; return 0; }
            continue
        fi
        token="$(ui_input "  Access token (empty — an open topic)" "${NT[NTFY_TOKEN]:-}")" || return 1
        NT[NTFY_URL]="$url"; NT[NTFY_TOKEN]="$(trim "$token")"
        _nt_verify ntfy "the ntfy app" && return 0
    done
}

apprise_wizard() {
    local urls
    ui_title "Apprise"
    ui_note "One setting for 100+ services — Matrix, Gotify, Pushover, Signal, Opsgenie, Rocket.Chat and more: github.com/caronc/apprise/wiki"
    command -v apprise >/dev/null 2>&1 || ui_note "⚠ apprise is not installed on this host: pip install apprise (or apt install apprise)."
    while true; do
        urls="$(ui_input "  Apprise URLs, space-separated (empty — no Apprise)" "${NT[APPRISE_URLS]:-}")" || return 1
        urls="$(trim "$urls")"
        [[ -z "$urls" ]] && { _nt_clear apprise; return 0; }
        if [[ "$urls" != *://* ]]; then
            ui_note "✗ An Apprise URL looks like service://… (for example, pover://user@token)"
            [[ "${NON_INTERACTIVE:-false}" == "true" ]] && { _nt_clear apprise; return 0; }
            continue
        fi
        NT[APPRISE_URLS]="$urls"
        _nt_verify apprise "the services" && return 0
    done
}

pagerduty_wizard() {
    local key region
    ui_title "PagerDuty"
    ui_note "Services → your service → Integrations → Add an integration → Events API V2 → copy the Integration Key."
    ui_note "A failed run opens an incident, the next good run resolves it: one incident per server and job, not one per night."
    while true; do
        key="$(ui_input "  Integration key (empty — no PagerDuty)" "${NT[PAGERDUTY_ROUTING_KEY]:-}")" || return 1
        key="$(trim "$key")"
        [[ -z "$key" ]] && { _nt_clear pagerduty; return 0; }
        [[ "$key" =~ ^[A-Za-z0-9]{32}$ ]] || ui_note "⚠ An unusual key: an Events API v2 integration key is 32 letters and digits."
        region="$(UI_DEFAULT="${NT[PAGERDUTY_REGION]:-us}" ui_menu "Service region of the PagerDuty account" \
            us "US — the account opens at <name>.pagerduty.com" \
            eu "EU — the account opens at <name>.eu.pagerduty.com")" || return 1
        NT[PAGERDUTY_ROUTING_KEY]="$key"; NT[PAGERDUTY_REGION]="$region"
        [[ "${NON_INTERACTIVE:-false}" == "true" ]] && return 0
        ui_yesno "$PD_TEST_ASK" y || return 0
        _nt_verify pagerduty "PagerDuty: the test incident, already resolved" && return 0
    done
}

tg_wizard() {
    local token chat
    ui_title "Telegram"
    ui_note "The bot: @BotFather → /newbot → copy the token."
    ui_note "The chat ID: @userinfobot → /start. For a group, add the bot to it: the ID is negative."
    ui_note "⚠ Open a chat with the bot and press Start first: a bot cannot message you before that."
    while true; do
        token="$(ui_input "  Bot token (empty — no Telegram)" "${NT[TELEGRAM_BOT_TOKEN]:-}")" || return 1
        token="$(trim "$token")"
        [[ -z "$token" ]] && { _nt_clear telegram; return 0; }
        [[ "$token" =~ ^[0-9]+:[A-Za-z0-9_-]+$ ]] || ui_note "⚠ An unusual token format (expected 123456789:ABCdef…)."
        chat="$(ui_input "  Chat ID" "${NT[TELEGRAM_CHAT_ID]:-}")" || return 1
        chat="$(trim "$chat")"
        [[ -z "$chat" ]] && { _nt_clear telegram; return 0; }
        [[ "$chat" =~ ^-?[0-9]+$ || "$chat" == @* ]] || ui_note "⚠ A chat ID is a number (negative for groups) or @channel."
        NT[TELEGRAM_BOT_TOKEN]="$token"; NT[TELEGRAM_CHAT_ID]="$chat"
        _nt_verify telegram "Telegram" && return 0
    done
}

webhook_wizard() {
    local url fmt
    ui_title "Webhook"
    ui_note "Discord: channel settings → Integrations → Webhooks → Copy Webhook URL."
    ui_note "Mattermost, Rocket.Chat: an incoming webhook. Any other URL gets JSON: text, level, server, title, details, time."
    while true; do
        url="$(ui_input "  Webhook URL (empty — no webhook)" "${NT[NOTIFY_WEBHOOK_URL]:-}")" || return 1
        url="$(trim "$url")"
        [[ -z "$url" ]] && { _nt_clear webhook; return 0; }
        if ! [[ "$url" =~ ^https?:// ]]; then
            ui_note "✗ The URL must start with http:// or https://"
            [[ "${NON_INTERACTIVE:-false}" == "true" ]] && { _nt_clear webhook; return 0; }
            continue
        fi
        fmt="$(UI_DEFAULT="${NT[NOTIFY_WEBHOOK_FORMAT]:-auto}" ui_menu "Payload format" \
            auto    "auto — by the URL (Discord, Slack, otherwise json)" \
            discord "discord — {\"content\"}" \
            slack   "slack — {\"text\"} (also Mattermost, Rocket.Chat)" \
            json    "json — text, level, server, title, details, time")" || return 1
        NT[NOTIFY_WEBHOOK_URL]="$url"; NT[NOTIFY_WEBHOOK_FORMAT]="$fmt"
        _nt_verify webhook "the channel" && return 0
    done
}

email_wizard() {
    local to host sec port def user pass from
    ui_title "Email"
    ui_note "Any SMTP account works: your mail server, a mail service, Gmail or Outlook with an app password."
    while true; do
        to="$(ui_input "  Send to (addresses, space-separated; empty — no email)" "${NT[EMAIL_TO]:-}")" || return 1
        to="$(trim "$to")"
        [[ -z "$to" ]] && { _nt_clear email; return 0; }
        host="$(ui_input "  SMTP server" "${NT[SMTP_HOST]:-}")" || return 1
        host="$(trim "$host")"
        [[ -z "$host" ]] && { _nt_clear email; return 0; }
        sec="$(UI_DEFAULT="${NT[SMTP_SECURITY]:-starttls}" ui_menu "Connection security" \
            starttls "STARTTLS, port 587 (most servers)" \
            tls      "TLS, port 465" \
            none     "none, port 25 (unencrypted)")" || return 1
        case "$sec" in tls) def=465 ;; none) def=25 ;; *) def=587 ;; esac
        port="$(ui_input "  Port" "${NT[SMTP_PORT]:-$def}")" || return 1
        port="$(trim "$port")"; [[ "$port" == "$def" ]] && port=""
        user="$(ui_input "  Login (empty — without login)" "${NT[SMTP_USER]:-}")" || return 1
        user="$(trim "$user")"
        pass=""
        if [[ -n "$user" ]]; then
            if [[ -n "${NT[SMTP_PASSWORD]:-}" ]]; then
                pass="$(ui_password "  Password (empty — keep the current one)")" || return 1
                [[ -z "$pass" ]] && pass="${NT[SMTP_PASSWORD]}"
            else
                pass="$(ui_password "  Password")" || return 1
            fi
        fi
        from="$(ui_input "  Sender address" "${NT[SMTP_FROM]:-$user}")" || return 1
        from="$(trim "$from")"
        NT[EMAIL_TO]="$to"; NT[SMTP_HOST]="$host"; NT[SMTP_SECURITY]="$sec"; NT[SMTP_PORT]="$port"
        NT[SMTP_USER]="$user"; NT[SMTP_PASSWORD]="$pass"; NT[SMTP_FROM]="$from"
        _nt_verify email "the inbox (and spam)" && return 0
    done
}
