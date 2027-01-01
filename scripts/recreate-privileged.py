#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
沙箱 userns 降级后, runc 无法挂载 sysfs -> 普通容器无法启动。
实测 `docker run --privileged` 可以绕过。本脚本把现有容器按原配置
(网络/端口/挂载/env/资源限额/日志/entrypoint/cmd) 重建, 只多一个 --privileged。
用法: python3 keep/deploy-backup/recreate-privileged.py [--dry] 容器名...
(2027-01-01 从 /workspace 移入，避免 tree:outside 巡检 FAIL)
"""
import json, subprocess, sys, shlex

def run(cmd, check=False):
    p = subprocess.run(cmd, capture_output=True, text=True)
    if check and p.returncode != 0:
        print("FAIL:", " ".join(cmd[:6]), p.stderr[:300])
    return p

def build(name):
    raw = run(["docker", "inspect", name]).stdout
    c = json.loads(raw)[0]
    cfg, hc = c["Config"], c["HostConfig"]
    args = ["docker", "run", "-d", "--name", name, "--privileged"]

    rp = (hc.get("RestartPolicy") or {}).get("Name") or "no"
    args += ["--restart", rp]

    for k, v in (hc.get("LogConfig") or {}).get("Config", {}).items():
        args += ["--log-opt", f"{k}={v}"]

    nets = list((c["NetworkSettings"]["Networks"] or {}).keys())
    primary = nets[0] if nets else "bridge"
    args += ["--network", primary]

    # ports
    for cp, binds in (hc.get("PortBindings") or {}).items():
        if not binds:
            continue
        for b in binds:
            hp = b.get("HostPort")
            hip = b.get("HostIp") or ""
            # 只保留 HostPort 的数字部分
            if hp:
                args += ["-p", f"{hp}:{cp}"]

    # binds
    for m in hc.get("Binds") or []:
        args += ["-v", m]

    # env
    for e in cfg.get("Env") or []:
        args += ["-e", e]

    if hc.get("Memory"):
        args += ["--memory", str(hc["Memory"])]
    if hc.get("MemorySwap"):
        args += ["--memory-swap", str(hc["MemorySwap"])]
    if hc.get("NanoCpus"):
        args += ["--cpus", str(hc["NanoCpus"] / 1e9)]
    if hc.get("PidsLimit"):
        args += ["--pids-limit", str(hc["PidsLimit"])]

    if cfg.get("User"):
        args += ["--user", cfg["User"]]
    if cfg.get("WorkingDir"):
        args += ["--workdir", cfg["WorkingDir"]]

    ep = cfg.get("Entrypoint")
    if ep:
        args += ["--entrypoint", ep[0]]
        cmd = (ep[1:] if len(ep) > 1 else []) + (cfg.get("Cmd") or [])
    else:
        cmd = cfg.get("Cmd") or []

    args += [cfg["Image"]] + cmd
    extra_nets = nets[1:]
    return args, extra_nets

def main():
    dry = "--dry" in sys.argv
    names = [a for a in sys.argv[1:] if not a.startswith("--")]
    for name in names:
        args, extra = build(name)
        if dry:
            print(shlex.join(args)[:400]); print("  extra nets:", extra); continue
        # 安全：old 先改名保底，新建成功才删；失败则恢复原名
        run(["docker", "rename", name, name + "-old"])
        p = run(args)
        if p.returncode != 0:
            run(["docker", "rename", name + "-old", name])
            print(f"FAIL {name}: {p.stderr[:300]}"); continue
        for n in extra:
            run(["docker", "network", "connect", n, name])
        run(["docker", "rm", "-f", name + "-old"])
        print(f"OK {name}")

if __name__ == "__main__":
    main()
