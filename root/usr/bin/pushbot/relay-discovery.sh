#!/bin/sh

# LAN discovery helpers for bypass-gateway (side-router) deployments.
#
# When OpenWrt is not the default gateway, clients may not talk to it often
# enough to appear in /proc/net/arp.  A short active IPv4 probe makes the
# kernel resolve their MAC addresses, after which PushBot's normal online /
# offline detection can take over.

# Expand one or more IPv4 specs into individual addresses.
# Supported forms:
#   192.168.1.0/24
#   192.168.1.10-192.168.1.20
#   192.168.1.10-20
#   192.168.1.20
# Comma, semicolon and whitespace separated lists are accepted.
relay_expand_targets() {
	local specs="$1"
	local max="${2:-254}"

	case "$max" in ''|*[!0-9]*) max=254 ;; esac
	[ "$max" -lt 1 ] && max=1

	printf '%s\n' "$specs" | tr ',; ' '\n\n\n' | while read -r spec; do
		[ -z "$spec" ] && continue
		printf '%s\n' "$spec" | awk -v spec="$spec" -v max="$max" '
			function valid_ip(ip, a, n, i) {
				n = split(ip, a, ".")
				if (n != 4) return 0
				for (i = 1; i <= 4; i++)
					if (a[i] !~ /^[0-9]+$/ || a[i] + 0 < 0 || a[i] + 0 > 255) return 0
				return 1
			}
			function ip_to_num(ip, a) {
				split(ip, a, ".")
				return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]
			}
			function num_to_ip(n, a, b, c, d) {
				d = n % 256; n = int(n / 256)
				c = n % 256; n = int(n / 256)
				b = n % 256; n = int(n / 256)
				a = int(n)
				return a "." b "." c "." d
			}
			BEGIN {
				limit = max + 0
				if (index(spec, "/") > 0) {
					split(spec, c, "/")
					if (!valid_ip(c[1]) || c[2] !~ /^[0-9]+$/) exit
					prefix = c[2] + 0
					if (prefix < 0 || prefix > 32) exit
					addr_num = ip_to_num(c[1])

					# Keep automatic and large CIDR probes bounded and
					# predictable: scan the /24 containing the address.
					if (prefix < 24) {
						prefix = 24
						addr_num = int(addr_num / 256) * 256
					}
					size = 1
					for (i = 0; i < 32 - prefix; i++) size *= 2
					base = int(addr_num / size) * size
					if (prefix >= 31) {
						start = base
						end = base + size - 1
					} else {
						start = base + 1
						end = base + size - 2
					}
				} else if (index(spec, "-") > 0) {
					n = split(spec, r, "-")
					if (n != 2 || !valid_ip(r[1])) exit
					end_ip = r[2]
					if (index(end_ip, ".") == 0) {
						m = split(r[1], o, ".")
						if (m != 4) exit
						end_ip = o[1] "." o[2] "." o[3] "." end_ip
					}
					if (!valid_ip(end_ip)) exit
					start = ip_to_num(r[1])
					end = ip_to_num(end_ip)
				} else if (valid_ip(spec)) {
					start = ip_to_num(spec)
					end = start
				} else {
					exit
				}

				if (end < start) exit
				count = 0
				for (i = start; i <= end && count < limit; i++) {
					print num_to_ip(i)
					count++
				}
			}
		'
	done | awk '!seen[$0]++' | head -n "$max"
}

