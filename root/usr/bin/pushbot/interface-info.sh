#!/bin/sh

# Return ubus status JSON for the preferred interface.
#
# Keep "wan" first to preserve the original behaviour.  When there is no
# usable wan (for example, a side-router with only lan/lan6), fall back to the
# first interface that is up and has an IPv4 address.  This avoids relying on
# the interface name or a fragile interface count.
getinterfacelist() {
	local ifn st others

	others=$(ubus list 2>/dev/null |
		grep '^network\.interface\.' |
		grep -v '^network\.interface\.wan$')
	for ifn in network.interface.wan $others; do
		case "$ifn" in
			*loopback*|*wan6*|*lan6*|*_6) continue ;;
		esac
		st=$(ubus call "$ifn" status 2>/dev/null) || continue
		printf '%s\n' "$st" |
			jq -e '.up == true and (((."ipv4-address") // []) | length) > 0' >/dev/null 2>&1 ||
			continue
		printf '%s\n' "$st"
		return 0
	done
	return 1
}

getinterfaceipv4() {
	getinterfacelist | jq -r '."ipv4-address"[0].address // empty' 2>/dev/null | tr -d '\r'
}

getinterfaceuptime() {
	getinterfacelist | jq -r '.uptime // empty' 2>/dev/null | tr -d '\r'
}
