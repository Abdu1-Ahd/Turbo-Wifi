#!/usr/bin/env bash
# Tests for TurboWiFi.command. Every system tool is a shell-function fake backed
# by files in a temp dir, and PATH is an empty directory, so an unmocked tool
# fails instead of touching the machine. Runs on Linux, macOS and Git Bash.
# shellcheck disable=SC2034  # the sourced script reads many variables set here

ROOT="$(cd "$(dirname "$0")/.." && pwd -P)"
SCRIPT="$ROOT/TurboWiFi.command"
T="$(mktemp -d)" || exit 1
SB="$T" F="$T/fake"   # each test group gets its own sandbox, so groups run in parallel
PASS=0 FAIL=0 SKIP=0

# The only real utilities the script may use, reached by absolute path.
for u in awk sed tr cat mktemp mv rm chmod mkdir stat dirname basename ln sleep; do
    p="$(command -v "$u")" && eval "real_$u() { '$p' \"\$@\"; }"
done
for u in awk sed tr cat mktemp mv rm chmod mkdir stat dirname basename ln; do
    eval "$u() { real_$u \"\$@\"; }"
done
sleep() { :; }

trap 'PATH=/usr/bin:/bin; real_rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$F"
PATH="$T/bin"

pass() { PASS=$((PASS + 1)); }
fail() { FAIL=$((FAIL + 1)); printf 'FAIL: %s\n' "$1"; [ -n "${out:-}" ] && printf '%s\n' "$out" | sed 's/^/    | /'; }
check() { local d="$1"; shift; if "$@"; then pass; else fail "$d"; fi; }
skip() { SKIP=$((SKIP + 1)); printf 'SKIP: %s\n' "$1"; }
has() { case "$out" in *"$1"*) return 0 ;; *) return 1 ;; esac; }
hasnt() { ! has "$1"; }
no_file() { [ ! -e "$1" ] && [ ! -L "$1" ]; }
run() { out="$("$@" 2>&1)"; rc=$?; }

# ---------------------------------------------------------------- fakes
put() { printf '%s\n' "$2" > "$F/$1"; }
g() { G=""; [ -f "$F/$1" ] && IFS= read -r G < "$F/$1"; }   # read into G, no fork
get() { g "$1"; printf '%s' "$G"; }
log() { printf '%s\n' "$*" >> "$F/log"; }
logged() { local l; [ -f "$F/log" ] || return 1; while IFS= read -r l; do case "$l" in *"$1"*) return 0 ;; esac; done < "$F/log"; return 1; }
not_logged() { ! logged "$1"; }

