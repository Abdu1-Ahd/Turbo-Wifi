#!/usr/bin/env bash
# ==============================================================================
#   TURBO-WIFI : measure first, change only what helps, undo exactly
#   Platforms  : macOS (bash 3.2+) | Linux
# ==============================================================================
# Everything is a function and main runs from the last line only, so a truncated
# download does nothing and tests can source this file. No `set -e/-u`.

SYS_PATH="/usr/sbin:/usr/bin:/sbin:/bin"
SYS_NET="/sys/class/net"
RESOLV_CONF="/etc/resolv.conf"
LEGACY_FILE="/var/tmp/.turbowifi_snapshot.env"
TTY_DEV="/dev/tty"
RAW_URL="https://raw.githubusercontent.com/Abdu1-Ahd/Turbo-Wifi/main/TurboWiFi.command"
STATE_DIR="" SCRATCH="" STATE_TMP="" STATE_ERR="" SELF="" OS="" WIFI_DEV="" WIFI_SERVICE=""
GW="" GW_DEV="" PS_STATE="" DNS_OFFER="" DNS_BLOCK="" CHANGED=0 W="" LOAD_PID=""

CF_DNS="1.1.1.1 1.0.0.1 2606:4700:4700::1111 2606:4700:4700::1001"
GOOGLE_DNS="8.8.8.8 8.8.4.4 2001:4860:4860::8888 2001:4860:4860::8844"
V1_DNS="1.1.1.1 1.0.0.1 8.8.8.8"
DNS_NAMES="google.com youtube.com facebook.com wikipedia.org amazon.com apple.com microsoft.com github.com cloudflare.com netflix.com"
TAB=$'\t'

C_CYAN="" C_GREEN="" C_WHITE="" C_YELLOW="" C_RED="" C_GRAY="" C_RESET=""
init_colors() {
    [ -t 1 ] || return 0
    C_CYAN='\033[0;36m' C_GREEN='\033[0;32m' C_WHITE='\033[1;37m' C_YELLOW='\033[1;33m'
    C_RED='\033[0;31m' C_GRAY='\033[0;90m' C_RESET='\033[0m'
}

# badge STATUS LABEL DETAIL
badge() {
    local mark="[i]" color="$C_GRAY"
    case "$1" in
        APPLIED) mark="[+]" color="$C_GREEN" ;;
        OPTIMAL) mark="[=]" color="$C_CYAN" ;;
        BYPASS)  mark="[!]" color="$C_YELLOW" ;;
        FAILED)  mark="[×]" color="$C_RED" ;;
    esac
    local detail="$3"
    [ "$1" = FAILED ] && detail="Failed: $3"
    printf '  %b%s%b %-26s: %s\n' "$color" "$mark" "$C_RESET" "$2" "$detail"
}
finding() { printf '  %b%s%b %s\n' "$C_YELLOW" "$1" "$C_RESET" "$2"; }
note() { printf '  %b[i] %s%b\n' "$C_GRAY" "$1" "$C_RESET"; }

# External text (SSID, profile names) must not carry terminal control codes.
clean() { # relies on LC_ALL=C (set by main): ASCII controls, then UTF-8 C1 controls
    local s="${1//[[:cntrl:]]/}" c1=$'\302['$'\200'-$'\237'']'
    printf '%s' "${s//$c1/}"
}

usage() {
    printf '%s\n' \
        "TurboWiFi - measure first, change only what helps, undo exactly" \
        "" \
        "Usage: bash TurboWiFi.command [option]" \
        "  (none)       diagnose, then choose with a key" \
        "  --diagnose   report only, changes nothing (no root needed)" \
        "  --apply      apply the recommended settings (never DNS)" \
        "  --undo       put back what TurboWiFi changed (also --restore, -u, -U)" \
        "  --help       this text"
}

parse_args() {
    ACTION=menu
    [ $# -eq 0 ] && return 0
    if [ $# -eq 1 ]; then
        case "$1" in
            --diagnose) ACTION=diagnose; return 0 ;;
            --apply) ACTION=apply; return 0 ;;
            --undo|--restore|-u|-U) ACTION=undo; return 0 ;;
            --help) ACTION=help; return 0 ;;
        esac
    fi
    usage >&2
    return 2
}

# ------------------------------------------------------------------ platform
is_root() { [ "${EUID:-$(id -u)}" -eq 0 ]; }
have_tty() { [ -t 1 ] && (: < "$TTY_DEV") 2>/dev/null; }

# Absolute path of this script, empty when piped (curl | bash, bash <(curl)).
find_self() {
    local src="${BASH_SOURCE[0]:-}" dir="."
    SELF=""
    [ -n "$src" ] && [ -f "$src" ] || return 0
    case "$src" in */*) dir="${src%/*}" ;; esac
    dir="$(CDPATH='' cd "${dir:-/}" >/dev/null && pwd)" || return 0
    SELF="$dir/${src##*/}"
}

detect_os() {
    case "$(uname -s 2>/dev/null)" in
        Darwin*) OS=Darwin; [ -n "$STATE_DIR" ] || STATE_DIR=/var/db/turbowifi ;;
        Linux*)  OS=Linux;  [ -n "$STATE_DIR" ] || STATE_DIR=/var/lib/turbowifi ;;
        *)       OS=Unknown ;;
    esac
}

is_dev() { local re='^[A-Za-z0-9_][A-Za-z0-9_.:@-]{0,14}$'; [[ $1 =~ $re ]]; }
is_uuid() { local re='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'; [[ $1 =~ $re ]]; }
is_service() {
    case "$1" in ""|-*|*[[:cntrl:]]*) return 1 ;; esac
    [ ${#1} -le 128 ]
}
is_ip() {
    local addr="${1%%[%#]*}" extra
    local o='(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])'
    local v4="^($o\\.){3}$o\$" v6='^[0-9A-Fa-f:.]+$' suffix='^([%#][A-Za-z0-9_.-]+)*$'
    extra="${1#"$addr"}"
    [[ $extra =~ $suffix ]] || return 1
    [[ $addr =~ $v4 ]] && return 0
    [[ $addr =~ $v6 ]] && case "$addr" in *:*:*) return 0 ;; esac
    return 1
}
# every space-separated word is an IP address, and there is at least one
is_ip_list() {
    local ip list
    read -r -a list <<< "$1"
    [ ${#list[@]} -gt 0 ] || return 1
    for ip in "${list[@]}"; do is_ip "$ip" || return 1; done
}
# Sets W: one line, single spaces, from any mix of spaces, newlines, commas, pipes.
words() {
    local IFS=$' ,|\n\r\t' a
    read -r -d '' -a a <<< "$1"
    W="${a[*]}"
}

# ------------------------------------------------------------------ adapter
get_active_wifi() {
    local p dev first="" up="" routed="" routes line
    WIFI_DEV="" WIFI_SERVICE=""
    if [ "$OS" = Darwin ]; then
        dev="$(networksetup -listallhardwareports 2>/dev/null |
            awk '/^Hardware Port: (Wi-Fi|AirPort)$/ { getline; print $2; exit }')"
        is_dev "$dev" || return 0
        WIFI_DEV="$dev"
        # "(*) Name" is a disabled service; the ")" keeps en1 from matching en10.
        WIFI_SERVICE="$(networksetup -listnetworkserviceorder 2>/dev/null | awk -v dev="Device: $dev)" '
            /^\([0-9*]+\) / { off = /^\(\*\)/; name = $0; sub(/^\([0-9*]+\) /, "", name); next }
            index($0, dev) && !off { print name; exit }')"
        return 0
    fi
    words "$(ip route show default 2>/dev/null)"; routes="$W"
    for p in "$SYS_NET"/*/wireless "$SYS_NET"/*/phy80211; do
        [ -e "$p" ] || continue
        dev="${p%/*}"; dev="${dev##*/}"
        is_dev "$dev" || continue
        [ -n "$first" ] || first="$dev"
        case " $routes " in *" dev $dev "*) routed="$dev" ;; esac
        line=""; [ -r "$SYS_NET/$dev/operstate" ] && read -r line < "$SYS_NET/$dev/operstate"
        [ "$line" = up ] && up="$dev"
    done
    WIFI_DEV="${routed:-${up:-$first}}"
    WIFI_SERVICE="$WIFI_DEV"
}

