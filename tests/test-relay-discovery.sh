#!/bin/sh
set -u

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
LIB="$ROOT/root/usr/bin/pushbot/relay-discovery.sh"
TESTDIR="$ROOT/tmp/relay-test-$$"
BIN="$TESTDIR/bin"
PASS=0
FAIL=0

cleanup() {
	rm -rf "$TESTDIR"
}
trap cleanup EXIT HUP INT TERM
mkdir -p "$BIN"

. "$LIB"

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

lines() {
	tr '\n' ' ' | sed 's/ *$//'
}

# ── IPv4 target expansion ──────────────────────────────────────────────
assert_eq "CIDR /30" "192.168.1.1 192.168.1.2" \
	"$(relay_expand_targets '192.168.1.0/30' | lines)"
assert_eq "CIDR /31" "192.168.1.0 192.168.1.1" \
	"$(relay_expand_targets '192.168.1.0/31' | lines)"
assert_eq "CIDR /32" "192.168.1.7" \
	"$(relay_expand_targets '192.168.1.7/32' | lines)"
assert_eq "CIDR /24 count" "254" \
	"$(relay_expand_targets '192.168.1.0/24' | wc -l | tr -d ' ')"
assert_eq "CIDR /24 bounds" "192.168.1.1 192.168.1.254" \
	"$(relay_expand_targets '192.168.1.0/24' | sed -n '1p;$p' | lines)"

# A huge CIDR must not turn into a huge probe. Auto mode narrows it to the
# /24 containing the supplied address.
assert_eq "large CIDR is capped to its /24" "254" \
	"$(relay_expand_targets '10.1.5.9/16' | wc -l | tr -d ' ')"
assert_eq "large CIDR /24 bounds" "10.1.5.1 10.1.5.254" \
	"$(relay_expand_targets '10.1.5.9/16' | sed -n '1p;$p' | lines)"

assert_eq "short range" "192.168.1.10 192.168.1.11 192.168.1.12" \
	"$(relay_expand_targets '192.168.1.10-12' | lines)"
assert_eq "full range" "192.168.2.10 192.168.2.11" \
	"$(relay_expand_targets '192.168.2.10-192.168.2.11' | lines)"
assert_eq "single IP" "192.168.1.20" \
	"$(relay_expand_targets '192.168.1.20' | lines)"
assert_eq "comma list" "192.168.1.2 192.168.1.3" \
	"$(relay_expand_targets '192.168.1.2, 192.168.1.3' | lines)"
assert_eq "duplicates removed" "192.168.1.2" \
	"$(relay_expand_targets '192.168.1.2 192.168.1.2' | lines)"
assert_eq "global target limit" "192.168.1.1 192.168.1.2 192.168.1.3" \
	"$(relay_expand_targets '192.168.1.0/24' 3 | lines)"

for invalid in '999.1.1.1' '192.168.1.300/24' '192.168.1.9-2' 'not-an-ip' '192.168.1.1/33'; do
	assert_eq "invalid target [$invalid]" "" \
		"$(relay_expand_targets "$invalid" | lines)"
done

# ── LAN interface and target discovery with mocked OpenWrt commands ────
cat >"$BIN/uci" <<'EOF'
#!/bin/sh
[ "$1" = "-q" ] && shift
[ "$1" = "get" ] || exit 1
case "$2" in
	network.lan.device) echo "br-lan" ;;
	network.lan.ifname) ;;
	*) exit 1 ;;
esac
EOF

cat >"$BIN/ip" <<'EOF'
#!/bin/sh
case "$*" in
	*"addr show dev br-lan"*)
		echo "    inet 192.168.50.2/29 brd 192.168.50.7 scope global br-lan"
		;;
	*)
		exit 1
		;;
esac
EOF

chmod +x "$BIN/uci" "$BIN/ip"
PATH="$BIN:$PATH"
export PATH

# Shell functions take precedence over BusyBox applets. This keeps the probe
# mock effective both on OpenWrt and on BusyBox builds that bundle ping.
ping() {
	printf '%s\n' "$*" >> "$RELAY_TEST_PING_LOG"
	return 0
}

bypass_scan_range=""
bypass_interface=""
bypass_mode="1"
assert_eq "auto detects LAN /29" "192.168.50.1 192.168.50.2 192.168.50.3 192.168.50.4 192.168.50.5 192.168.50.6" \
	"$(relay_collect_targets | lines)"

bypass_scan_range="192.168.7.10-12"
assert_eq "manual range overrides auto detection" "192.168.7.10 192.168.7.11 192.168.7.12" \
	"$(relay_collect_targets | lines)"

bypass_scan_range=""
bypass_interface="br-lan"
assert_eq "explicit interface" "br-lan" "$(relay_lan_interfaces)"
bypass_interface=""

# ── Throttle and probe behaviour ───────────────────────────────────────
ping_log="$TESTDIR/ping.log"
: >"$ping_log"
RELAY_TEST_PING_LOG="$ping_log"
export RELAY_TEST_PING_LOG
bypass_scan_range="192.168.7.10-12"
bypass_scan_interval="30"
relay_last_scan=""
relay_scan_warned=""
logfile="/dev/null"

relay_scan_lan 1000
assert_eq "first pass probes every target" "3" "$(wc -l <"$ping_log" | tr -d ' ')"
case "$(sed -n '1p' "$ping_log")" in
	*"192.168.7.10"*) ok ;;
	*) fail "first probe did not target the first address" ;;
esac

relay_scan_lan 1010
assert_eq "interval prevents premature scan" "3" "$(wc -l <"$ping_log" | tr -d ' ')"
relay_scan_lan 1030
assert_eq "next interval runs a new scan" "6" "$(wc -l <"$ping_log" | tr -d ' ')"

# Values below the minimum are clamped to 30 seconds.
relay_last_scan=""
bypass_scan_interval="1"
: >"$ping_log"
relay_scan_lan 2000
relay_scan_lan 2020
assert_eq "minimum interval is 30 seconds" "3" "$(wc -l <"$ping_log" | tr -d ' ')"
relay_scan_lan 2030
assert_eq "scan resumes at 30 seconds" "6" "$(wc -l <"$ping_log" | tr -d ' ')"

# A backwards clock adjustment must not suspend discovery indefinitely.
relay_last_scan="5000"
: >"$ping_log"
relay_scan_lan 100
assert_eq "backwards clock does not block scan" "3" "$(wc -l <"$ping_log" | tr -d ' ')"

# No auto-detectable subnet: warn once, do not run ping.
: >"$ping_log"
logfile="$TESTDIR/relay.log"
: >"$logfile"
bypass_scan_range=""
bypass_interface="missing-iface"
bypass_scan_interval="60"
relay_last_scan=""
relay_scan_warned=""
relay_scan_lan 3000
relay_scan_lan 3060
assert_eq "no targets means no probes" "0" "$(wc -l <"$ping_log" | tr -d ' ')"
assert_eq "missing subnet warning is not repeated" "1" "$(wc -l <"$logfile" | tr -d ' ')"

echo "relay discovery tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