uname() { g uname; echo "$G"; }
networksetup() {
    local svc v
    case "$1" in
        -listallhardwareports)
            printf 'Hardware Port: USB LAN\nDevice: en10\nEthernet Address: aa\n\nHardware Port: Wi-Fi\nDevice: en1\nEthernet Address: bb\n' ;;
        -listnetworkserviceorder)
            printf 'An asterisk (*) denotes that a network service is disabled.\n(1) USB LAN\n(Hardware Port: USB LAN, Device: en10)\n\n'
            printf '(*) Old Wi-Fi\n(Hardware Port: Wi-Fi, Device: en1)\n\n(2) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en1)\n' ;;
        -getdnsservers)
            [ -f "$F/macdns.$2" ] || { echo "** Error: The parameter was not valid."; return 4; }
            g "macdns.$2"; v="$G"
            if [ "$v" = Empty ]; then echo "There aren't any DNS Servers set on $2."; else printf '%s\n' $v; fi ;;
        -setdnsservers)
            svc="$2"; shift 2; log "setdns $svc $*"
            [ -e "$F/fail_write" ] || put "macdns.$svc" "$*" ;;
    esac
}
iw() {
    case "$1 $3" in
        "dev get") [ -f "$F/ps.$2" ] || return 1; g "ps.$2"; echo "Power save: $G" ;;
        "dev set") log "iw $*"; [ -e "$F/fail_write" ] && return 1; put "ps.$2" "$5" ;;
        "dev link") g ssid; local ssid="$G" freq; g freq; freq="$G"
            printf 'Connected to aa:bb:cc:dd:ee:ff (on %s)\n\tSSID: %s\n\tfreq: %s\n\tsignal: -55 dBm\n\ttx bitrate: 866.7 MBit/s\n' "$2" "$ssid" "$freq" ;;
    esac
}
nmcli() {
    local u
    case "$*" in
        "-g GENERAL.STATE device show "*) echo "100 (connected)" ;;
        "-t -f UUID,DEVICE connection show --active") g nm_active; echo "$G:wlan0" ;;
        "-t -f TYPE connection show --active") echo 802-11-wireless ;;
        "-g IP4.DNS device show "*) get ip4dns; echo ;;
        "-g IP4.DOMAIN device show "*) get domain; echo ;;
        "-e no -g "*" connection show uuid "*) [ -f "$F/nm.$8.$4" ] || return 10; g "nm.$8.$4"; echo "$G" ;;
        "connection modify uuid "*)
            u="$4"; shift 4; log "modify $u $*"
            [ -e "$F/fail_write" ] && return 1
            while [ $# -ge 2 ]; do put "nm.$u.$1" "$2"; shift 2; done ;;
        "device reapply "*) log "reapply $3"; [ ! -e "$F/fail_reapply" ] ;;
        *) log "unexpected nmcli $*"; return 2 ;;
    esac
}
resolvectl() {
    case "$1" in
        dns)
            if [ $# -eq 2 ]; then
                if [ -f "$F/runtime" ]; then g runtime; else g dhcp; fi; echo "Link 3 ($2): $G"
            else
                shift 2; log "resolvectl dns $*"; [ -e "$F/fail_write" ] || put runtime "$*"
            fi ;;
        revert) log "revert $2"; [ -e "$F/fail_write" ] || rm -f "$F/runtime" ;;
        domain) g domain; echo "Link 3 ($2): $G" ;;
    esac
}
systemctl() { get resolved; echo; }
ip() { get routes; echo; }
route() { g mac_if; printf '   route to: default\n    gateway: 192.168.1.1\n  interface: %s\n' "$G"; }
scutil() {
    case "$1" in
        --dns) g domain; printf 'resolver #1\n  search domain[0] : %s\n  nameserver[0] : 192.168.1.1\nresolver #2\n  domain   : local\n' "$G" ;;
        --nc) get nc; echo ;;
    esac
}
ping() {
    local i
    log "ping $*"
    if [ -e "$F/ping_lost" ]; then
        printf '20 packets transmitted, 0 received, 100%% packet loss\n'; return 1
    fi
    # seq 1..20, times 1..20 ms, seq 3 lost; with $F/bloat, slow while downloading
    if [ -e "$F/bloat" ] && [ -e "$F/idle_done" ]; then
        echo "64 bytes from x: icmp_seq=1 ttl=57 time=400 ms"; echo '1 packets transmitted, 1 received'; return 0
    fi
    for i in 1 2 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        echo "64 bytes from x: icmp_seq=$i ttl=57 time=$i.0 ms"
    done
    printf '20 packets transmitted, 19 received, 5%% packet loss\n'
}
dig() {
    local ms
    g "dig.${1#@}"; ms="$G"
    [ "$ms" = fail ] && { echo ';; connection timed out'; return 9; }
    printf ';; ->>HEADER<<- opcode: QUERY, status: NOERROR, id: 1\n;; Query time: %s msec\n' "${ms:-30}"
}
curl() {
    log "curl $*"
    case "$*" in
        *hotspot-detect*) get captive; echo ;;
        *__down*) : > "$F/idle_done"; [ ! -e "$F/fail_curl" ] ;;
        *) [ ! -e "$F/fail_curl" ] ;;
    esac
}
system_profiler() {
    g ssid; printf 'Wi-Fi:\n  Interfaces:\n    en1:\n      Status: Connected\n      Current Network Information:\n        %s:\n          PHY Mode: 802.11ac\n          Channel: 36 (5GHz, 80MHz)\n          Signal / Noise: -55 dBm / -92 dBm\n      Other Local Wi-Fi Networks:\n        Neighbour:\n          Channel: 1 (2GHz, 20MHz)\n' "$G"
}
wdutil() {
    g ssid; printf 'WIFI\n    SSID                 : %s\n    RSSI                 : -55 dBm\n    Channel              : 5g36/80\nAWDL\n    Channel              : 2g6\n' "$G"
}
dscacheutil() { log "flush"; }
killall() { log "killall"; }
sudo() { log "sudo $*"; }