# Sets GW (always an IP address, or empty) and GW_DEV (interface of the route).
get_default_gateway() {
    local out
    GW="" GW_DEV=""
    if [ "$OS" = Darwin ]; then
        out="$(route -n get default 2>/dev/null |
            awk '/gateway:/ { g = $2 } /interface:/ { d = $2 } END { print (g ? g : "-"), d }')"
    else
        out="$(ip route show default 2>/dev/null | awk -v want="$WIFI_DEV" '
            $1 == "default" {
                g = d = ""
                for (i = 2; i < NF; i++) { if ($i == "via") g = $(i+1); if ($i == "dev") d = $(i+1) }
                if (first == "") first = d
                if (g != "" && (gw == "" || d == want)) { gw = g; dev = d }
            }
            END { print (gw ? gw : "-"), (gw ? dev : first) }')"
    fi
    read -r GW GW_DEV <<< "$out"
    is_ip "$GW" || GW=""
}

# ------------------------------------------------------------------ settings
# One engine: each setting type has read_<type> and write_<type> taking a scope
# (device, connection UUID or service name) and one value string.
# nmcli DNS value: "ipv4.dns|ipv4.ignore-auto-dns|ipv6.dns|ipv6.ignore-auto-dns"

read_power() {
    local out
    out="$(iw dev "$1" get power_save 2>/dev/null </dev/null)" || return 1
    case "${out##* }" in on|off) printf '%s' "${out##* }" ;; *) return 1 ;; esac
}
write_power() { iw dev "$1" set power_save "$2" </dev/null >/dev/null 2>&1; }

read_dns_mac() {
    local out
    out="$(networksetup -getdnsservers "$1" 2>/dev/null </dev/null)" || return 1
    case "$out" in *"There aren't any DNS Servers"*) printf 'Empty'; return 0 ;; esac
    words "$out"
    is_ip_list "$W" || return 1
    printf '%s' "$W"
}
write_dns_mac() {
    local list
    read -r -a list <<< "$2"
    networksetup -setdnsservers "$1" "${list[@]}" </dev/null >/dev/null 2>&1 || return 1
    dscacheutil -flushcache >/dev/null 2>&1
    killall -HUP mDNSResponder >/dev/null 2>&1
    return 0
}

read_dns_resolved() {
    local out
    out="$(resolvectl dns "$1" 2>/dev/null </dev/null)" || return 1
    case "$out" in "Link "*"):"*) ;; *) return 1 ;; esac
    words "${out#*):}"
    printf '%s' "${W:--}"
}
write_dns_resolved() {
    local list
    read -r -a list <<< "$2"
    resolvectl dns "$1" "${list[@]}" </dev/null >/dev/null 2>&1 || return 1
    resolvectl flush-caches </dev/null >/dev/null 2>&1
    return 0
}
# Runtime DNS is undone with revert, which hands the link back to its manager.
undo_dns_resolved() {
    local now
    resolvectl revert "$1" </dev/null >/dev/null 2>&1 || return 1
    resolvectl flush-caches </dev/null >/dev/null 2>&1
    now="$(read_dns_resolved "$1")" || return 1
    [ "$now" = "$2" ] && return 0
    [ "$now" = "$CF_DNS" ] || [ "$now" = "$GOOGLE_DNS" ] && return 1
    [ "$now" != - ]   # empty now but not before: needs a reconnect
}

nm_get() { nmcli -e no -g "$2" connection show uuid "$1" 2>/dev/null </dev/null; }
nm_uuid_of() { nmcli -t -f UUID,DEVICE connection show --active 2>/dev/null </dev/null | awk -F: -v d="$1" '$2 == d { print $1; exit }'; }
nm_device_of() { nmcli -t -f UUID,DEVICE connection show --active 2>/dev/null </dev/null | awk -F: -v u="$1" '$1 == u { print $2; exit }'; }
read_dns_nm() {
    local d4 i4 d6 i6
    d4="$(nm_get "$1" ipv4.dns)" || return 1
    i4="$(nm_get "$1" ipv4.ignore-auto-dns)" || return 1
    d6="$(nm_get "$1" ipv6.dns)" || return 1
    i6="$(nm_get "$1" ipv6.ignore-auto-dns)" || return 1
    words "$d4"; d4="${W// /,}"
    words "$d6"; d6="${W// /,}"
    printf '%s|%s|%s|%s' "${d4:--}" "$i4" "${d6:--}" "$i6"
}
write_dns_nm() {
    local d4 i4 d6 i6 dev
    IFS='|' read -r d4 i4 d6 i6 <<< "$2"
    [ "$d4" = - ] && d4=""
    [ "$d6" = - ] && d6=""
    nmcli connection modify uuid "$1" ipv4.dns "$d4" ipv4.ignore-auto-dns "$i4" \
        ipv6.dns "$d6" ipv6.ignore-auto-dns "$i6" </dev/null >/dev/null 2>&1 || return 1
    dev="$(nm_device_of "$1")"
    [ -z "$dev" ] && return 0   # not connected: takes effect on next connect
    nmcli device reapply "$dev" </dev/null >/dev/null 2>&1
}

