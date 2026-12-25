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
check("PKG_RELEASE:=31" in makefile, "expected v6.01-r31 for the Gotify timestamp")
check(not (ROOT / "luasrc").exists(), "obsolete Lua/CBI tree must not be shipped")

build_apk = read(".github/workflows/build-apk.yml")
check("OPENWRT_VERSION: '25.12.7'" in build_apk, "flexible build workflow is not pinned to 25.12.7")
check("github.event.inputs.target" in build_apk and "github.event.inputs.subtarget" in build_apk,
      "flexible build workflow inputs missing")
check((ROOT / ".github/workflows/build-25.12-onx86.yml").exists(),
      "upstream x86 25.12 workflow missing")

script = read("root/usr/bin/pushbot/pushbot")
helper = read("root/usr/bin/pushbot/relay-discovery.sh")
interface_helper = read("root/usr/bin/pushbot/interface-info.sh")
notify_helper = read("root/usr/bin/pushbot/notify-format.sh")
instance_helper = read("root/usr/bin/pushbot/instance-lock.sh")
init_script = read("root/etc/init.d/pushbot")
init_template = read("root/usr/share/pushbot/pushbot.init")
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

# Interface detection must prefer WAN and fall back to any online IPv4 LAN.
check(". /usr/bin/pushbot/interface-info.sh" in script, "interface helper is not sourced")
check(". /usr/bin/pushbot/notify-format.sh" in script, "notification helper is not sourced")
check(". /usr/bin/pushbot/instance-lock.sh" in script, "instance lock helper is not sourced")
check("function getinterfacelist" not in script, "old interface-count implementation remains")
check("getinterfaceipv4" in script and "getinterfaceipv4" in interface_helper,
      "WAN IPv4 caller does not use the new jq helper")
check("getinterfaceuptime" in interface_helper, "interface uptime helper missing")
check("network.interface.wan" in interface_helper and ".up == true" in interface_helper,
      "interface helper does not prefer an up WAN")
check("ipv4-address" in interface_helper, "interface helper does not require IPv4")
check("lan6" in interface_helper and "_6" in interface_helper,
      "IPv6 companion interfaces are not excluded")
check("interfacelist=$(getinterfacelist)" in script,
      "pushbot_init still hides getinterfacelist failure in local")

# Gotify must carry real newlines and build JSON safely.
gotify = json.loads(read("root/usr/bin/pushbot/api/gotify.json"))
check(gotify.get("str_linefeed") == "\n", "Gotify str_linefeed is still a literal backslash-n")
check(gotify.get("str_splitline") == "\n\n", "Gotify str_splitline is still a literal backslash-n")
check("build_gotify_payload" in script and "build_gotify_payload" in notify_helper,
      "Gotify payload builder is not wired in")
check("format_gotify_message" in notify_helper and
      'format_gotify_message "$gotify_time"' in script,
      "Gotify timestamp formatting is not wired in")
check('date "+%Y-%m-%d %H:%M:%S"' in script,
      "Gotify timestamp does not use the expected date format")
check("--data-binary" in script, "Gotify request does not use --data-binary")
check("jq -cn" in notify_helper and "--argjson p" in notify_helper,
      "Gotify payload is not built by jq")
check("normalize_gotify_priority" in notify_helper, "Gotify priority validation missing")
check("Gotify 推送失败 HTTP_CODE=" in script, "Gotify failure does not log HTTP status")

# The resident loop must be single-instance even if an old init/manual start
# races with procd.  The lock must be acquired after the argument branches so
# send/test/check_* calls are never blocked by it.
check("pushbot_acquire_instance_lock" in instance_helper, "instance lock helper has no entrypoint")
check("set -C" in instance_helper and "stale" in instance_helper,
      "instance lock is not an atomic noclobber lock with stale recovery")
check('pushbot_acquire_instance_lock "$LOCKFILE"' in script,
      "resident main loop does not use the instance lock")
check("trap 'rm -f \"$LOCKFILE\"' 0" in script, "instance lock is not released on exit")
arg_branch = script.find("if [ \"$1\" ]")
lock_call = script.find("pushbot_acquire_instance_lock \"$LOCKFILE\"")
init_marker = script.find("# 载入在线设备")
check(0 <= arg_branch < lock_call < init_marker,
      "instance lock must sit after argument handling and before pushbot_init")

# The service must be supervised by procd, not a detached shell child.
check("USE_PROCD=1" in init_script, "init script is not procd-managed")
check(init_script == init_template, "canonical init template and installed init differ")
check("procd_set_param command" in init_script, "procd command parameter missing")
check("procd_set_param respawn" in init_script, "procd respawn parameter missing")
check("kill -9" not in init_script and "pgrep -f" not in init_script,
      "init script still uses broad pgrep/kill -9")
check("/usr/bin/pushbot/pushbot </dev/null" not in init_script,
      "old shell background launch remains")
check(".apk-new" in makefile and "USE_PROCD=1" in makefile,
      "postinst cannot migrate an old apk-new init script")
check("init-backup" in makefile, "init migration does not keep a backup")
check("/usr/share/pushbot/pushbot.init" in makefile, "postinst has no canonical init fallback")
check("/etc/init.d/pushbot stop" in makefile, "postinst does not clear a previous procd instance")
check("/etc/init.d/pushbot restart" in controller, "controller no longer restarts the service synchronously")
check("/etc/init.d/pushbot start >/dev/null 2>&1 &" not in controller,
      "controller still launches pushbot start asynchronously")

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