reset() {
    rm -rf "$F" "$SB/state" "$SB/legacy" "$SB/pwned"
    mkdir -p "$F"
    put uname Linux
    put ssid HomeNet
    put freq 5220
    put ps.wlan0 on
    put ps.wlan1 on
    put routes "default via 192.168.1.1 dev wlan0 proto dhcp metric 600"
    put mac_if en1
    put "macdns.Wi-Fi" Empty
    put domain lan
    put captive "<HTML><BODY>Success</BODY></HTML>"
    put resolved inactive
    put dhcp "192.168.1.1 fe80::1"
    put ip4dns 192.168.1.1
    put dig.192.168.1.1 178
    put dig.1.1.1.1 38
    put dig.8.8.8.8 60
    put nm_active "$U1"
    nm_profile "$U1" "" no "" no
    FAKE_ROOT=1 FAKE_TTY=0 FAKE_OWNER=1000
    STATE_DIR="$SB/state"
}
nm_profile() {
    put "nm.$1.ipv4.dns" "$2"; put "nm.$1.ipv4.ignore-auto-dns" "$3"
    put "nm.$1.ipv6.dns" "$4"; put "nm.$1.ipv6.ignore-auto-dns" "$5"
    put "nm.$1.ipv6.method" auto
}
U1=11111111-2222-3333-4444-555555555555
U2=99999999-2222-3333-4444-555555555555
CF="1.1.1.1 1.0.0.1 2606:4700:4700::1111 2606:4700:4700::1001"
V1="1.1.1.1 1.0.0.1 8.8.8.8"

# Comparable dump of every setting the script could change.
snap() {
    local f v
    for f in "$F"/macdns.* "$F"/ps.* "$F"/nm.*.* "$F"/runtime; do
        [ -e "$f" ] || continue
        v=""; IFS= read -r v < "$f"
        printf '%s=%s\n' "${f##*/}" "$v"
    done
}

# Sourcing must not run anything.
# shellcheck disable=SC1090
source "$SCRIPT"
pass

SYS_PATH="$T/bin"
is_root() { [ "$FAKE_ROOT" = 1 ]; }
have_tty() { [ "$FAKE_TTY" = 1 ]; }
owner_uid() { echo "$FAKE_OWNER"; }
all_names="$DNS_NAMES"
DNS_NAMES="google.com github.com"   # fewer forks: Git Bash pays ~50 ms for each

# Set up the globals main would set, for direct function tests.
linux() { put uname Linux; OS=Linux; SCRATCH="$SB/scratch"; mkdir -p "$SCRATCH"; get_active_wifi; }
darwin() { put uname Darwin; OS=Darwin; SCRATCH="$SB/scratch"; mkdir -p "$SCRATCH"; get_active_wifi; }
keys() { printf '%b' "$1" > "$SB/keys"; exec 3< "$SB/keys"; }

group_script() {
# script-level
out=""
check "bash -n" "$BASH" -n "$SCRIPT"
run cat "$SCRIPT"
check "LF line endings" hasnt $'\r'

reset
run "$BASH" -c 'source "$1"; echo SOURCED' x "$SCRIPT"
check "sourcing does not run main" [ "$out" = SOURCED ]
out="$("$BASH" -s -- --help < "$SCRIPT" 2>&1)"; rc=$?
check "piped launch runs main" has "--diagnose"
check "piped --help exits 0" [ "$rc" = 0 ]
for bad in --bogus "--apply --undo"; do
    run "$BASH" "$SCRIPT" $bad
    check "'$bad' exits 2" [ "$rc" = 2 ]
    check "'$bad' prints usage" has "--diagnose"
    run main $bad
    check "'$bad' via main touches nothing" [ "$rc" = 2 -a ! -e "$F/log" -a ! -e "$STATE_DIR" ]
done
# adapter
reset; darwin
check "macOS device" [ "$WIFI_DEV" = en1 ]
check "macOS service: en1 is not en10, disabled skipped" [ "$WIFI_SERVICE" = Wi-Fi ]
reset; linux
check "linux wifi device" [ "$WIFI_DEV" = wlan0 ]
mkdir -p "$SB/sys/wlan1/wireless"; echo down > "$SB/sys/wlan1/operstate"
put routes "default via 10.0.0.1 dev wlan1 metric 600"; get_active_wifi
check "adapter on the default route wins" [ "$WIFI_DEV" = wlan1 ]
rm -rf "$SB/sys/wlan1" "$SB/sys/wlan0"; get_active_wifi; get_default_gateway; SCRATCH="$SB"; rf_info
check "no Wi-Fi is said plainly" [ -z "$WIFI_DEV" -a "$RF" = "no Wi-Fi adapter found" ]
mkdir -p "$SB/sys/wlan0/wireless"; echo up > "$SB/sys/wlan0/operstate"
put routes "default dev wg0 scope link"
get_default_gateway
check "interface name is never a gateway" [ -z "$GW" ]
}