valid_value() {
    local d4 i4 d6 i6 extra
    case "$1" in
        power) [ "$2" = on ] || [ "$2" = off ] ;;
        dns_mac) [ "$2" = Empty ] || is_ip_list "$2" ;;
        dns_resolved) [ "$2" = - ] || is_ip_list "$2" ;;
        dns_nm)
            IFS='|' read -r d4 i4 d6 i6 extra <<< "$2"
            [ -z "$extra" ] || return 1
            case "$i4" in yes|no) ;; *) return 1 ;; esac
            case "$i6" in yes|no) ;; *) return 1 ;; esac
            { [ "$d4" = - ] || is_ip_list "${d4//,/ }"; } && { [ "$d6" = - ] || is_ip_list "${d6//,/ }"; } ;;
        *) return 1 ;;
    esac
}
valid_entry() { # type scope value
    case "$OS:$1" in
        Linux:power|Linux:dns_resolved) is_dev "$2" ;;
        Linux:dns_nm) is_uuid "$2" ;;
        Darwin:dns_mac) is_service "$2" ;;
        *) return 1 ;;
    esac && valid_value "$1" "$3"
}

# ------------------------------------------------------------------ state
# $STATE_DIR/state.tsv: "type<TAB>scope<TAB>original". Data only, never sourced.
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null; }
owner_uid() { stat -c %u "$1" 2>/dev/null || stat -f %u "$1" 2>/dev/null; }

secure_state() {
    local mode f="$STATE_DIR/state.tsv"
    STATE_ERR=""
    if [ -L "$STATE_DIR" ]; then STATE_ERR="$STATE_DIR is a symlink"
    elif [ ! -d "$STATE_DIR" ]; then STATE_ERR="$STATE_DIR is not a directory"
    elif [ ! -O "$STATE_DIR" ]; then STATE_ERR="$STATE_DIR is owned by someone else"
    else
        mode="$(file_mode "$STATE_DIR")"
        case "$mode" in ""|*[!0-7]*) STATE_ERR="cannot read permissions of $STATE_DIR" ;;
            *) [ $(( 8#$mode & 8#022 )) -eq 0 ] || STATE_ERR="$STATE_DIR is writable by others" ;;
        esac
        if [ -z "$STATE_ERR" ] && { [ -e "$f" ] || [ -L "$f" ]; }; then
            [ -f "$f" ] && [ ! -L "$f" ] && [ -O "$f" ] || STATE_ERR="$f is not a plain file of ours"
        fi
    fi
    [ -z "$STATE_ERR" ]
}

state_has() { # type scope
    local line
    [ -f "$STATE_DIR/state.tsv" ] || return 1
    while IFS= read -r line; do
        case "$line" in "$1$TAB$2$TAB"*) return 0 ;; esac
    done < "$STATE_DIR/state.tsv"
    return 1
}

# Record an original. An existing one is never overwritten.
state_save() { # type scope value
    local f="$STATE_DIR/state.tsv"
    STATE_ERR="cannot create $STATE_DIR"
    [ -e "$STATE_DIR" ] || [ -L "$STATE_DIR" ] || (umask 077; mkdir -p "$STATE_DIR") 2>/dev/null || return 1
    secure_state || return 1
    state_has "$1" "$2" && return 0
    STATE_ERR="cannot write in $STATE_DIR"
    STATE_TMP="$(mktemp "$STATE_DIR/.tmp.XXXXXX" 2>/dev/null)" || return 1
    if [ -f "$f" ]; then cat "$f" > "$STATE_TMP" || return 1; fi
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$STATE_TMP" || return 1
    mv -f "$STATE_TMP" "$f"
}

state_drop() { # exact line
    local f="$STATE_DIR/state.tsv" line kept=0
    STATE_TMP="$(mktemp "$STATE_DIR/.tmp.XXXXXX" 2>/dev/null)" || return 1
    while IFS= read -r line || [ -n "$line" ]; do
        [ "$line" = "$1" ] && continue
        printf '%s\n' "$line" >> "$STATE_TMP" || return 1
        kept=1
    done < "$f"
    if [ $kept -eq 1 ]; then mv -f "$STATE_TMP" "$f"; else rm -f "$STATE_TMP" "$f"; fi
}

# Sets W to a readable form of a stored value.
show() { # type value
    local d4 i4 d6 i6
    W="$2"
    if [ "$1" = dns_nm ]; then
        IFS='|' read -r d4 i4 d6 i6 <<< "$2"
        words "${d4#-},${d6#-}"
    fi
    case "$1:$W" in dns_*:|dns_*:-|dns_*:Empty) W=automatic ;; esac
}

change_setting() { # label type scope wanted
    local cur now
    if ! cur="$("read_$2" "$3")" || ! valid_entry "$2" "$3" "$cur"; then
        badge FAILED "$1" "cannot read the current value in a restorable form; nothing changed"
        return 1
    fi
    if [ "$cur" = "$4" ]; then badge OPTIMAL "$1" "already set"; return 0; fi
    if ! state_save "$2" "$3" "$cur"; then
        badge FAILED "$1" "could not save the original ($STATE_ERR); nothing changed"
        return 1
    fi
    if ! "write_$2" "$3" "$4"; then
        badge FAILED "$1" "the system refused the change; use Undo to be sure the original is back"
        return 1
    fi
    now="$("read_$2" "$3")"
    if [ "$now" != "$4" ]; then
        badge FAILED "$1" "read back '$(clean "$now")' instead of '$4'"
        return 1
    fi
    CHANGED=$((CHANGED + 1))
    show "$2" "$cur"; cur="$W"
    show "$2" "$4"
    badge APPLIED "$1" "$cur -> $W"
}

has_state() { [ -d "$STATE_DIR" ] && [ -s "$STATE_DIR/state.tsv" ]; }

undo_all() {
    local f="$STATE_DIR/state.tsv" line type scope value label shown rc=0 lines
    if [ ! -e "$STATE_DIR" ] && [ ! -L "$STATE_DIR" ]; then note "No saved changes - nothing to undo."; return 0; fi
    if ! secure_state; then badge FAILED "Undo" "refusing to use saved state: $STATE_ERR"; return 1; fi
    if [ ! -s "$f" ]; then note "No saved changes - nothing to undo."; return 0; fi
    lines=()
    while IFS= read -r line || [ -n "$line" ]; do lines[${#lines[@]}]="$line"; done < "$f"
    for line in "${lines[@]}"; do
        type="${line%%"$TAB"*}" scope="${line#*"$TAB"}"
        value="${scope#*"$TAB"}" scope="${scope%%"$TAB"*}"
        if [ "$line" != "$type$TAB$scope$TAB$value" ] || ! valid_entry "$type" "$scope" "$value"; then
            badge FAILED "Undo" "invalid line left untouched in $f"
            rc=1
            continue
        fi
        label="DNS"; [ "$type" = power ] && label="Wi-Fi power saving"
        show "$type" "$value"; shown="$W"
        if case "$type" in
               dns_resolved) undo_dns_resolved "$scope" "$value" ;;
               *) "write_$type" "$scope" "$value" && [ "$("read_$type" "$scope")" = "$value" ] ;;
           esac
        then
            if state_drop "$line"; then badge APPLIED "Undo $label" "restored to $shown"
            else badge FAILED "Undo $label" "restored, but could not update $f"; rc=1; fi
        else
            badge FAILED "Undo $label" "could not put back $shown on $(clean "$scope") (kept; reconnect and try again)"
            rc=1
        fi
    done
    return $rc
}

