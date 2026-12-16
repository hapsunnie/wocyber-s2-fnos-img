#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
S2 NPU 修复 打包器（薄壳 fpk）
--------------------------------
产物：pkg/S2-npu-fix-<VER>.fpk

包结构（照 fnOS 官方 fpk 口径，与 S2 硬件管家 2.0.5 同构）：
  app.tgz            内嵌 app/（scripts/fnos_s2_npu_fix.sh + scripts/precheck.sh）
  cmd/install_init   安装闸口：跑 precheck.sh，不通过即阻断
  cmd/install_callback  root 调补丁 install，留痕日志与状态
  cmd/uninstall_callback  调补丁 rollback，还原三处 .real
  cmd/main           无常驻服务，只为让应用中心状态判定有答复
  config/privilege   run-as root
  wizard/install     安装向导（三项说明 + 闸口说明）
  wizard/uninstall   卸载向导（卸载即回滚）
  manifest           由 manifest.in 渲染，checksum=app.tgz 的 md5
  ICON.PNG / ICON_256.PNG
  LICENSE

可复现：所有成员 mtime 固定、uid/gid=0、gzip 头 mtime=0，同样输入必得同样 sha256。
用法：python 脚本 [--ver 1.0.0] [--out pkg/S2-npu-fix-1.0.0.fpk]
"""
import argparse
import gzip
import hashlib
import io
import os
import sys
import tarfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SRC = os.path.join(REPO, "npu-fix-src")
FIXED_MTIME = 1735689600  # 2025-01-01 00:00:00 UTC，固定值保证可复现

# 期望指纹（防呆：源文件被误改时直接报错，别打出一个不知道内容的包）
EXPECT = {
    "app/scripts/fnos_s2_npu_fix.sh": "fac3b1f8cb4d83328141dec62ed351ddafcf0a9cc6832b0f596910008df9b948",
    "app/scripts/precheck.sh": "bc1effdad33b59abf9ee33e07188d533a3c33bec9f1f1f34eba718261ff0c7a1",
}


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def md5(path):
    h = hashlib.md5()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def add_file(tf, arcname, path, mode=0o644):
    ti = tarfile.TarInfo(arcname)
    data = open(path, "rb").read()
    ti.size = len(data)
    ti.mtime = FIXED_MTIME
    ti.mode = mode
    ti.uid = ti.gid = 0
    ti.uname = ti.gname = "root"
    tf.addfile(ti, io.BytesIO(data))


def build_app_tgz(out_path):
    """把 npu-fix-src/app/ 打成 app.tgz（gzip，mtime=0，条目排序）"""
    files = []
    for root, dirs, names in os.walk(os.path.join(SRC, "app")):
        dirs.sort()
        for n in sorted(names):
            full = os.path.join(root, n)
            rel = os.path.relpath(full, SRC).replace(os.sep, "/")
            files.append((rel, full))
    files.sort()

    raw = io.BytesIO()
    with tarfile.open(fileobj=raw, mode="w", format=tarfile.GNU_FORMAT) as tf:
        # 目录条目（app/、app/scripts/）先入，与官方 tar 口径一致
        for d in ("app", "app/scripts"):
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            ti.mtime = FIXED_MTIME
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            tf.addfile(ti)
        for rel, full in files:
            if rel.startswith("app/"):
                # .sh 一律 0755，其余 0644
                mode = 0o755 if rel.endswith(".sh") else 0o644
                add_file(tf, rel, full, mode)

    with open(out_path, "wb") as f:
        with gzip.GzipFile(fileobj=f, mode="wb", mtime=0) as gz:
            gz.write(raw.getvalue())
    return out_path


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--ver", default="1.0.0")
    ap.add_argument("--out", default=None)
    a = ap.parse_args()

    ver = a.ver
    out = a.out or os.path.join(REPO, "pkg", "S2-npu-fix-%s.fpk" % ver)

    # ---- 源文件防呆 ----
    for rel, want in EXPECT.items():
        p = os.path.join(SRC, rel)
        if not os.path.isfile(p):
            sys.exit("缺源文件：%s" % p)
        got = sha256(p)
        if want and got != want:
            sys.exit("✗ %s 指纹变了（期望 %s，实际 %s）—— 确认改动后回填 EXPECT 再打包" % (rel, want, got))

    # ---- 内层 app.tgz ----
    tmpdir = os.path.join(REPO, "base-src", "out")
    os.makedirs(os.path.dirname(out), exist_ok=True)
    tmp_app = os.path.join(os.path.dirname(out), ".app.tgz.build")
    build_app_tgz(tmp_app)
    cs = md5(tmp_app)

    # ---- 渲染 manifest ----
    with open(os.path.join(SRC, "manifest.in"), "r", encoding="utf-8") as f:
        man = f.read()
    man = man.replace("@VERSION@", ver).replace("@CHECKSUM@", cs)
    tmp_man = os.path.join(os.path.dirname(out), ".manifest.build")
    with open(tmp_man, "wb") as f:
        f.write(man.encode("utf-8"))

    # ---- 外层 fpk ----
    outer = []
    outer.append(("app.tgz", tmp_app, 0o644))
    outer.append(("LICENSE", os.path.join(REPO, "LICENSE"), 0o644))
    for name, mode in (("cmd/install_callback", 0o755), ("cmd/install_init", 0o755),
                       ("cmd/main", 0o755), ("cmd/uninstall_callback", 0o755)):
        outer.append((name, os.path.join(SRC, name), mode))
    outer.append(("config/privilege", os.path.join(SRC, "config/privilege"), 0o644))
    outer.append(("ICON.PNG", os.path.join(SRC, "ICON.PNG"), 0o644))
    outer.append(("ICON_256.PNG", os.path.join(SRC, "ICON_256.PNG"), 0o644))
    outer.append(("manifest", tmp_man, 0o644))
    outer.append(("wizard/install", os.path.join(SRC, "wizard/install"), 0o644))
    outer.append(("wizard/uninstall", os.path.join(SRC, "wizard/uninstall"), 0o644))

    with tarfile.open(out, "w", format=tarfile.GNU_FORMAT) as tf:
        # 目录成员（与官方包一致：cmd/ wizard/ config/ 有独立条目）
        for d in ("cmd", "config", "wizard"):
            ti = tarfile.TarInfo(d)
            ti.type = tarfile.DIRTYPE
            ti.mode = 0o755
            ti.mtime = FIXED_MTIME
            ti.uid = ti.gid = 0
            ti.uname = ti.gname = "root"
            tf.addfile(ti)
        for name, path, mode in outer:
            add_file(tf, name, path, mode)

    for p in (tmp_app, tmp_man):
        try:
            os.remove(p)
        except OSError:
            pass

    size = os.path.getsize(out)
    print("产物      : %s" % out)
    print("版本      : %s" % ver)
    print("大小      : %d B" % size)
    print("app.tgz md5: %s" % cs)
    print("sha256    : %s" % sha256(out))
    with tarfile.open(out) as tf:
        names = tf.getnames()
    print("成员 %d 个: %s" % (len(names), " ".join(names)))


if __name__ == "__main__":
    main()