group_dns() {
# value checks
for good in 1.1.1.1 2606:4700:4700::1111 "fe80::1%en0" "192.168.1.1#dns.example"; do
    check "is_ip accepts $good" is_ip "$good"
done
for bad in 999.1.1.1 wg0 "1.2.3.4;x" "\$(x)" ""; do
    out=""; is_ip "$bad" && out=accepted
    check "is_ip rejects '$bad'" [ -z "$out" ]
done
reset; linux; nm_profile "$U1" "" no "" no; put "nm.$U1.ipv6.method" ignore; before="$(snap)"
run apply_dns cloudflare
check "ipv6 ignore: IPv6 left as it was" [ "$rc" = 0 -a -z "$(get "nm.$U1.ipv6.dns")" -a "$(get "nm.$U1.ipv6.ignore-auto-dns")" = no ]
check "output is readable" has "automatic -> 1.1.1.1"
run undo_all
check "ipv6 ignore: undo identical" [ "$rc" = 0 -a "$(snap)" = "$before" ]
# DNS apply/undo
for orig in Empty "9.9.9.9 2620:fe::fe"; do
    reset; darwin
    put "macdns.Wi-Fi" "$orig"; before="$(snap)"
    run apply_dns cloudflare
    check "mac apply ($orig)" [ "$rc" = 0 -a "$(get "macdns.Wi-Fi")" = "$CF" ]
    check "mac says it applies to every network" has "every Wi-Fi network"
    WIFI_SERVICE="Something else"
    run undo_all
    check "mac undo identical ($orig)" [ "$rc" = 0 -a "$(snap)" = "$before" ]
    check "mac state removed after verified undo" no_file "$STATE_DIR/state.tsv"
done

for variant in auto manual; do
    reset; linux
    [ $variant = manual ] && nm_profile "$U1" 9.9.9.9,149.112.112.112 yes 2620:fe::fe no
    before="$(snap)"
    run apply_dns cloudflare
    check "nm apply ($variant)" [ "$rc" = 0 -a "$(get "nm.$U1.ipv4.dns")" = 1.1.1.1,1.0.0.1 -a "$(get "nm.$U1.ipv6.ignore-auto-dns")" = yes ]
    check "nm reapplied" logged "reapply wlan0"
    run apply_dns google
    check "second apply" [ "$rc" = 0 -a "$(get "nm.$U1.ipv4.dns")" = 8.8.8.8,8.8.4.4 ]
    run undo_all
    check "nm: two applies then one undo is identical ($variant)" [ "$rc" = 0 -a "$(snap)" = "$before" ]
done

reset; linux; before="$(snap)"
run apply_dns cloudflare
put nm_active "$U2"; nm_profile "$U2" "" no "" no
: > "$F/log"
run undo_all
check "nm: undo restores the saved profile after switching networks" [ "$rc" = 0 -a -z "$(get "nm.$U1.ipv4.dns")" ]
check "nm: no reapply for an inactive profile" not_logged reapply

reset; linux; : > "$F/fail_reapply"
run apply_dns cloudflare
check "reapply failure is Failed" [ "$rc" = 1 ]
check "reapply failure says so" has Failed
check "reapply failure keeps state" [ -s "$STATE_DIR/state.tsv" ]

reset; linux; rm -f "$F/nm_active"; unset_nm="$(declare -f nmcli)"; unset -f nmcli
put resolved active; before="$(snap)"
run apply_dns google
check "resolvectl apply" [ "$rc" = 0 -a "$(get runtime)" = "8.8.8.8 8.8.4.4 2001:4860:4860::8888 2001:4860:4860::8844" ]
run undo_all
check "resolvectl undo identical" [ "$rc" = 0 -a "$(snap)" = "$before" ]
check "resolvectl undo used revert" logged "revert wlan0"
put resolved inactive
run apply_dns google
check "no DNS manager: unsupported, nothing changed" [ "$rc" = 1 -a ! -e "$F/runtime" ]
eval "$unset_nm"
}