# ------------------------------------------------------------------ measure
# "ok median p95 jitter loss%" | "noreply" | "unavailable"  (first 20 probes)
ping_stats() {
    local dl=-w
    [ "$OS" = Darwin ] && dl=-t
    ping -c 20 -i 0.2 "$dl" 8 "$1" 2>/dev/null </dev/null | awk '
        function ms(x) { return x < 10 ? sprintf("%.1f", x) : sprintf("%.0f", x) }
        /time=/ && !/DUP/ {
            if (match($0, /icmp_seq=[0-9]+/) && substr($0, RSTART + 9, RLENGTH - 9) + 0 > 20) next
            t = $0; sub(/.*time=/, "", t); v[++n] = t + 0
            if (n > 1) { d = v[n] - v[n-1]; jit += d < 0 ? -d : d }
        }
        /packets transmitted/ { sent = $1 + 0 }
        END {
            if (sent > 20) sent = 20
            if (!sent) { print "unavailable"; exit }
            if (!n) { print "noreply"; exit }
            for (i = 2; i <= n; i++) { x = v[i]; for (j = i-1; j > 0 && v[j] > x; j--) v[j+1] = v[j]; v[j+1] = x }
            med = n % 2 ? v[(n+1)/2] : (v[n/2] + v[n/2+1]) / 2
            k = int(0.95 * n); if (k < 0.95 * n) k++
            loss = sent > n ? (sent - n) * 100 / sent : 0
            printf "ok %s %s %s %.0f\n", ms(med), ms(v[k]), ms(n > 1 ? jit / (n-1) : 0), loss
        }'
}

measure_pings() {
    if [ -n "$GW" ]; then ping_stats "$GW" > "$SCRATCH/gw" & else echo unavailable > "$SCRATCH/gw"; fi
    ping_stats 1.1.1.1 > "$SCRATCH/net" &
    wait
    read -r PING_GW < "$SCRATCH/gw"
    read -r PING_NET < "$SCRATCH/net"
}

ping_line() { # label stats slow_median_ms
    local tag med p95 jit loss word=good
    read -r tag med p95 jit loss <<< "$2"
    case "$tag" in
        noreply) printf '  %-9s no reply\n' "$1"; return ;;
        ok) ;;
        *) printf '  %-9s unavailable\n' "$1"; return ;;
    esac
    [ "${med%.*}" -gt "$3" ] && word=slow
    [ "$loss" != 0 ] && word=lossy
    printf '  %-9s %4s ms  (p95 %s, jitter %s)  %s%% loss  %s\n' "$1" "$med" "$p95" "$jit" "$loss" "$word"
}

# Is this ping result worth a finding?
ping_bad() {
    local tag med p95 jit loss
    read -r tag med p95 jit loss <<< "$1"
    [ "$tag" = noreply ] && return 0
    [ "$tag" = ok ] || return 1
    [ "$loss" != 0 ] || [ "${med%.*}" -gt "$2" ]
}

# A change counts only if it beats max(2 ms, 20% of before, jitter before).
verdict() { # before after jitter
    awk -v a="$1" -v b="$2" -v j="$3" 'BEGIN {
        d = b - a; t = 2; if (a * 0.2 > t) t = a * 0.2; if (j + 0 > t) t = j
        if (d > t) print "worse"; else if (-d > t) print "better"; else print "no measurable change" }'
}

compare_ping() { # label before after
    local t1 m1 p1 j1 t2 m2
    read -r t1 m1 p1 j1 _ <<< "$2"
    read -r t2 m2 _ <<< "$3"
    if [ "$t1" = ok ] && [ "$t2" = ok ]; then
        printf '  %-9s %s -> %s ms   %s\n' "$1" "$m1" "$m2" "$(verdict "$m1" "$m2" "$j1")"
    else
        printf '  %-9s %s -> %s\n' "$1" "${t1/#noreply/no reply}" "${t2/#noreply/no reply}"
    fi
}

# Sets RF (header text), RF_BAND, RF_CH, RF_SIG (dBm).
rf_info() {
    local out="" ssid=""
    RF="" RF_BAND="" RF_CH="" RF_SIG=""
    [ -n "$WIFI_DEV" ] || { RF="no Wi-Fi adapter found"; return; }
    if [ "$OS" = Linux ]; then
        out="$(iw dev "$WIFI_DEV" link 2>/dev/null </dev/null | awk '
            /Not connected/ { print "none"; off = 1 }
            /SSID:/ { s = $0; sub(/^[ \t]*SSID: /, "", s) }
            /freq:/ { f = int($2) }
            /signal:/ { g = int($2) }
            END {
                if (off || (s == "" && !f)) exit
                if (f) {
                    if (f < 2500) { b = "2.4"; c = f == 2484 ? 14 : (f - 2407) / 5 }
                    else if (f < 5925) { b = "5"; c = (f - 5000) / 5 }
                    else { b = "6"; c = (f - 5950) / 5 }
                }
                printf "%s|%s|%s|%s\n", b, c, g, s
            }')"
    else
        if is_root; then
            out="$(wdutil info 2>/dev/null </dev/null | awk '
                function val() { v = $0; sub(/^[^:]*: */, "", v); return v }
                /^[A-Z][A-Z ]*$/ { sec = $0 }
                sec != "" && sec != "WIFI" { next }
                /^ +SSID +:/ { s = val() }
                /^ +RSSI +:/ { g = int(val()) }
                /^ +Channel +:/ {
                    c = val()
                    if (c ~ /^[256]g/) { b = substr(c, 1, 1); c = int(substr(c, 3)) }
                    else { b = c ~ /6 ?GHz/ ? 6 : c ~ /5 ?GHz/ ? 5 : c ~ /2(\.4)? ?GHz/ ? 2 : int(c) > 14 ? 5 : 2; c = int(c) }
                    if (b == 2) b = "2.4"
                }
                END { if (c) printf "%s|%s|%s|%s\n", b, c, g, s }')"
        fi
        if [ -z "$out" ]; then
            out="$(system_profiler SPAirPortDataType 2>/dev/null </dev/null | awk '
                /Current Network Information:/ { on = 1; getline; s = $0; sub(/^ +/, "", s); sub(/:$/, "", s); next }
                /Other Local Wi-Fi Networks:/ { on = 0 }
                on && /Channel:/ { c = $2; b = /6 ?GHz/ ? "6" : /5 ?GHz/ ? "5" : /2(\.4)? ?GHz/ ? "2.4" : int(c) > 14 ? "5" : "2.4"; c = int(c) }
                on && /Signal \/ Noise:/ { g = int($4) }
                END { if (c) printf "%s|%s|%s|%s\n", b, c, g, s }')"
        fi
    fi
    case "$out" in
        none) RF="not connected" ;;
        *"|"*)
            IFS='|' read -r RF_BAND RF_CH RF_SIG ssid <<< "$out"
            RF="$(clean "$ssid")"
            [ -n "$RF_BAND" ] && RF="$RF · $RF_BAND GHz · ch $RF_CH"
            [ -n "$RF_SIG" ] && [ "$RF_SIG" != 0 ] && RF="$RF · $RF_SIG dBm" ;;
        *) RF="link details unavailable" ;;
    esac
}

