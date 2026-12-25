#!/bin/sh
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TESTDIR="$ROOT/tmp/runtime-test-$$"
PASS=0
FAIL=0

cleanup() {
	rm -rf "$TESTDIR"
}
trap cleanup EXIT HUP INT TERM
mkdir -p "$TESTDIR"

if ! command -v jq >/dev/null 2>&1; then
	echo "jq is required for runtime-fix tests" >&2
	exit 1
fi

. "$ROOT/root/usr/bin/pushbot/interface-info.sh"
. "$ROOT/root/usr/bin/pushbot/notify-format.sh"
. "$ROOT/root/usr/bin/pushbot/instance-lock.sh"

ok() {
	PASS=$((PASS + 1))
}

fail() {
	FAIL=$((FAIL + 1))
	echo "FAIL: $*"
}

assert_eq() {
	desc=$1
	expected=$2
	actual=$3
	if [ "$expected" = "$actual" ]; then
		ok
	else
		fail "$desc: expected [$expected], got [$actual]"
	fi
}

# ── ubus / jq interface selection ──────────────────────────────────────
UBUS_LIST=""

ubus() {
	case "${1:-}" in
		list)
			printf '%s\n' $UBUS_LIST
			;;
		call)
			[ -f "$TESTDIR/${2:-}.json" ] || return 1
			cat "$TESTDIR/${2:-}.json"
			;;
		*)
			return 1
			;;
	esac
}

write_fixture() {
	printf '%s\n' "$2" >"$TESTDIR/$1.json"
}

LAN_UP='{"up":true,"ipv4-address":[{"address":"10.0.0.5","mask":24}],"uptime":12345}'
LAN6_UP='{"up":true,"ipv4-address":[],"uptime":99}'
WAN_UP='{"up":true,"ipv4-address":[{"address":"203.0.113.5","mask":24}],"uptime":100}'
WAN_DOWN='{"up":false,"ipv4-address":[{"address":"203.0.113.5","mask":24}],"uptime":200}'

# Side-router layout: loopback + lan + lan6, no wan interface at all.
UBUS_LIST="network.interface.loopback network.interface.lan network.interface.lan6"
write_fixture network.interface.lan "$LAN_UP"
write_fixture network.interface.lan6 "$LAN6_UP"
getinterfacelist >/dev/null 2>&1
assert_eq "pure LAN returns interface status" "0" "$?"
assert_eq "pure LAN IPv4" "10.0.0.5" "$(getinterfaceipv4)"
assert_eq "pure LAN uptime" "12345" "$(getinterfaceuptime)"

# A usable WAN stays first.
UBUS_LIST="network.interface.wan network.interface.lan"
write_fixture network.interface.wan "$WAN_UP"
assert_eq "usable WAN preferred" "203.0.113.5" "$(getinterfaceipv4)"
assert_eq "usable WAN uptime" "100" "$(getinterfaceuptime)"

# WAN that is down is skipped in favour of an online IPv4 interface.
write_fixture network.interface.wan "$WAN_DOWN"
assert_eq "down WAN falls back to LAN" "10.0.0.5" "$(getinterfaceipv4)"

# WAN up but without IPv4 is also skipped.
write_fixture network.interface.wan '{"up":true,"ipv4-address":[],"uptime":300}'
assert_eq "IPv4-less WAN falls back to LAN" "10.0.0.5" "$(getinterfaceipv4)"

# Interface names ending in _6 and lan6 are not candidates.
write_fixture network.interface.test_6 '{"up":true,"ipv4-address":[{"address":"198.51.100.9"}],"uptime":1}'
UBUS_LIST="network.interface.test_6 network.interface.lan network.interface.lan6"
assert_eq "IPv6-only-named interfaces ignored" "10.0.0.5" "$(getinterfaceipv4)"

# No usable IPv4 interface: non-zero status and empty output.
UBUS_LIST="network.interface.loopback network.interface.lan6"
assert_eq "no usable interface has empty output" "" "$(getinterfacelist)"
getinterfacelist >/dev/null 2>&1
assert_eq "no usable interface returns failure" "1" "$?"

# ── resident main-loop single-instance lock ─────────────────────────────
PROC="$TESTDIR/proc"
mkdir -p "$PROC/$$" "$PROC/424242"
printf 'pushbot\n' >"$PROC/$$/cmdline"
printf 'pushbot\n' >"$PROC/424242/cmdline"
PUSHBOT_PROC_DIR="$PROC"

lock="$TESTDIR/pushbot.instance.lock"
printf '%s\n' "$$" >"$lock"
pushbot_acquire_instance_lock "$lock"
assert_eq "live lock owner is not displaced" "1" "$?"