group_main() {
# power save and main flows
reset; before="$(snap)"
run main --apply
check "main --apply turns power save off" [ "$rc" = 0 -a "$(get ps.wlan0)" = off ]
check "apply says it may reset" has "may reset"
check "apply shows before and after" has "->"
check "same ping twice is no measurable change" has "no measurable change"
check "--apply never touches DNS" not_logged modify
run main --apply
check "second apply is fine" [ "$rc" = 0 ]
rm -rf "$SB/sys/wlan0"; mkdir -p "$SB/sys/wlan1/wireless"
run main --undo
check "undo restores the original adapter" [ "$rc" = 0 -a "$(get ps.wlan0)" = on -a "$(snap)" = "$before" ]
rm -rf "$SB/sys/wlan1"; mkdir -p "$SB/sys/wlan0/wireless"; echo up > "$SB/sys/wlan0/operstate"

: > "$F/log"
run main --undo
check "undo with no state says so" has "nothing to undo"
check "undo with no state changes nothing" [ "$rc" = 0 -a ! -s "$F/log" ]

reset; put uname Darwin
run main --apply
check "mac --apply changes nothing" [ "$rc" = 0 ]
check "mac --apply says nothing to change" has "Nothing to change"
check "mac --apply does not set DNS" not_logged setdns

for r in 0 1; do
    reset; put uname Darwin; FAKE_ROOT=$r
    run main --diagnose
    check "mac header (root=$r)" has "HomeNet · 5 GHz · ch 36 · -55 dBm"
    check "mac AWDL advice (root=$r)" has "channel 44 or 149"
done

reset; FAKE_ROOT=0; before="$(snap)"
run main --diagnose
check "diagnose ok without root" [ "$rc" = 0 -a "$(snap)" = "$before" -a ! -e "$STATE_DIR" ]
check "diagnose no sudo" not_logged sudo
check "diagnose shows header" has "HomeNet"
check "diagnose shows band and channel" has "5 GHz"
check "diagnose shows channel" has "ch 44"
check "diagnose flags power save" has "power saving is on"
check "diagnose offers faster DNS" has "Cloudflare"
check "no colour codes when not a terminal" hasnt $'\033'
check "router stats: median p95 loss" has "11 ms"
check "loss reported" has "5% loss"

reset; put ssid $'Evil\033]0;x\007\302\233Net'
run main --diagnose
check "SSID is sanitised" hasnt $'\033'
check "C1 control stripped" hasnt $'\302\233'
check "SSID still shown" has "Evil]0;xNet"

reset; : > "$F/ping_lost"
run main --diagnose
check "all lost prints no reply" has "no reply"
router=""; while IFS= read -r l; do case "$l" in *Router*) router="$l" ;; esac; done <<< "$out"
case "$router" in *[0-9]*) fail "no number on an all-lost line: $router" ;; *"no reply"*) pass ;; *) fail "router line missing" ;; esac
}

group_elevation() {
# elevation / tty / piped
reset; FAKE_ROOT=0
run main --apply
# Sourced under bash 3.2, find_self sees this test file; the probe below checks a real run.
find_self; check "find_self gives an absolute path" [ "${SELF#/}" != "$SELF" ]
check "non-root --apply elevates with absolute path" logged "sudo bash $SELF --apply"
check "non-root parent changes nothing itself" [ "$(get ps.wlan0)" = on ]
probe="$SB/probe.command"
real_sed 's/main "$@"; exit $?/find_self; echo "$SELF"; exit/' "$SCRIPT" > "$probe"
run "$BASH" "$probe"
check "a run script finds its own path (got: $out)" [ "$out" -ef "$probe" ]
real_find_self="$(declare -f find_self)"; find_self() { SELF=""; }
run main --apply
check "piped non-root --apply exits 1" [ "$rc" = 1 ]
check "piped non-root explains sudo bash" has "| sudo bash"
check "piped non-root changes nothing" [ "$(get ps.wlan0)" = on ]
: > "$F/log"; FAKE_TTY=1
run main
check "piped non-root menu is read-only" [ "$rc" = 0 -a "$(get ps.wlan0)" = on ]
check "piped non-root never calls sudo" not_logged sudo
eval "$real_find_self"
reset; FAKE_TTY=0; keys a;
run main
check "no tty: diagnose only" [ "$rc" = 0 -a "$(get ps.wlan0)" = on ]
}