# ------------------------------------------------------------------ DNS
resolved_active() {
    command -v resolvectl >/dev/null 2>&1 &&
        [ "$(systemctl is-active systemd-resolved 2>/dev/null </dev/null)" = active ]
}
nm_manages() {
    command -v nmcli >/dev/null 2>&1 || return 1
    case "$(nmcli -g GENERAL.STATE device show "$1" 2>/dev/null </dev/null)" in
        *externally*) return 1 ;;
        100*) return 0 ;;
    esac
    return 1
}

# The upstream server in use (not a local caching stub where avoidable).
current_dns_server() {
    local s="" out
    if [ "$OS" = Darwin ]; then
        s="$(scutil --dns 2>/dev/null </dev/null | awk '/nameserver\[0\]/ { print $3; exit }')"
    else
        if [ -n "$WIFI_DEV" ] && resolved_active; then
            out="$(read_dns_resolved "$WIFI_DEV")" && s="${out%% *}"
        fi
        if ! is_ip "$s" && [ -n "$WIFI_DEV" ] && command -v nmcli >/dev/null 2>&1; then
            words "$(nmcli -g IP4.DNS device show "$WIFI_DEV" 2>/dev/null </dev/null)"
            s="${W%% *}"
        fi
        if ! is_ip "$s" && [ -r "$RESOLV_CONF" ]; then
            s="$(awk '$1 == "nameserver" { print $2; exit }' "$RESOLV_CONF")"
        fi
    fi
    is_ip "$s" && printf '%s' "$s"
}

dig_ms() { # server name
    local out t
    out="$(dig "@$1" "$2" +tries=1 +time=2 2>/dev/null </dev/null)"
    case "$out" in *"status: NOERROR"*"Query time: "*) ;; *) echo fail; return ;; esac
    t="${out#*Query time: }"; t="${t%% *}"
    case "$t" in ""|*[!0-9]*) echo fail ;; *) echo "$t" ;; esac
}

# "median failures" from a file of times; median "-" when nothing answered
dns_summary() {
    awk '$1 == "fail" { f++; next }
         { x = $1 + 0; for (j = ++n - 1; j > 0 && v[j] > x; j--) v[j+1] = v[j]; v[j+1] = x }
         END { m = !n ? "-" : n % 2 ? v[(n+1)/2] : int((v[n/2] + v[n/2+1]) / 2 + 0.5); print m, f + 0 }' "$1"
}

# Sets DNS_CUR/_FAIL, DNS_CF/_FAIL, DNS_G/_FAIL, DNS_OFFER and DNS_NOTE.
dns_check() {
    local cur name i=0 k n srv
    DNS_OFFER="" DNS_NOTE="" DNS_BLOCK="" DNS_CUR=- DNS_CF=- DNS_G=- DNS_CUR_FAIL=0 DNS_CF_FAIL=0 DNS_G_FAIL=0
    if ! command -v dig >/dev/null 2>&1; then DNS_NOTE="DNS timing unavailable (dig is not installed)"; return; fi
    cur="$(current_dns_server)"
    srv=("$cur" 1.1.1.1 8.8.8.8)
    for k in 0 1 2; do : > "$SCRATCH/dns$k"; done
    for name in $DNS_NAMES; do
        for k in 0 1 2; do
            n=$(( (i + k) % 3 ))   # rotate so no resolver always goes first
            [ -n "${srv[$n]}" ] && dig_ms "${srv[$n]}" "$name" >> "$SCRATCH/dns$n"
        done
        i=$((i + 1))
    done
    [ -n "$cur" ] && read -r DNS_CUR DNS_CUR_FAIL <<< "$(dns_summary "$SCRATCH/dns0")"
    read -r DNS_CF DNS_CF_FAIL <<< "$(dns_summary "$SCRATCH/dns1")"
    read -r DNS_G DNS_G_FAIL <<< "$(dns_summary "$SCRATCH/dns2")"
    # fewer failures first, then the lower median
    DNS_OFFER="$(awk -v cur="$DNS_CUR" -v curf="$DNS_CUR_FAIL" -v a="$DNS_CF" -v af="$DNS_CF_FAIL" \
        -v b="$DNS_G" -v bf="$DNS_G_FAIL" 'BEGIN {
            if (cur == "-") exit
            if (a != "-") { name = "cloudflare"; m = a; f = af + 0 }
            if (b != "-" && (name == "" || bf + 0 < f || (bf + 0 == f && b + 0 < m + 0))) { name = "google"; m = b; f = bf + 0 }
            if (name != "" && m <= 0.7 * cur && cur - m >= 20 && f <= curf + 0) print name }')"
    [ -n "$DNS_OFFER" ] || return 0
    if ! dns_guard; then DNS_NOTE="DNS left alone: $DNS_BLOCK"; DNS_OFFER=""
    elif ! dns_target; then DNS_NOTE="DNS switching is not supported here (Linux needs NetworkManager or systemd-resolved)"; DNS_OFFER=""
    fi
}

vpn_active() {
    local f i
    if [ "$OS" = Darwin ]; then
        case "$(route -n get default 2>/dev/null </dev/null)" in
            *"interface: utun"*|*"interface: tun"*|*"interface: tap"*|*"interface: wg"*|*"interface: ppp"*) return 0 ;;
        esac
        case "$(scutil --nc list 2>/dev/null </dev/null)" in *"(Connected)"*) return 0 ;; esac
        return 1
    fi
    # all tables: wg-quick and Tailscale keep their default route outside "main"
    while read -r -a f; do
        case "${f[0]}" in default|0.0.0.0/1) ;; *) continue ;; esac
        for ((i = 1; i < ${#f[@]} - 1; i++)); do
            [ "${f[$i]}" = dev ] || continue
            case "${f[$((i + 1))]}" in utun*|tun*|tap*|wg*|ppp*|tailscale*|nordlynx*) return 0 ;; esac
        done
    done <<< "$(ip route show table all 2>/dev/null </dev/null)"
    command -v nmcli >/dev/null 2>&1 || return 1
    case $'\n'"$(nmcli -t -f TYPE connection show --active 2>/dev/null </dev/null)"$'\n' in
        *$'\n'vpn$'\n'*|*$'\n'wireguard$'\n'*) return 0 ;;
    esac
    return 1
}