printf '%s\n' "424242" >"$lock"
pushbot_acquire_instance_lock "$lock"
assert_eq "other live pushbot blocks a second loop" "1" "$?"
assert_eq "blocked attempt leaves lock owner intact" "424242" "$(cat "$lock")"

rm -f "$PROC/$$/cmdline"
printf '%s\n' "$$" >"$lock"
pushbot_acquire_instance_lock "$lock"
assert_eq "stale lock is reclaimed atomically" "0" "$?"
assert_eq "reclaimed lock belongs to current process" "$$" "$(cat "$lock")"

rm -f "$lock"
pushbot_acquire_instance_lock "$lock"
assert_eq "absent lock is created" "0" "$?"
assert_eq "new lock contains current pid" "$$" "$(cat "$lock")"

printf 'not-a-pid\n' >"$lock"
pushbot_acquire_instance_lock "$lock"
assert_eq "malformed stale lock is replaced" "0" "$?"
assert_eq "replacement lock contains current pid" "$$" "$(cat "$lock")"
rm -f "$lock"

# ── Gotify payload formatting ──────────────────────────────────────────
GOTIFY_JSON="$ROOT/root/usr/bin/pushbot/api/gotify.json"
gotify_lf=$(jq -j '.str_linefeed' "$GOTIFY_JSON" | tr -d '\r'; printf X)
gotify_lf=${gotify_lf%X}
gotify_split=$(jq -j '.str_splitline' "$GOTIFY_JSON" | tr -d '\r'; printf X)
gotify_split=${gotify_split%X}
newline=$(printf '\nX')
newline=${newline%X}
two_newlines=$(printf '\n\nX')
two_newlines=${two_newlines%X}
assert_eq "Gotify linefeed is a real newline" "$newline" "$gotify_lf"
assert_eq "Gotify splitline is two real newlines" "$two_newlines" "$gotify_split"

# BusyBox-w32's Windows command-line quoting mangles non-ASCII argv for the
# native jq.exe. Linux/OpenWrt runs use the real Chinese sample; the Windows
# host run uses an ASCII sample to exercise the same JSON escaping path.
case "$(uname -s)" in
	MINGW*|MSYS*|CYGWIN*|Windows_NT)
		title='Router "Redmi9" connected'
		message="New device${gotify_lf}Name: Redmi9${gotify_lf}Path: C:\\temp\\lab${gotify_lf}Quotes: \"quoted\" Tab:$(printf '\t')${gotify_split}End"
		;;
	*)
		title='【软路由】"Redmi9" 连接了你的路由器'
message="新设备连接${gotify_lf}客户端名：Redmi9${gotify_lf}路径：C:\\temp\\lab${gotify_lf}引号：\"quoted\" 制表：$(printf '\t')${gotify_split}结束"
		;;
esac
stamped=$(format_gotify_message '2026-12-25 22:53:25' "$message")
assert_eq "Gotify message starts with timestamp and blank line" \
	"$(printf '2026-12-25 22:53:25\n\n%s' "$message")" "$stamped"
case "$stamped" in
	*'----'*|*'####'*|*'null'*) fail "Gotify timestamp formatting added legacy markdown symbols" ;;
	*) ok ;;
esac
payload=$(build_gotify_payload "$title" "$message" "5")
printf '%s' "$payload" >"$TESTDIR/gotify-payload.json"
jq -e --arg t "$title" --arg m "$message" \
	'.title == $t and .message == $m and .priority == 5' \
	"$TESTDIR/gotify-payload.json" >/dev/null 2>&1
assert_eq "Gotify payload preserves quotes, backslashes, tabs and newlines" "0" "$?"
assert_eq "Gotify decoded message matches source" "$message" \
	"$(jq -r '.message' "$TESTDIR/gotify-payload.json" | tr -d '\r')"
case "$(jq -r '.message' "$TESTDIR/gotify-payload.json" | tr -d '\r')" in
	*'\\n'*) fail "Gotify message still contains literal backslash-n" ;;
	*) ok ;;
esac

assert_eq "priority stays numeric" "7" "$(normalize_gotify_priority 7)"
assert_eq "empty priority falls back to 5" "5" "$(normalize_gotify_priority '')"
assert_eq "non-numeric priority falls back to 5" "5" "$(normalize_gotify_priority '5;rm')"
assert_eq "malformed numeric priority falls back to 5" "5" "$(normalize_gotify_priority '4-2')"
assert_eq "negative numeric priority accepted" "-1" "$(normalize_gotify_priority -1)"

echo "runtime fix tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
