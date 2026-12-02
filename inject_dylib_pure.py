#!/usr/bin/env python3
"""
inject_dylib_pure.py —— 纯 Python 给 Mach-O 加 LC_LOAD_DYLIB（不依赖 lief）

原理：
  Mach-O header 后面是 load commands。
  新增一条 LC_LOAD_DYLIB 命令：
    cmd      = LC_LOAD_DYLIB (0xc)
    cmdsize  = 24 + 对齐后的 path 长度
    name     = offset 24（dylib 路径字符串）
    timestamp/current_version/compatibility_version = 常见值
  修改 header.ncmds += 1, sizeofcmds += cmdsize
  把原 load commands 整体后移，插入新命令，其余内容不变。

  arm64 是 64 位（MH_MAGIC_64 = 0xfeedfacf），cmdsize 需 8 字节对齐。

用法：python3 inject_dylib_pure.py <ipa> <dylib名> <输出ipa>
"""

import sys, os, struct, tempfile, zipfile, shutil, plistlib

LC_LOAD_DYLIB = 0x0c
MH_MAGIC_64 = 0xfeedfacf
MH_CIGAM_64 = 0xcffaedfe


def align8(n):
    return (n + 7) & ~7


def inject_macho(path, dylib_path):
    with open(path, "rb") as f:
        data = bytearray(f.read())

    magic = struct.unpack_from("<I", data, 0)[0]
    if magic == MH_CIGAM_64:
        # 大端，iOS 不会遇到
        raise RuntimeError("big-endian Mach-O unsupported")
    if magic != MH_MAGIC_64:
        raise RuntimeError("not 64-bit Mach-O (magic=0x%x)" % magic)

    # header: magic(4) cputype(4) cpusubtype(4) filetype(4) ncmds(4) sizeofcmds(4) flags(4) reserved(4)
    ncmds, sizeofcmds = struct.unpack_from("<II", data, 16)

    # 构造 LC_LOAD_DYLIB
    name_bytes = dylib_path.encode() + b"\x00"
    cmdsize = align8(24 + len(name_bytes))
    cmd = struct.pack("<IIIIII", LC_LOAD_DYLIB, cmdsize, 24, 2, 0x10000, 0x10000)
    cmd += name_bytes
    cmd += b"\x00" * (cmdsize - len(cmd))

    # 插入点 = header(32) + sizeofcmds
    insert_at = 32 + sizeofcmds
    data[insert_at:insert_at] = cmd

    # 更新 header
    struct.pack_into("<I", data, 16, ncmds + 1)
    struct.pack_into("<I", data, 20, sizeofcmds + cmdsize)

    with open(path, "wb") as f:
        f.write(data)
    return cmdsize


def main():
    if len(sys.argv) < 4:
        print("用法: inject_dylib_pure.py <in.ipa> <dylib文件名> <out.ipa>")
        sys.exit(1)

    in_ipa, dylib_name, out_ipa = sys.argv[1:4]
    work = tempfile.mkdtemp(prefix="inject_")
    with zipfile.ZipFile(in_ipa) as z:
        z.extractall(work)

    payload = os.path.join(work, "Payload")
    apps = [d for d in os.listdir(payload) if d.endswith(".app")]
    appdir = os.path.join(payload, apps[0])

    with open(os.path.join(appdir, "Info.plist"), "rb") as f:
        info = plistlib.load(f)
    exe = os.path.join(appdir, info["CFBundleExecutable"])

    # 找已注入的 dylib 文件（注入脚本先把 dylib 放进 Frameworks/）
    frameworks = os.path.join(appdir, "Frameworks")
    if not os.path.isdir(frameworks):
        print("找不到 Frameworks 目录（dylib 要先放进去）"); sys.exit(1)

    load = "@executable_path/Frameworks/" + dylib_name
    size = inject_macho(exe, load)
    print("注入完成: %s (+%d 字节)" % (load, size))

    with zipfile.ZipFile(out_ipa, "w", zipfile.ZIP_DEFLATED) as z:
        for root, dirs, files in os.walk(payload):
            for fn in files:
                p = os.path.join(root, fn)
                z.write(p, os.path.relpath(p, work))
    print("输出:", out_ipa, os.path.getsize(out_ipa), "字节")


if __name__ == "__main__":
    main()