# Prints the first search domain that looks like a work or private network.
internal_domain() {
    local text="" line d
    if [ "$OS" = Darwin ]; then
        while read -r line; do
            case "$line" in "search domain["*) text="$text ${line##* }" ;; esac
        done <<< "$(scutil --dns 2>/dev/null </dev/null)"
    else
        if [ -r "$RESOLV_CONF" ]; then
            while read -r d line; do
                case "$d" in search|domain) text="$text $line" ;; esac
            done < "$RESOLV_CONF"
        fi
        if [ -n "$WIFI_DEV" ]; then
            resolved_active && text="$text $(resolvectl domain "$WIFI_DEV" 2>/dev/null </dev/null)"
            command -v nmcli >/dev/null 2>&1 && text="$text $(nmcli -g IP4.DOMAIN device show "$WIFI_DEV" 2>/dev/null </dev/null)"
        fi
    fi
    words "${text//\~/ }"
    local list
    read -r -a list <<< "$W"
    for d in ${list[@]+"${list[@]}"}; do
        case ".$d." in
            *.[Cc][Oo][Rr][Pp].*|*.[Ii][Nn][Tt][Ee][Rr][Nn][Aa][Ll].*|*.[Ii][Nn][Tt][Rr][Aa][Nn][Ee][Tt].*|\
            *.[Ll][Oo][Cc][Aa][Ll].*|*.[Aa][Dd].*) printf '%s' "$d"; return ;;
        esac
    done
}

dns_guard() {
    local d
    DNS_BLOCK=""
    if vpn_active; then DNS_BLOCK="a VPN is active"; return 1; fi
    d="$(internal_domain)"
    if [ -n "$d" ]; then DNS_BLOCK="this looks like a work or private network ($(clean "$d"))"; return 1; fi
    case "$(curl -s --max-time 5 http://captive.apple.com/hotspot-detect.html 2>/dev/null </dev/null)" in
        *Success*) return 0 ;;
    esac
    DNS_BLOCK="login page (captive portal), no internet, or curl missing"
    return 1
}

# Sets DNS_TYPE and DNS_SCOPE to the thing that owns this Wi-Fi's DNS.
dns_target() {
    DNS_TYPE="" DNS_SCOPE=""
    if [ "$OS" = Darwin ]; then
        DNS_TYPE=dns_mac DNS_SCOPE="$WIFI_SERVICE"
    elif [ -n "$WIFI_DEV" ] && nm_manages "$WIFI_DEV"; then
        DNS_TYPE=dns_nm DNS_SCOPE="$(nm_uuid_of "$WIFI_DEV")"
    elif [ -n "$WIFI_DEV" ] && resolved_active; then
        DNS_TYPE=dns_resolved DNS_SCOPE="$WIFI_DEV"
    fi
    [ -n "$DNS_SCOPE" ]
}

apply_dns() { # cloudflare|google
    local list label=Cloudflare wanted d4 i4 d6 i6 cur
    list="$CF_DNS"
    [ "$1" = google ] && list="$GOOGLE_DNS" label=Google
    if ! dns_guard; then badge BYPASS "DNS" "left alone: $DNS_BLOCK"; return 1; fi
    if ! dns_target; then badge BYPASS "DNS" "switching not supported here; nothing changed"; return 1; fi
    wanted="$list"
    if [ "$DNS_TYPE" = dns_nm ]; then
        read -r d4 i4 d6 i6 <<< "$list"   # two IPv4 then two IPv6
        wanted="$d4,$i4|yes|$d6,$i6|yes"
        case "$(nm_get "$DNS_SCOPE" ipv6.method)" in
            disabled|ignore)
                cur="$(read_dns_nm "$DNS_SCOPE")"
                IFS='|' read -r cur cur d6 i6 <<< "$cur"
                wanted="$d4,$i4|yes|$d6|$i6" ;;
        esac
    fi
    change_setting "DNS -> $label" "$DNS_TYPE" "$DNS_SCOPE" "$wanted" || return 1
    case "$DNS_TYPE" in
        dns_mac) note "This applies to every Wi-Fi network until you undo it." ;;
        dns_nm) note "Saved in this Wi-Fi network's profile until you undo it." ;;
        dns_resolved) note "Runtime only: may reset on reconnect or reboot." ;;
    esac
}

# ------------------------------------------------------------------ diagnose
diagnose() {
    local offer_name
    printf '%bMeasuring router, internet and DNS (about 15 seconds)...%b\n' "$C_GRAY" "$C_RESET"
    get_default_gateway
    rf_info
    measure_pings
    dns_check
    PS_STATE=""
    if [ "$OS" = Linux ] && [ -n "$WIFI_DEV" ]; then
        if command -v iw >/dev/null 2>&1; then PS_STATE="$(read_power "$WIFI_DEV")" || PS_STATE=unreadable
        else PS_STATE=noiw; fi
    fi

    printf '\n %bTURBO-WIFI%b      %s\n' "$C_WHITE" "$C_RESET" "$RF"
    ping_line Router "$PING_GW" 20
    ping_line Internet "$PING_NET" 80
    if [ -z "$DNS_NOTE" ] || [ "$DNS_CUR$DNS_CF$DNS_G" != --- ]; then
        local c f g
        dns_ms "$DNS_CUR"; c="$W"
        dns_ms "$DNS_CF"; f="$W"
        dns_ms "$DNS_G"; g="$W"
        printf '  %-9s %s   Cloudflare %s   Google %s%s\n' DNS "$c" "$f" "$g" "${DNS_OFFER:+   slow}"
    fi

    printf ' %bFINDINGS%b\n' "$C_WHITE" "$C_RESET"
    local n=0
    case "$PS_STATE" in
        on) finding "[!]" "Wi-Fi power saving is on -> press [A] or run --apply (may reset on reconnect or reboot)"; n=1 ;;
        noiw) note "Wi-Fi power saving: unavailable (iw is not installed)" ;;
        unreadable) note "Wi-Fi power saving: unavailable" ;;
    esac
    if [ -n "$DNS_OFFER" ]; then
        offer_name=Cloudflare; [ "$DNS_OFFER" = google ] && offer_name=Google
        finding "[!]" "DNS is slower than $offer_name -> press [D] in the menu (loses ad-blocking or filtering, if yours has it)"
        n=1
    fi
    [ -n "$DNS_NOTE" ] && note "$DNS_NOTE"
    if ping_bad "$PING_GW" 20; then
        finding "[!]" "Weak or busy link to the router -> move closer, or change the router's channel or band"; n=1
    elif ping_bad "$PING_NET" 80; then
        finding "[!]" "The delay is beyond your router (ISP or line); nothing on this computer fixes that"; n=1
    fi
    if [ -n "$GW_DEV" ] && [ -n "$WIFI_DEV" ] && [ "$GW_DEV" != "$WIFI_DEV" ]; then
        finding "[!]" "Traffic currently goes through $(clean "$GW_DEV"), not Wi-Fi"; n=1
    fi
    if [ "$RF_BAND" = 2.4 ]; then finding "[!]" "On 2.4 GHz -> join your router's 5 GHz network if it has one"; n=1; fi
    case "$RF_SIG" in
        -[7-9][0-9]|-1[0-9][0-9]) finding "[!]" "Weak signal ($RF_SIG dBm) -> move closer to the router"; n=1 ;;
    esac
    if [ "$OS" = Darwin ] && [ -n "$RF_CH" ] && [ "$RF_CH" != 44 ] && [ "$RF_CH" != 149 ]; then
        note "AirDrop/AWDL hops to channel 44 or 149; setting your router to one of those avoids lag spikes"
    fi
    [ $n -eq 0 ] && badge OPTIMAL "Findings" "nothing to change on this computer"
    return 0
}
dns_ms() { if [ "$1" = - ]; then W="no reply"; else W="$1 ms"; fi; }