group_menu() {
# menu keys
reset; FAKE_TTY=1; printf 'aq' > "$SB/keys"
run main
check "menu [A] applies" [ "$rc" = 0 -a "$(get ps.wlan0)" = off ]
check "menu offers [U] afterwards" has "[U] Undo"
check "menu shows [D]" has "[D]"
reset; FAKE_TTY=1; printf 'au\033' > "$SB/keys"
run main
check "menu [U] undoes, Esc exits" [ "$rc" = 0 -a "$(get ps.wlan0)" = on ]
if [ "${BASH_VERSINFO[0]}" -ge 4 ]; then
    reset; FAKE_TTY=1; printf '\033[Aaq' > "$SB/keys"
    run main
    check "arrow key does not exit" [ "$(get ps.wlan0)" = off ]
else
    skip "arrow key handling needs bash >= 4"
fi
reset; FAKE_TTY=1; printf 'dq' > "$SB/keys"
run main
check "menu [D] switches to the faster DNS" [ "$(get "nm.$U1.ipv4.dns")" = 1.1.1.1,1.0.0.1 ]
reset; FAKE_TTY=1; printf 'tnq' > "$SB/keys"
run main
check "load test declined downloads nothing" not_logged __down
check "load test states data use" has "50 MB"
reset; FAKE_TTY=1; printf 'tyq' > "$SB/keys"
run main
check "load test downloads when accepted" logged "__down?bytes=50000000"
check "load test treats an HTTP error as a failure" logged "curl -fsS "
check "load test reports idle and loaded" has "loaded"
reset; FAKE_TTY=1; printf 'tyq' > "$SB/keys"; : > "$F/bloat"
run main
check "load test suggests SQM when latency rises" has "SQM"
}

group_failures() {
# failures
reset; linux; : > "$F/fail_write"
run change_setting "Wi-Fi power saving" power wlan0 off
check "failed write reports Failed" has Failed
check "failed write exits 1" [ "$rc" = 1 ]
check "failed write keeps state" [ -s "$STATE_DIR/state.tsv" ]
put ps.wlan0 off
run undo_all
check "failed undo reports Failed and keeps state" [ "$rc" = 1 -a -s "$STATE_DIR/state.tsv" ]
check "failed undo never claims restored" hasnt "restored"

reset; : > "$F/fail_write"
run main --apply
check "main exits 1 on failed write" [ "$rc" = 1 ]

reset; linux; : > "$SB/afile"; STATE_DIR="$SB/afile/sub"; before="$(snap)"
run apply_dns cloudflare
check "save failure: Failed" [ "$rc" = 1 ]
check "save failure changes nothing" [ "$(snap)" = "$before" ]
check "save failure sends no change" not_logged modify
# hostile state
reset; linux; mkdir "$STATE_DIR"; chmod 700 "$STATE_DIR"
evil="\$(echo x > $SB/pwned)"
{
    printf 'power\t%s\ton\n' "$evil"
    printf 'power\twlan0\t%s\n' "$evil"
    printf '%s\twlan0\ton\n' "$evil"
    printf 'dns_mac\tWi-Fi\t`echo x > %s`\n' "$SB/pwned"
    printf 'dns_nm\t%s\t-|a[%s]|-|no\n' "$U1" "$evil"
    printf 'power\t-h\ton\n'
    printf '%s\n' "$evil"
} > "$STATE_DIR/state.tsv"
run undo_all
check "hostile state: nothing executed" no_file "$SB/pwned"
check "hostile state: nothing written" [ ! -s "$F/log" ]
check "hostile state: exit 1" [ "$rc" = 1 ]
printf 'power\twlan0\ton\n' >> "$STATE_DIR/state.tsv"; put ps.wlan0 off
run undo_all
check "good entry still restored beside bad ones" [ "$(get ps.wlan0)" = on ]

reset; linux; mkdir "$SB/real_state"; chmod 700 "$SB/real_state"; ln -s "$SB/real_state" "$SB/state" 2>/dev/null
if [ -L "$SB/state" ]; then
    before="$(snap)"
    run apply_dns cloudflare
    check "symlinked state dir refused" [ "$rc" = 1 -a "$(snap)" = "$before" ]
    printf 'power\twlan0\toff\n' > "$SB/real_state/state.tsv"
    run undo_all
    check "symlinked state dir refused on undo" [ "$rc" = 1 -a "$(get ps.wlan0)" = on ]
else
    skip "symlinked state dir (this platform cannot create symlinks)"
fi
rm -rf "$SB/real_state" "$SB/state"
reset; linux; mkdir "$STATE_DIR"; chmod 777 "$STATE_DIR"
mode="$(stat -c %a "$STATE_DIR" 2>/dev/null || stat -f %Lp "$STATE_DIR")"
if [ "$mode" = 777 ]; then
    before="$(snap)"
    run apply_dns cloudflare
    check "world-writable state dir refused" [ "$rc" = 1 -a "$(snap)" = "$before" ]
else
    skip "insecure mode state dir (this platform cannot express chmod 777)"
fi
}

