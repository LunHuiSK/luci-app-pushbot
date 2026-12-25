#!/usr/bin/env python3
"""Exercise the Gotify payload jq path with Unicode and tricky characters."""

import json
import os
import pathlib
import shutil
import subprocess
import sys


ROOT = pathlib.Path(__file__).resolve().parents[1]
TEMPLATE = ROOT / "root/usr/bin/pushbot/api/gotify.json"
JQ = os.environ.get("JQ") or shutil.which("jq")


def run_jq(*args):
    return subprocess.run(
        [JQ] + list(args),
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=True,
    ).stdout


def normalized_newlines(data):
    # Native jq.exe on Windows writes CRLF for newlines in strings. OpenWrt's
    # jq writes LF; normalise only for this cross-platform regression test.
    return data.replace(b"\r\n", b"\n")


def main():
    if not JQ:
        print("jq not found; install jq or set JQ to run this test", file=sys.stderr)
        return 1

    linefeed = normalized_newlines(run_jq("-j", ".str_linefeed", str(TEMPLATE)))
    splitline = normalized_newlines(run_jq("-j", ".str_splitline", str(TEMPLATE)))
    checks = [
        (linefeed == b"\n", "template linefeed is not a real newline"),
        (splitline == b"\n\n", "template splitline is not two real newlines"),
    ]

    title = '【软路由】"Redmi9" 连接了你的路由器'
    message = (
        "新设备连接" + linefeed.decode("utf-8") +
        "客户端名：Redmi9" + linefeed.decode("utf-8") +
        "路径：C:\\temp\\lab" + linefeed.decode("utf-8") +
        '引号："quoted"\t制表符' + splitline.decode("utf-8") + "结束"
    )
    payload = run_jq(
        "-cn",
        "--arg", "t", title,
        "--arg", "m", message,
        "--argjson", "p", "5",
        "{title:$t,message:$m,priority:$p}",
    )
    result = json.loads(payload.decode("utf-8"))
    checks.extend([
        (result["title"] == title, "title did not survive jq escaping"),
        (result["message"] == message, "message did not survive jq escaping"),
        (result["priority"] == 5, "priority is not numeric"),
        ("\\n" not in result["message"], "message contains literal backslash-n"),
        ("\n" in result["message"], "message lost real newlines"),
    ])

    failures = [message for ok, message in checks if not ok]
    if failures:
        for message in failures:
            print("FAIL: " + message)
        return 1
    print("gotify payload tests: %d passed, 0 failed" % len(checks))
    return 0


if __name__ == "__main__":
    sys.exit(main())
