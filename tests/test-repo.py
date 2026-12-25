#!/usr/bin/env python3
"""Lightweight static checks for the PushBot OpenWrt package."""

import json
import sys
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
failures = []
checks = 0


def check(condition, message):
    global checks
    checks += 1
    if not condition:
        failures.append(message)


def read(rel):
    return (ROOT / rel).read_text(encoding="utf-8")


makefile = read("Makefile")
check("PKG_NAME:=luci-app-pushbot" in makefile, "package name changed")
for dependency in ("+luci-base", "+iputils-arping", "+curl", "+jq", "+coreutils-timeout"):
    check(dependency in makefile, "missing package dependency: " + dependency)
check("PKG_VERSION:=6." in makefile, "expected the ucode 6.x base")
check(not (ROOT / "luasrc").exists(), "obsolete Lua/CBI tree must not be shipped")

build_apk = read(".github/workflows/build-apk.yml")
check("OPENWRT_VERSION: '25.12.7'" in build_apk, "flexible build workflow is not pinned to 25.12.7")
check("github.event.inputs.target" in build_apk and "github.event.inputs.subtarget" in build_apk,
      "flexible build workflow inputs missing")
check((ROOT / ".github/workflows/build-25.12-onx86.yml").exists(),
      "upstream x86 25.12 workflow missing")

script = read("root/usr/bin/pushbot/pushbot")
helper = read("root/usr/bin/pushbot/relay-discovery.sh")
controller = read("ucode/controller/pushbot.uc")
template = read("ucode/template/pushbot/pushbot_status.ut")
config = read("root/etc/config/pushbot")

for option in (
    "bypass_mode",
    "bypass_scan_range",
    "bypass_interface",
    "bypass_scan_interval",
):
    check(option in script, "script does not read/write " + option)
    check(option in controller, "controller does not expose " + option)
    check(option in template, "template does not render " + option)

check("option bypass_mode '0'" in config, "bypass_mode must default to off")
check("option bypass_scan_interval '60'" in config, "default scan interval missing")
check(". /usr/bin/pushbot/relay-discovery.sh" in script, "discovery helper is not sourced")
check("relay_scan_lan" in helper, "discovery helper has no scan entrypoint")
check(script.count("relay_scan_lan") >= 2, "scan must run at startup and in the loop")
check("bypass_mode\" = \"1\"" in script, "main loop guard for bypass mode missing")

# Legacy channel keys must keep working after the ucode migration.
check('get_config "gotify_srv" "ntfy_srv"' in script, "legacy channel migration missing")
check('gotify_server="$gotify_srv"' in script, "legacy Gotify server fallback missing")
check('ntfy_server="$ntfy_srv"' in script, "legacy ntfy server fallback missing")
check('local ntfy_topic="${ntfy_topic:-$device_name}"' in script, "legacy ntfy topic fallback missing")
check("section.gotify_srv" in controller and "section.ntfy_srv" in controller,
      "legacy channel values are not shown in the new UI")

# Check that the online list is no longer limited to ARP entries flagged
# 0x2/0x6. Stale entries carry a usable MAC and must be revalidated by getping.
check('"0x2\\|0x6"' not in script, "legacy ARP flag-only filtering still present")
check("tolower($4) != \"00:00:00:00:00:00\"" in script, "ARP zero-MAC guard missing")

# Interface fallback and scan caps are safety-critical.
check("network.lan" in helper, "helper does not read network.lan")
check("/sys/class/net/br-*" in helper, "bridge fallback missing")
check("head -n 512" in helper, "global scan cap missing")
check('"$pending" -ge 32' in helper, "bounded probe concurrency missing")

api_dir = ROOT / "root/usr/bin/pushbot/api"
for path in sorted(api_dir.glob("*.json")):
    try:
        json.loads(path.read_text(encoding="utf-8"))
    except Exception as exc:
        failures.append("invalid JSON %s: %s" % (path.relative_to(ROOT), exc))

# Every new translatable string must have a Simplified Chinese entry.
translatable = [
    "Bypass gateway mode",
    "Actively discover LAN devices",
    "In bypass-gateway deployments, clients may not appear in the ARP table or online device list. Enable this to probe LAN IPv4 addresses periodically and feed discovered devices into the existing online/offline detection.",
    "Bypass scan range (optional)",
    "Supports CIDR or start-end, for example 192.168.1.0/24 or 192.168.1.10-200; separate multiple entries with commas. Each scan is capped at 512 addresses. Leave empty to auto-detect the LAN interface subnet.",
    "Bypass LAN interface (optional)",
    "Leave empty to auto-detect network.lan (usually br-lan). Enter an interface name only when automatic detection is incorrect; multiple interfaces can be space-separated.",
    "Bypass scan interval (seconds)",
    "How often to run LAN discovery. Minimum 30 seconds; default 60 seconds.",
]
pot = read("po/templates/pushbot.pot")
zh = read("po/zh_Hans/pushbot.po")
for text in translatable:
    check("_('" + text + "')" in template, "template translation wrapper missing: " + text)
    check('msgid "%s"' % text in pot, "POT missing: " + text)
    check('msgid "%s"' % text in zh, "zh_Hans PO missing: " + text)

if failures:
    for failure in failures:
        print("FAIL: " + failure)
    print("%d checks, %d failures" % (checks, len(failures)))
    sys.exit(1)

print("%d static checks passed" % checks)
