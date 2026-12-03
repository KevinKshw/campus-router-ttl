#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
deploy_ttl.py — 一键在路由器上执行 TTL 检测/修改脚本（Windows / 任意平台）

用法（在本机运行）：
    python deploy_ttl.py check     # 只读检测（默认，不改任何东西）
    python deploy_ttl.py apply     # 应用规则 + 固化到 rc.local（幂等）
    python deploy_ttl.py verify    # 应用后验证

可选参数：
    --host      路由器地址，默认 192.168.1.1
    --user      登录用户，默认 root
    --key       SSH 私钥，默认 ~/.ssh/id_ed25519
    --ttl       TTL 值，默认 64（用 0 表示跟随 Linux 默认；128 表示 Windows 风格）
    --port      SSH 端口，默认 22

说明：
    - 通过 gzip+base64 把 router-ttl.sh 塞进 SSH 执行，避开 busybox 的引号/换行坑。
    - 只读 check 不会改任何东西；apply 才真正落盘。
    - 需要本机能 ssh 到路由器（root 免密或可输入密码）。
"""
import argparse
import base64
import gzip
import io
import os
import shutil
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(HERE, "router-ttl.sh")


def ssh_cmd(host, user, key, port, ttl, mode):
    with open(SCRIPT, "rb") as f:
        raw = f.read()
    # 统一 LF（防止 Windows CRLF 把 sh 搞挂）
    raw = raw.replace(b"\r\n", b"\n").replace(b"\r", b"\n")
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", compresslevel=9) as g:
        g.write(raw)
    b64 = base64.b64encode(buf.getvalue()).decode("ascii")
    remote = (
        f"echo {b64} | base64 -d > /tmp/router-ttl.sh.gz && "
        f"gzip -dc /tmp/router-ttl.sh.gz > /tmp/router-ttl.sh && "
        f"TTL_VAL={ttl} sh /tmp/router-ttl.sh {mode} 2>&1; "
        f"rm -f /tmp/router-ttl.sh.gz /tmp/router-ttl.sh"
    )
    ssh = shutil.which("ssh") or "ssh"
    cmd = [
        ssh, "-o", "BatchMode=yes" if key else "no",
        "-o", "ConnectTimeout=15",
        "-o", "StrictHostKeyChecking=accept-new",
    ]
    if key:
        cmd += ["-i", key, "-o", "IdentitiesOnly=yes"]
    if port and port != 22:
        cmd += ["-p", str(port)]
    cmd += [f"{user}@{host}", remote]
    return cmd


def main():
    ap = argparse.ArgumentParser(description="一键检测/修改路由器 TTL")
    ap.add_argument("mode", nargs="?", default="check",
                    choices=["check", "apply", "verify"])
    ap.add_argument("--host", default="192.168.1.1")
    ap.add_argument("--user", default="root")
    ap.add_argument("--key", default=os.path.expanduser("~/.ssh/id_ed25519"))
    ap.add_argument("--ttl", default="64")
    ap.add_argument("--port", type=int, default=22)
    args = ap.parse_args()

    if not os.path.isfile(SCRIPT):
        print(f"[!] 找不到 {SCRIPT}")
        sys.exit(2)

    if os.path.isfile(args.key):
        key = args.key
    else:
        key = None
        if args.mode != "check":
            print("[!] 未找到 SSH 私钥，将尝试密码登录（需在弹窗中手动输入密码）。")
            print("    也可用 --key 指定私钥路径。")

    cmd = ssh_cmd(args.host, args.user, key, args.port, args.ttl, args.mode)
    print(">>> 连接 %s@%s 执行 TTL %s ...\n" % (args.user, args.host, args.mode))
    sys.stdout.flush()
    r = subprocess.run(cmd)
    sys.exit(r.returncode)


if __name__ == "__main__":
    main()
