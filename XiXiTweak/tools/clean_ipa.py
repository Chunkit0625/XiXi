#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
clean_ipa.py — 从"破解版" IPA 里剥掉别人塞进去的第三方 dylib

原理：这些 dylib 在主二进制的加载命令里是 LC_LOAD_WEAK_DYLIB（弱链接），
文件不存在时 dyld 会直接跳过、不报错。所以删掉文件即可，不用改 Mach-O。

用法：
    python clean_ipa.py 输入.ipa                # 输出 输入_clean.ipa
    python clean_ipa.py 输入.ipa 输出.ipa
    python clean_ipa.py 输入.ipa --list          # 只列出会被删的项

默认黑名单（可自行改 DEFAULT_DROP）：
    BHTikTok.dylib / FLEXing.dylib / libFLEX.dylib / libsubstrate.dylib
"""

import os
import shutil
import sys
import zipfile

DEFAULT_DROP = [
    "BHTikTok.dylib",
    "FLEXing.dylib",
    "libFLEX.dylib",
    "libsubstrate.dylib",
]


def is_dropped(name, drop_names):
    base = os.path.basename(name)
    return base in drop_names


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2

    src = sys.argv[1]
    if not os.path.exists(src):
        print("找不到文件: %s" % src)
        return 2

    list_only = "--list" in sys.argv
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    dst = args[1] if len(args) > 1 else os.path.splitext(src)[0] + "_clean.ipa"

    with zipfile.ZipFile(src) as zin:
        infos = [i for i in zin.infolist() if not i.is_dir()]
        drop = [i for i in infos if is_dropped(i.filename, DEFAULT_DROP)]
        keep = [i for i in infos if not is_dropped(i.filename, DEFAULT_DROP)]

        print("条目总数: %d" % len(infos))
        print("将被删除: %d" % len(drop))
        for i in drop:
            print("   -", i.filename)
        total = sum(i.file_size for i in infos)
        print("原始大小: %.1f MB   预计保留: %.1f MB"
              % (total / 1048576.0, sum(i.file_size for i in keep) / 1048576.0))

        if list_only:
            return 0

        print("\n写入 %s ..." % dst)
        done = 0
        with zipfile.ZipFile(dst, "w", zipfile.ZIP_DEFLATED, allowZip64=True) as zout:
            for info in keep:
                with zin.open(info) as r, zout.open(info.filename, "w", force_zip64=True) as w:
                    shutil.copyfileobj(r, w, 4 * 1024 * 1024)
                done += 1
                if done % 200 == 0:
                    print("   已写 %d / %d" % (done, len(keep)))

    # 校验成品
    with zipfile.ZipFile(dst) as zc:
        bad = zc.testzip()
        left = [n for n in zc.namelist() if is_dropped(n, DEFAULT_DROP)]
    print("\n完成: %s (%.1f MB)" % (dst, os.path.getsize(dst) / 1048576.0))
    print("完整性: %s" % ("OK" if bad is None else "损坏于 %s" % bad))
    print("残留黑名单项: %d" % len(left))
    print("下一步：把这个 clean 包拖进全能签，注入 xixi.dylib 后签名")
    return 0


if __name__ == "__main__":
    sys.exit(main())