group_guards() {
# DNS guards and offer
guarded() { # description
    before="$(snap)"
    run apply_dns cloudflare
    check "$1 blocks DNS write" [ "$rc" = 1 -a "$(snap)" = "$before" -a ! -e "$STATE_DIR" ]
    dns_check
    check "$1 blocks the offer" [ -z "$DNS_OFFER" ]
}
reset; linux; put routes "default dev wg0 table 51820"; guarded "linux VPN"
reset; linux; put routes "0.0.0.0/1 via 10.8.0.1 dev tun0"; guarded "linux OpenVPN"
reset; darwin; put mac_if utun3; guarded "mac VPN route"
reset; darwin; put nc '* (Connected) 1234 VPN "Work" [VPN:x]'; guarded "mac VPN service"
reset; linux; put domain corp.example.com; guarded "internal domain (nm)"
reset; linux; echo "search office.local" > "$SB/resolv.conf"; guarded "internal domain (resolv.conf)"; : > "$SB/resolv.conf"
reset; darwin; put domain ad.example.com; guarded "internal domain (mac)"
reset; linux; put resolved active; put domain "~corp"; guarded "routing-only domain (resolved)"
reset; linux; put captive "<html>Please log in</html>"; guarded "captive portal"

reset; linux; DNS_NAMES="$all_names"; dns_check
check "ten names against three resolvers" [ "$(dns_summary "$SCRATCH/dns1")" = "38 0" ]
n=0; while read -r l; do n=$((n + 1)); done < "$SCRATCH/dns0"
check "all ten names queried" [ "$n" = 10 ]
DNS_NAMES="google.com github.com"
check "offer cloudflare when clearly faster" [ "$DNS_OFFER" = cloudflare ]
put dig.8.8.8.8 12; dns_check
check "offer google when it is faster" [ "$DNS_OFFER" = google ]
put dig.192.168.1.1 45; put dig.8.8.8.8 40; dns_check
check "no offer for under 20 ms" [ -z "$DNS_OFFER" ]
put dig.192.168.1.1 100; put dig.1.1.1.1 75; put dig.8.8.8.8 80; dns_check
check "no offer above 70 percent" [ -z "$DNS_OFFER" ]
put dig.192.168.1.1 200; put dig.1.1.1.1 fail; put dig.8.8.8.8 fail; dns_check
check "no offer when candidates fail" [ -z "$DNS_OFFER" ]
saved_dig="$(declare -f dig)"; unset -f dig
run main --diagnose
check "no dig: timing unavailable" has "DNS timing unavailable"
check "no dig: no [D]" hasnt "[D]"
eval "$saved_dig"
}