# ------------------------------------------------------------------ actions
# The only setting --apply changes: Linux Wi-Fi power saving.
apply_recommended() {
    if [ "$OS" = Darwin ]; then
        note "Nothing to change: on macOS TurboWiFi only changes DNS, and --apply never does (use [D] in the menu)."
    elif [ -z "$WIFI_DEV" ]; then
        badge BYPASS "Wi-Fi power saving" "no Wi-Fi adapter found"
    elif ! command -v iw >/dev/null 2>&1; then
        badge BYPASS "Wi-Fi power saving" "unavailable (iw is not installed)"
    else
        change_setting "Wi-Fi power saving" power "$WIFI_DEV" off || return 1
        note "Power saving may reset on reconnect or reboot."
    fi
}

do_apply() {
    local gw="$PING_GW" net="$PING_NET" rc=0
    CHANGED=0
    apply_recommended || rc=1
    if [ $CHANGED -gt 0 ]; then
        PS_STATE=off
        sleep 3
        measure_pings
        compare_ping Router "$gw" "$PING_GW"
        compare_ping Internet "$net" "$PING_NET"
    fi
    return $rc
}

do_dns() {
    local gw="$PING_GW" net="$PING_NET" dns="$DNS_CUR"
    CHANGED=0
    apply_dns "$DNS_OFFER" || return 1
    [ $CHANGED -gt 0 ] || return 0
    sleep 3
    measure_pings
    dns_check
    DNS_OFFER=""
    compare_ping Router "$gw" "$PING_GW"
    compare_ping Internet "$net" "$PING_NET"
    if [ "$dns" != - ] && [ "$DNS_CUR" != - ]; then
        printf '  %-9s %s -> %s ms   %s\n' DNS "$dns" "$DNS_CUR" "$(verdict "$dns" "$DNS_CUR" 0)"
    else
        local before
        dns_ms "$dns"; before="$W"
        dns_ms "$DNS_CUR"
        printf '  %-9s %s -> %s\n' DNS "$before" "$W"
    fi
}

load_test() {
    local idle loaded rc t1 m1 p1 t2 m2 p2
    confirm "Load test downloads about 50 MB. Continue?" || { note "Load test skipped."; return 0; }
    printf '  Measuring idle, then during the download...\n'
    idle="$(ping_stats 1.1.1.1)"
    curl -fsS -o /dev/null --max-time 20 'https://speed.cloudflare.com/__down?bytes=50000000' </dev/null >/dev/null 2>&1 &
    LOAD_PID=$!
    loaded="$(ping_stats 1.1.1.1)"
    wait $LOAD_PID; rc=$?
    LOAD_PID=""
    # 28 = hit --max-time, which still loaded the line
    if [ $rc -ne 0 ] && [ $rc -ne 28 ]; then badge FAILED "Load test" "download failed, no result"; return 1; fi
    read -r t1 m1 p1 _ <<< "$idle"
    read -r t2 m2 p2 _ <<< "$loaded"
    if [ "$t1" != ok ] || [ "$t2" != ok ]; then
        badge BYPASS "Load test" "ping got no reply, no result"
        return 0
    fi
    printf '  idle   %s ms (p95 %s)\n  loaded %s ms (p95 %s)\n' "$m1" "$p1" "$m2" "$p2"
    if awk -v a="$m1" -v b="$m2" 'BEGIN { exit !(b - a > 30) }'; then
        finding "[!]" "Latency rises a lot under load -> enable SQM / Smart Queue on your router"
    else
        badge OPTIMAL "Load test" "latency holds up under load"
    fi
}

# ------------------------------------------------------------------ v1 leftovers
# The v1 file sits in a world-writable directory: read as text, never executed.
has_legacy() { [ -e "$LEGACY_FILE" ] || [ -L "$LEGACY_FILE" ]; }

legacy_saved_dns() {
    local line v=""
    if [ -f "$LEGACY_FILE" ] && [ ! -L "$LEGACY_FILE" ] && [ "$(owner_uid "$LEGACY_FILE")" = 0 ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            case "$line" in 'ORIG_DNS="'*'"') v="${line#ORIG_DNS=\"}"; v="${v%\"}" ;; esac
        done < "$LEGACY_FILE"
    fi
    words "$v"
    if is_ip_list "$W" && [ "$W" != "$V1_DNS" ]; then printf '%s' "$W"; else printf 'Empty'; fi
}

# How v1's DNS can be read here: mac, resolved, nm or none.
legacy_backend() {
    if [ "$OS" = Darwin ]; then echo mac
    elif resolved_active; then echo resolved
    elif command -v nmcli >/dev/null 2>&1; then echo nm
    else echo none; fi
}
legacy_dns_now() { # backend
    case "$1" in
        mac) [ -n "$WIFI_SERVICE" ] && read_dns_mac "$WIFI_SERVICE" ;;
        resolved) [ -n "$WIFI_DEV" ] && read_dns_resolved "$WIFI_DEV" ;;
        nm) [ -n "$WIFI_DEV" ] || return 1
            words "$(nmcli -g IP4.DNS device show "$WIFI_DEV" 2>/dev/null </dev/null)"
            printf '%s' "$W" ;;
        none) printf -- '-' ;;
    esac
}

