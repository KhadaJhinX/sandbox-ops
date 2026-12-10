#!/usr/bin/env python3
# 六目录「干净型」布局检测（只读）
#
# 为什么需要它：backup:layout 管的是 KJ-Backup 顶层白名单，tree:outside 管的是 /workspace
# 顶层白名单，但 **KhadaJhin 自己的六个目录内部没有任何白名单** —— 往里丢一个临时目录、
# 一个 core、一个 .bak，巡检完全无感（12 GB core dump 就是这么躺了 10 天的）。
#
# 机制：keep/tree-manifest.txt 记录每个目录**第一层**应有的条目。多出来的报 EXTRA，
# 少掉的报 MISSING（可能是清单过期，也可能是误删）。**只报不删**。
# 更新基线：python3 keep/tree-layout.py --update
#
# 输出协议（供 healthcheck 消费）：
#   SUMMARY <EXTRA 数> <MISSING 数> <条目总数>
#   EXTRA-<目录>/<名字>
#   MISSING-<目录>/<名字>
import io, os, sys

K = "/workspace/KhadaJhin"
DIRS = ["apps", "data", "home", "bin", "conf", "keep"]
MF = K + "/keep/tree-manifest.txt"
SELF = "tree-manifest.txt"   # 自身会被误判成新增，跳过


def snapshot():
    snap = {}
    for d in DIRS:
        p = os.path.join(K, d)
        if not os.path.isdir(p):
            snap[d] = []
            continue
        items = []
        for n in sorted(os.listdir(p)):
            if d == "keep" and n == SELF:
                continue
            # *.bak-* 是按约定保留的回滚点（每个脚本一份），名字带补丁时间戳，
            # 纳入比对会导致每次打补丁都报「计划外条目」——那又是永久噪声。
            if ".bak-" in n:
                continue
            items.append(n + ("/" if os.path.isdir(os.path.join(p, n)) and not os.path.islink(os.path.join(p, n)) else ""))
        snap[d] = items
    return snap


def load_manifest():
    mf = {}
    if not os.path.isfile(MF):
        return None
    for line in io.open(MF, encoding="utf-8"):
        line = line.rstrip("\n")
        if not line or line.startswith("#"):
            continue
        if "\t" not in line:
            continue
        d, names = line.split("\t", 1)
        mf[d] = [x for x in names.split(" ") if x]
    return mf


def write_manifest(snap):
    os.makedirs(os.path.dirname(MF), exist_ok=True)
    with io.open(MF, "w", encoding="utf-8") as f:
        f.write("# KhadaJhin 六目录第一层清单（tree:layout 的白名单基线）\n")
        f.write("# 目录<TAB>条目（空格分隔，目录名带尾斜杠）\n")
        f.write("# 新增/删除合法条目后，跑 python3 keep/tree-layout.py --update 刷新\n")
        for d in DIRS:
            f.write("%s\t%s\n" % (d, " ".join(snap[d])))


def main():
    snap = snapshot()
    if "--update" in sys.argv:
        write_manifest(snap)
        print("UPDATED", MF)
        for d in DIRS:
            print("  %-5s %d 项" % (d, len(snap[d])))
        return 0

    mf = load_manifest()
    if mf is None:
        print("NOMANIFEST")
        return 0

    extra, missing = [], []
    total = sum(len(v) for v in snap.values())
    for d in DIRS:
        cur = set(snap[d])
        exp = set(mf.get(d, []))
        for n in sorted(cur - exp):
            extra.append("%s/%s" % (d, n))
        for n in sorted(exp - cur):
            missing.append("%s/%s" % (d, n))

    print("SUMMARY %d %d %d" % (len(extra), len(missing), total))
    for x in extra[:40]:
        print("EXTRA-%s" % x)
    for x in missing[:40]:
        print("MISSING-%s" % x)
    return 0


if __name__ == "__main__":
    sys.exit(main())
