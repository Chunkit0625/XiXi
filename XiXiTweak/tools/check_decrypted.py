#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
check_decrypted.py — 判断一个 IPA 是否已经砸壳（FairPlay 解密）

用法（Windows / macOS / Linux 都行，只需要 Python 3）：
    python check_decrypted.py 抖音.ipa
    python check_decrypted.py Payload/TikTok.app/TikTok      # 也可以直接检查 Mach-O

判定依据：Mach-O 的 LC_ENCRYPTION_INFO / LC_ENCRYPTION_INFO_64 里的 cryptid
    cryptid = 1  → 仍是 App Store 加密包，注入/重签后无法运行（必须砸壳）
    cryptid = 0  → 已解密，可以直接注入 dylib 并重签
"""

import os
import struct
import sys
import tempfile
import zipfile

# Windows 控制台默认 GBK，强制 UTF-8 输出，避免中文/符号变乱码
if hasattr(sys.stdout, "reconfigure"):
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

LC_ENCRYPTION_INFO = 0x21
LC_ENCRYPTION_INFO_64 = 0x2C

FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF
MH_MAGIC = 0xFEEDFACE
MH_MAGIC_64 = 0xFEEDFACF


def _u32be(b, o):
    return struct.unpack_from(">I", b, o)[0]


def _u32le(b, o):
    return struct.unpack_from("<I", b, o)[0]


def scan_thin(data, base=0):
    """扫描单个 Mach-O 切片，返回 (cryptid, arch_name) 列表。"""
    if len(data) < 32:
        return []
    magic_le = _u32le(data, 0)
    magic_be = _u32be(data, 0)
    if magic_le in (MH_MAGIC, MH_MAGIC_64):
        endian = "<"
        magic = magic_le
    elif magic_be in (MH_MAGIC, MH_MAGIC_64):
        endian = ">"
        magic = magic_be
    else:
        return []

    is64 = magic == MH_MAGIC_64
    cputype, cpusubtype, filetype, ncmds, sizeofcmds = struct.unpack_from(endian + "iiIII", data, 4)
    header_size = 32 if is64 else 28

    arch = {12: "arm", 16777228: "arm64"}.get(cputype & 0xFFFFFFFF, "cpu%d" % cputype)
    results = []

    off = header_size
    for _ in range(ncmds):
        if off + 8 > len(data):
            break
        cmd, cmdsize = struct.unpack_from(endian + "II", data, off)
        if cmdsize < 8:
            break
        if cmd in (LC_ENCRYPTION_INFO, LC_ENCRYPTION_INFO_64):
            if off + 20 <= len(data):
                cryptoff, cryptsize, cryptid = struct.unpack_from(endian + "III", data, off + 8)
                results.append({"arch": arch, "cryptid": cryptid,
                                "cryptoff": cryptoff, "cryptsize": cryptsize})
        off += cmdsize

    if not results:
        results.append({"arch": arch, "cryptid": 0, "cryptoff": 0, "cryptsize": 0,
                        "note": "无 LC_ENCRYPTION_INFO（一般是已解密）"})
    return results


def scan_macho(path):
    with open(path, "rb") as f:
        blob = f.read()

    if len(blob) < 8:
        return []
    magic_be = _u32be(blob, 0)
    if magic_be in (FAT_MAGIC, FAT_MAGIC_64):
        nfat = _u32be(blob, 4)
        out = []
        step = 32 if magic_be == FAT_MAGIC_64 else 20
        for i in range(nfat):
            o = 8 + i * step
            if magic_be == FAT_MAGIC_64:
                cputype, cpusub, offset, size = struct.unpack_from(">iiQQ", blob, o)
            else:
                cputype, cpusub, offset, size = struct.unpack_from(">iiII", blob, o)
            slice_data = blob[offset:offset + size]
            out.extend(scan_thin(slice_data))
        return out

    return scan_thin(blob)


def find_binary_in_ipa(ipa_path):
    """从 IPA 里取出 Payload/*.app 下的主可执行文件，落到临时目录，返回路径。"""
    if not zipfile.is_zipfile(ipa_path):
        return None
    with zipfile.ZipFile(ipa_path) as z:
        names = [n for n in z.namelist() if n.startswith("Payload/") and ".app/" in n]
        apps = sorted({n.split(".app/")[0] + ".app" for n in names})
        if not apps:
            return None
        app = apps[0]
        info_name = app + "/Info.plist"
        exe = None
        if info_name in z.namelist():
            raw = z.read(info_name)
            # 极简 plist 解析：找 <key>CFBundleExecutable</key> 后面的 <string>
            try:
                text = raw.decode("utf-8", "ignore")
                k = text.find("CFBundleExecutable")
                if k >= 0:
                    s = text.find("<string>", k)
                    e = text.find("</string>", s)
                    if s >= 0 and e > s:
                        exe = text[s + 8:e].strip()
            except Exception:
                pass
        if not exe:
            # 退路：.app 根目录下没有扩展名、且不是目录的那个文件
            cands = [n for n in names
                     if n.count("/") == app.count("/") + 1 and not n.endswith("/")]
            cands = [n for n in cands if not n.endswith((".plist", ".png", ".jpg", ".mobileprovision", ".car", ".nib"))]
            if not cands:
                return None
            cands.sort(key=lambda n: len(n))
            exe_path = cands[0]
        else:
            exe_path = app + "/" + exe

        if exe_path not in z.namelist():
            return None
        tmpdir = tempfile.mkdtemp(prefix="xixi_ipa_")
        out = os.path.join(tmpdir, os.path.basename(exe_path))
        with z.open(exe_path) as src, open(out, "wb") as dst:
            dst.write(src.read())
        return out


def scan_bundle_extras(ipa_path):
    """扫包里有没有被塞第三方 dylib、bundle id 是否被改（成品脱壳包的常见加料点）。"""
    info = {"dylibs": [], "frameworks": 0, "bundle_id": None, "size_mb": 0.0,
            "version": None, "has_code_signature": False, "has_provision": False}
    if not zipfile.is_zipfile(ipa_path):
        return info
    info["size_mb"] = os.path.getsize(ipa_path) / 1048576.0
    with zipfile.ZipFile(ipa_path) as z:
        names = z.namelist()
        app = None
        for n in names:
            if n.startswith("Payload/") and ".app/" in n:
                app = n.split(".app/")[0] + ".app"
                break
        if not app:
            return info

        info["frameworks"] = len([n for n in names
                                  if n.startswith(app + "/Frameworks/") and not n.endswith("/")])
        info["dylibs"] = sorted(n for n in names
                                if n.lower().endswith(".dylib") and n.startswith(app + "/"))
        info["has_code_signature"] = any(n.startswith(app + "/_CodeSignature") for n in names)
        info["has_provision"] = (app + "/embedded.mobileprovision") in names

        info_name = app + "/Info.plist"
        if info_name in names:
            try:
                text = z.read(info_name).decode("utf-8", "ignore")
                for key, slot in (("CFBundleIdentifier", "bundle_id"),
                                  ("CFBundleShortVersionString", "version")):
                    k = text.find("<key>" + key + "</key>")
                    if k < 0:
                        continue
                    s = text.find("<string>", k)
                    e = text.find("</string>", s)
                    if s >= 0 and e > s:
                        info[slot] = text[s + 8:e].strip()
            except Exception:
                pass
    return info


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2

    target = sys.argv[1]
    if not os.path.exists(target):
        print("找不到文件: %s" % target)
        return 2

    binary = None
    if target.lower().endswith(".ipa"):
        binary = find_binary_in_ipa(target)
        if not binary:
            print("[X] 这个 IPA 里没找到 Payload/*.app 主程序，不是标准 iOS 包")
            return 2
        print("IPA      : %s" % target)
        print("主程序   : %s" % os.path.basename(binary))
    else:
        binary = target

    slices = scan_macho(binary)
    if not slices:
        print("[X] 这不是 Mach-O 文件（或已加壳/损坏）")
        return 2

    encrypted = 0
    for s in slices:
        print("  %-6s cryptid=%d  cryptoff=0x%x cryptsize=%d %s"
              % (s["arch"], s["cryptid"], s["cryptoff"], s["cryptsize"], s.get("note", "")))
        if s["cryptid"] == 1:
            encrypted += 1

    extras = scan_bundle_extras(target) if target.lower().endswith(".ipa") else None

    if extras:
        print("-" * 60)
        print("包体     : %.1f MB   Frameworks 条目: %d" % (extras["size_mb"], extras["frameworks"]))
        if extras["bundle_id"]:
            print("BundleID : %s" % extras["bundle_id"])
        if extras["version"]:
            print("版本     : %s" % extras["version"])
        print("签名痕迹 : _CodeSignature=%s  embedded.mobileprovision=%s"
              % ("有" if extras["has_code_signature"] else "无",
                 "有" if extras["has_provision"] else "无"))

    print("-" * 60)
    if encrypted:
        print("[X] 仍是加密包（cryptid=1）：必须先砸壳，否则注入 dylib 后一定闪退")
        if extras and extras["has_code_signature"] and not extras["has_provision"]:
            print("[!] 特征：有 _CodeSignature、无 embedded.mobileprovision")
            print("    → 这就是 App Store 原包副本（或别人把原包重签了一遍），改不了二进制。")
        print("   途径：越狱设备 frida-ios-dump / bagbak；TrollStore 设备直接 dump；")
        print("         或找真正脱壳（文件名带 decrypted / dump / 脱壳）的成品包。")
        return 1

    print("[OK] 已砸壳（cryptid=0）：可以直接注入 xixi.dylib 并重签")

    if extras:
        dylibs = extras["dylibs"]
        # 苹果系统自带的 Swift/运行库不算加料（TikTok 自带 20+ 个 libswift*.dylib）
        suspicious = [d for d in dylibs
                      if not os.path.basename(d).startswith("libswift")]
        print("-" * 60)
        print("dylib    : 共 %d 个（其中 libswift* 系统库 %d 个）"
              % (len(dylibs), len(dylibs) - len(suspicious)))
        if suspicious:
            print("[!] 额外 dylib %d 个（破解补丁/后门常见落点，注入前先确认来源）：" % len(suspicious))
            for d in suspicious[:15]:
                print("      - %s" % d.replace("Payload/", ""))
        else:
            print("[OK] 没有额外 dylib，是干净脱壳包")
    return 0


if __name__ == "__main__":
    sys.exit(main())