group_legacy() {
# v1 leftovers
legacy_file() { # ORIG_DNS value
    printf 'ORIG_OS="Darwin"\nORIG_DEV="$(echo x > %s)"\nORIG_SERVICE="`echo x > %s`"\nORIG_DNS="%s"\necho x > %s\n' \
        "$SB/pwned" "$SB/pwned" "$1" "$SB/pwned" > "$SB/legacy"
}
reset; darwin; put "macdns.Wi-Fi" "$V1"; legacy_file 9.9.9.9; keys y
run legacy_cleanup
check "v1: untrusted file means automatic" [ "$rc" = 0 -a "$(get "macdns.Wi-Fi")" = Empty ]
check "v1: file removed after success" no_file "$SB/legacy"
check "v1: nothing executed" no_file "$SB/pwned"

reset; darwin; FAKE_OWNER=0; put "macdns.Wi-Fi" "$V1"; legacy_file 9.9.9.9; keys y
run legacy_cleanup
check "v1: root-owned valid value is restored" [ "$rc" = 0 -a "$(get "macdns.Wi-Fi")" = 9.9.9.9 ]

for planted in "\$(echo x > $SB/pwned)" "9.9.9.9 nonsense" "$V1"; do
    reset; darwin; FAKE_OWNER=0; put "macdns.Wi-Fi" "$V1"; legacy_file "$planted"; keys y
    run legacy_cleanup
    check "v1: '$planted' means automatic" [ "$rc" = 0 -a "$(get "macdns.Wi-Fi")" = Empty ]
    check "v1: nothing executed" no_file "$SB/pwned"
done

reset; darwin; put "macdns.Wi-Fi" "1.1.1.1 1.0.0.1"; legacy_file 9.9.9.9; keys y
run legacy_cleanup
check "v1: other DNS left alone" [ "$rc" = 0 -a "$(get "macdns.Wi-Fi")" = "1.1.1.1 1.0.0.1" ]
check "v1: no DNS write" not_logged setdns

reset; darwin; put "macdns.Wi-Fi" "$V1"; legacy_file Empty; keys n
run legacy_cleanup
check "v1: declining changes nothing" [ "$(get "macdns.Wi-Fi")" = "$V1" -a -e "$SB/legacy" ]

reset; darwin; put "macdns.Wi-Fi" "$V1"; legacy_file Empty; : > "$F/fail_write"; keys y
run legacy_cleanup
check "v1: failed restore keeps the file" [ "$rc" = 1 -a -e "$SB/legacy" ]

nm_original="$(declare -f nmcli)"
eval "real_$nm_original"
reset; linux; put resolved active; put runtime "$V1"; legacy_file "(wlan0): 192.168.1.1"; keys y
nmcli() { case "$*" in "-g GENERAL.STATE "*) echo "10 (unmanaged)" ;; *) real_nmcli "$@" ;; esac; }
run legacy_cleanup
check "v1 linux resolvectl: reverted" [ "$rc" = 0 -a ! -e "$F/runtime" -a ! -e "$SB/legacy" ]
check "v1 linux: advises reboot" has "eboot"
# NetworkManager and resolved together: revert would drop the DHCP DNS, so NM reapplies.
reset; linux; put resolved active; put runtime "$V1"; legacy_file Empty; keys y
nmcli() { real_nmcli "$@" || return; [ "$1 $2" = "device reapply" ] && rm -f "$F/runtime"; return 0; }
run legacy_cleanup
check "v1 linux NM+resolved: reapplied" [ "$rc" = 0 -a ! -e "$F/runtime" -a ! -e "$SB/legacy" ]
check "v1 linux NM+resolved: never reverts" not_logged "revert"
eval "$nm_original"
reset; linux; put ip4dns "1.1.1.1 | 1.0.0.1 | 8.8.8.8"; legacy_file Empty; keys y
nm_reapply_fixes="$(declare -f nmcli)"
eval "real_$nm_reapply_fixes"
nmcli() { real_nmcli "$@" || return; [ "$1 $2" = "device reapply" ] && put ip4dns 192.168.1.1; return 0; }
run legacy_cleanup
check "v1 linux nmcli: reapplied" [ "$rc" = 0 -a "$(get ip4dns)" = 192.168.1.1 -a ! -e "$SB/legacy" ]
eval "$nm_reapply_fixes"

reset; FAKE_TTY=1; legacy_file Empty; printf 'q' > "$SB/keys"
run main
check "menu offers [L] only with a v1 file" has "[L]"
rm -f "$SB/legacy"
run main
check "no [L] without a v1 file" hasnt "[L]"
}

# ---------------------------------------------------------------- runner
sandbox() {
    SB="$T/$1" F="$T/$1/fake"
    mkdir -p "$SB/sys/eth0" "$SB/sys/wlan0/wireless" "$F"
    echo up > "$SB/sys/wlan0/operstate"
    : > "$SB/resolv.conf"
    SYS_NET="$SB/sys" RESOLV_CONF="$SB/resolv.conf" LEGACY_FILE="$SB/legacy" TTY_DEV="$SB/keys"
}
GROUPS_="script dns main elevation menu failures guards legacy"
for grp in $GROUPS_; do
    (
        sandbox "$grp"
        "group_$grp"
        echo "$PASS $FAIL $SKIP" > "$T/$grp.count"
    ) > "$T/$grp.log" 2>&1 &
done
wait
for grp in $GROUPS_; do
    cat "$T/$grp.log"
    if read -r p f k < "$T/$grp.count"; then PASS=$((PASS + p)) FAIL=$((FAIL + f)) SKIP=$((SKIP + k))
    else out=""; fail "group $grp did not finish"; fi
done 2>/dev/null

out=""
printf '\n%d passed, %d failed, %d skipped (bash %s)\n' "$PASS" "$FAIL" "$SKIP" "$BASH_VERSION"
[ "$FAIL" -eq 0 ]