legacy_cleanup() {
    local how now target change=0 ok=1
    how="$(legacy_backend)"
    if ! now="$(legacy_dns_now "$how")"; then
        badge FAILED "v1 cleanup" "cannot read the Wi-Fi DNS settings; connect Wi-Fi and try again"
        return 1
    fi
    target="$(legacy_saved_dns)"
    printf '\n  Remove old TurboWiFi (v1) settings:\n'
    if [ "$now" = "$V1_DNS" ]; then
        change=1
        case "$how" in
            nm) printf '  - DNS: %s -> your network profile settings\n' "$now" ;;
            *) printf '  - DNS: %s -> %s\n' "$now" "${target/#Empty/automatic}" ;;
        esac
    else
        printf '  - DNS is not the v1 list: left alone\n'
    fi
    printf '  - delete %s\n' "$LEGACY_FILE"
    confirm "Proceed?" || { note "Nothing changed."; return 0; }
    if [ $change -eq 1 ]; then
        case "$how" in
            mac) write_dns_mac "$WIFI_SERVICE" "$target" && [ "$(read_dns_mac "$WIFI_SERVICE")" = "$target" ] || ok=0 ;;
            resolved)
                # Under NetworkManager, revert would also drop its DHCP DNS; reapply puts that back.
                if command -v nmcli >/dev/null 2>&1 && nm_manages "$WIFI_DEV"; then
                    nmcli device reapply "$WIFI_DEV" </dev/null >/dev/null 2>&1 || ok=0
                elif [ "$target" = Empty ]; then resolvectl revert "$WIFI_DEV" </dev/null >/dev/null 2>&1 || ok=0
                else write_dns_resolved "$WIFI_DEV" "$target" || ok=0; fi ;;
            nm) nmcli device reapply "$WIFI_DEV" </dev/null >/dev/null 2>&1 || ok=0 ;;
        esac
        [ $ok -eq 1 ] && { now="$(legacy_dns_now "$how")" && [ "$now" != "$V1_DNS" ] || ok=0; }
        if [ $ok -ne 1 ]; then badge FAILED "v1 cleanup" "DNS was not restored; old file kept"; return 1; fi
        badge APPLIED "v1 DNS" "restored"
    fi
    rm -f "$LEGACY_FILE" 2>/dev/null
    if has_legacy; then badge FAILED "v1 cleanup" "could not delete $LEGACY_FILE"; return 1; fi
    badge APPLIED "v1 cleanup" "old file removed"
    note "v1's kernel network settings are not saved across restarts: reboot to finish."
    [ "$OS" = Darwin ] &&
        note "v1 may also have turned on 'womp' and 'networkoversleep'; the originals are unknown (see: pmset -g)."
    return 0
}

# ------------------------------------------------------------------ menu
# Keys come from fd 3 (the terminal), never from stdin.
read_key() {
    local more=""
    KEY=""
    IFS= read -r -s -n 1 KEY <&3 || return 1
    # arrows and friends start with Esc; old bash cannot wait a fraction of a second
    if [ "$KEY" = $'\033' ] && [ "${BASH_VERSINFO[0]}" -ge 4 ] &&
        IFS= read -r -s -n 1 -t 0.05 more <&3; then
        KEY=""
        if [ "$more" = "[" ] || [ "$more" = O ]; then
            while IFS= read -r -s -n 1 -t 0.05 more <&3; do
                case "$more" in [A-Za-z~]) break ;; esac
            done
        fi
    fi
    return 0
}
confirm() {
    printf '  %s [y/N] ' "$1"
    read_key
    printf '%s\n' "$KEY"
    [ "$KEY" = y ] || [ "$KEY" = Y ]
}

menu_bar() {
    printf '\n%b ' "$C_YELLOW"
    [ "$PS_STATE" = on ] && printf '[A] Apply 1 change  '
    [ -n "$DNS_OFFER" ] && printf '[D] Switch DNS  '
    command -v curl >/dev/null 2>&1 && printf '[T] Load test  '
    has_state && printf '[U] Undo  '
    has_legacy && printf '[L] Remove old TurboWiFi settings  '
    printf '[Esc] Exit%b\n' "$C_RESET"
}

menu() {
    local rc=0
    exec 3< "$TTY_DEV" || return 1
    diagnose
    menu_bar
    while read_key; do
        case "$KEY" in
            a|A) [ "$PS_STATE" = on ] || continue; do_apply || rc=1 ;;
            d|D) [ -n "$DNS_OFFER" ] || continue; do_dns || rc=1 ;;
            t|T) command -v curl >/dev/null 2>&1 || continue; load_test || rc=1 ;;
            u|U) has_state || continue
                 undo_all || rc=1
                 DNS_OFFER=""
                 [ -n "$PS_STATE" ] && PS_STATE="$(read_power "$WIFI_DEV")" ;;
            l|L) has_legacy || continue; legacy_cleanup || rc=1 ;;
            q|Q|$'\033') break ;;
            *) continue ;;
        esac
        menu_bar
    done
    exec 3<&-
    return $rc
}

# ------------------------------------------------------------------ main
cleanup() {
    [ -n "$LOAD_PID" ] && kill "$LOAD_PID" 2>/dev/null
    [ -n "$SCRATCH" ] && rm -rf "$SCRATCH" 2>/dev/null
    [ -n "$STATE_TMP" ] && rm -f "$STATE_TMP" 2>/dev/null
    return 0
}

main() {
    local readonly_run=0 rc=0
    parse_args "$@" || return 2
    if [ "$ACTION" = help ]; then usage; return 0; fi

    PATH="$SYS_PATH" LC_ALL=C
    export PATH LC_ALL
    init_colors
    detect_os
    if [ "$OS" = Unknown ]; then printf 'TurboWiFi needs macOS or Linux.\n' >&2; return 1; fi
    find_self

    if [ "$ACTION" != diagnose ] && ! is_root; then
        if [ -z "$SELF" ]; then
            readonly_run=1
        elif [ "$ACTION" != menu ]; then
            sudo bash "$SELF" "$@"
            return $?
        elif have_tty; then
            printf 'Administrator rights are needed to change settings.\n'
            if sudo -v; then sudo bash "$SELF"; return $?; fi
            printf 'Continuing read-only.\n'
            readonly_run=1
        fi
    fi

    trap cleanup EXIT
    trap 'exit 130' INT TERM
    SCRATCH="$(mktemp -d /tmp/turbowifi.XXXXXX)" || { printf 'Cannot create a temporary directory.\n' >&2; return 1; }
    get_active_wifi

    if [ $readonly_run -eq 0 ]; then
        case "$ACTION" in
            undo) undo_all; return $? ;;
            apply)
                diagnose
                do_apply; return $? ;;
            menu)
                if is_root && have_tty; then menu; return $?; fi ;;
        esac
    fi

    diagnose
    if [ $readonly_run -eq 1 ] && [ -z "$SELF" ]; then
        local args=""
        [ "$ACTION" = menu ] || args=" -s -- --$ACTION"
        printf '\nRead-only run: nothing was changed. To make changes:\n  curl -fsSL %s | sudo bash%s\n' "$RAW_URL" "$args"
        [ "$ACTION" = menu ] || rc=1
    elif [ "$ACTION" = menu ]; then
        printf '\nNothing was changed (changes need an interactive terminal and root).\n'
    fi
    return $rc
}

# Runs for `bash file` and `curl ... | sudo bash`, not when sourced. When piped,
# stdin is closed off so no child can swallow the script; keys come from the
# terminal. A saved file keeps its stdin, which sudo wants to be the terminal.
if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
    [ -n "${BASH_SOURCE[0]:-}" ] || exec </dev/null
    main "$@"; exit $?
fi