# Print the LAN interfaces to probe.  Explicit configuration wins; otherwise
# use network.lan from UCI/ubus, with bridge interfaces as a last resort.
relay_lan_interfaces() {
	local list=""
	local iface value key status

	if [ -n "$bypass_interface" ]; then
		for iface in $bypass_interface; do
			case " $list " in *" $iface "*) ;; *) list="$list $iface" ;; esac
		done
	else
		for key in device ifname; do
			value=$(uci -q get "network.lan.$key" 2>/dev/null)
			for iface in $value; do
				case " $list " in *" $iface "*) ;; *) list="$list $iface" ;; esac
			done
		done

		if command -v ubus >/dev/null 2>&1 && command -v jsonfilter >/dev/null 2>&1; then
			status=$(ubus call network.interface.lan status 2>/dev/null)
			if [ -n "$status" ]; then
				for key in l3_device device; do
					value=$(printf '%s\n' "$status" | jsonfilter -e "@.$key" 2>/dev/null)
					for iface in $value; do
						case " $list " in *" $iface "*) ;; *) list="$list $iface" ;; esac
					done
				done
			fi
		fi

		if [ -z "$list" ]; then
			for iface in /sys/class/net/br-*; do
				[ -d "$iface" ] || continue
				iface=${iface##*/}
				list="$list $iface"
			done
		fi
	fi

	for iface in $list; do
		case "$iface" in ''|*[!A-Za-z0-9_.@-]*) continue ;; esac
		echo "$iface"
	done
}

# Print IPv4 CIDRs currently assigned to a LAN interface.
relay_interface_cidrs() {
	local iface="$1"
	[ -n "$iface" ] || return 0
	command -v ip >/dev/null 2>&1 || return 0
	ip -4 addr show dev "$iface" 2>/dev/null |
		awk '$1 == "inet" && $2 ~ /\// { print $2 }'
}

# Build the deduplicated IPv4 target list for one discovery pass.
relay_collect_targets() {
	local iface cidr targets=""

	if [ -n "$bypass_scan_range" ]; then
		relay_expand_targets "$bypass_scan_range" 512
		return 0
	fi

	for iface in $(relay_lan_interfaces); do
		for cidr in $(relay_interface_cidrs "$iface"); do
			targets="$targets $(relay_expand_targets "$cidr" 254)"
		done
	done

	# Some older/DSA migrations leave network.lan pointing at member ports
	# which carry no IP themselves.  In automatic mode fall back to existing
	# bridge devices before declaring that no LAN range was found.
	if [ -z "$bypass_interface" ] && [ -z "$(printf '%s' "$targets" | tr -d '[:space:]')" ]; then
		for iface in /sys/class/net/br-*; do
			[ -d "$iface" ] || continue
			iface=${iface##*/}
			for cidr in $(relay_interface_cidrs "$iface"); do
				targets="$targets $(relay_expand_targets "$cidr" 254)"
			done
		done
	fi

	printf '%s\n' "$targets" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | head -n 512
}

relay_log() {
	[ -n "$logfile" ] && [ "$logfile" != "/dev/null" ] &&
		echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$logfile"
}

# Probe LAN addresses at most once per bypass_scan_interval seconds.
# The caller is responsible for probing only while bypass_mode=1.
relay_scan_lan() {
	local now="${1:-$(date +%s)}"
	local interval="${bypass_scan_interval:-60}"
	local targets ip elapsed pending=0

	case "$interval" in ''|*[!0-9]*) interval=60 ;; esac
	[ "$interval" -lt 30 ] && interval=30
	case "$now" in ''|*[!0-9]*) now=$(date +%s) ;; esac

	if [ -n "$relay_last_scan" ]; then
		elapsed=$((now - relay_last_scan))
		[ "$elapsed" -ge 0 ] && [ "$elapsed" -lt "$interval" ] && return 0
	fi
	relay_last_scan="$now"

	targets=$(relay_collect_targets)
	if [ -z "$targets" ]; then
		if [ -z "$relay_scan_warned" ]; then
			relay_log "【旁路由】未找到可扫描的局域网 IPv4 网段；请检查 LAN 接口，或在高级设置中填写扫描范围"
			relay_scan_warned=1
		fi
		return 0
	fi

	# A short ICMP probe is enough to make the kernel resolve ARP.  Devices
	# that drop ICMP still contribute a valid ARP entry and are then checked
	# by the normal arping-based detection path.
	for ip in $targets; do
		ping -c 1 -W 1 "$ip" >/dev/null 2>&1 &
		pending=$((pending + 1))
		if [ "$pending" -ge 32 ]; then
			wait
			pending=0
		fi
	done
	wait
	return 0
}
