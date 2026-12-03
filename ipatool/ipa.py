"""IPA 包的解包 / 打包（尽可能保留 Mach-O 可执行权限）。"""
from __future__ import annotations

import json
import os
import shutil
import stat
import time
import zipfile

# 解包时写在工作目录根、打包时读回的 zip 元信息文件（不进最终 IPA）
ZIPMETA_NAME = ".ipatool-zipmeta.json"

# Mach-O 32/64 位及 fat binary 的 magic
MACHO_MAGICS = (
    b"\xfe\xed\xfa\xce",
    b"\xce\xfa\xed\xfe",
    b"\xfe\xed\xfa\xcf",
    b"\xcf\xfa\xed\xfe",
    b"\xca\xfe\xba\xbe",
    b"\xbe\xba\xfe\xca",
)

# 需要被当作 bundle 整体签名的目录后缀
BUNDLE_SUFFIXES = (".app", ".appex", ".framework", ".xctest", ".bundle", ".qlgenerator", ".appex")

# 需要单独签名的动态库后缀
DYLIB_SUFFIXES = (".dylib", ".so")

# 本身已经是压缩格式的后缀：再 deflate 一遍几乎不省体积，纯烧 CPU，打包时直接存储。
# 漏了某项也没关系（只是慢一点），所以这里只列常见且一定能确定的。
ALREADY_COMPRESSED_SUFFIXES = (
    # 图片 / 纹理
    ".png", ".jpg", ".jpeg", ".gif", ".webp", ".heic", ".heif", ".avif",
    ".astc", ".ktx", ".ktx2", ".pvr", ".dds", ".basis",
    # 音视频
    ".mp3", ".m4a", ".aac", ".ogg", ".oga", ".opus", ".wav", ".flac",
    ".mp4", ".m4v", ".mov", ".mkv", ".webm",
    # 压缩包 / 已压缩容器
    ".zip", ".gz", ".bz2", ".xz", ".7z", ".rar", ".jar", ".apk", ".ipa",
    ".unity3d", ".assetbundle", ".skadnetwork", ".pack",
    # 字体（自带压缩表）
    ".woff", ".woff2", ".otf",
)


def _already_compressed(name: str) -> bool:
    return name.lower().endswith(ALREADY_COMPRESSED_SUFFIXES)


def is_macho(path: str) -> bool:
    """通过文件头判断是否为 Mach-O 可执行文件。"""
    try:
        with open(path, "rb") as f:
            head = f.read(4)
    except OSError:
        return False
    return head in MACHO_MAGICS


def is_shebang(path: str) -> bool:
    try:
        with open(path, "rb") as f:
            return f.read(2) == b"#!"
    except OSError:
        return False


def extract(ipa_path: str, dest: str) -> None:
    """把 IPA 解压到 dest，并保留 zip 里的时间戳 / 符号链接 / 权限位。

    原来的 zf.extractall() 会丢三样东西，都会破坏重签后的资源：
      1. mtime 全部变成解压时刻 —— 游戏热更框架按 mtime 判断版本时，
         会把内置旧资源当成最新，不再拉更新或反过来覆盖沙盒里的新配置；
      2. 符号链接被写成普通文本文件，游戏按链接路径读就拿到空内容；
      3. 权限位丢失（Windows 上尤其明显）。
    这里逐条解压、还原时间，并把原始元信息写到 dest 根，archive() 读回写回。
    """
    os.makedirs(dest, exist_ok=True)
    meta: dict[str, dict] = {}
    with zipfile.ZipFile(ipa_path) as zf:
        for zi in zf.infolist():
            raw_name = zi.filename
            # 没有 UTF-8 标志时 zipfile 按 cp437 解码，GBK 中文名会变乱码。
            # 这里认出 GBK 并用正确的名字落盘，元信息里仍保留原始 raw_name。
            disk_name = raw_name
            if not (zi.flag_bits & 0x800):
                try:
                    disk_name = raw_name.encode("cp437").decode("gbk")
                except (UnicodeEncodeError, UnicodeDecodeError):
                    pass
            parts = [p for p in disk_name.replace("\\", "/").split("/")
                     if p not in ("", ".")]
            if any(p == ".." for p in parts):
                continue
            disk_name = "/".join(parts)
            if not disk_name:
                continue
            target = os.path.join(dest, *disk_name.split("/"))

            if zi.is_dir():
                os.makedirs(target, exist_ok=True)
            else:
                os.makedirs(os.path.dirname(target) or dest, exist_ok=True)
                with zf.open(zi) as src, open(target, "wb") as out:
                    shutil.copyfileobj(src, out)

            try:
                ts = time.mktime(tuple(zi.date_time) + (0, 0, -1))
                os.utime(target, (ts, ts))
            except (OSError, ValueError, OverflowError):
                pass

            meta[disk_name] = {
                "raw_name": raw_name,
                "external_attr": zi.external_attr,
                "create_system": zi.create_system,
                "date_time": list(zi.date_time),
                "is_dir": zi.is_dir(),
                "is_symlink": stat.S_ISLNK(zi.external_attr >> 16),
            }
    try:
        with open(os.path.join(dest, ZIPMETA_NAME), "w", encoding="utf-8") as fh:
            json.dump(meta, fh, ensure_ascii=False)
    except OSError:
        pass


def _mode_of(path: str, is_dir: bool = False) -> int:
    """
    计算重新打包时应写入的权限位。
    POSIX（macOS/Linux）直接沿用原文件权限；Windows 上权限在解压时已丢失，
    因此用"是否 Mach-O / shebang"来推断可执行位。
    """
    if os.name == "posix":
        mode = stat.S_IMODE(os.lstat(path).st_mode)
        return mode or (0o755 if is_dir else 0o644)
    if is_dir:
        return 0o755
    return 0o755 if (is_macho(path) or is_shebang(path)) else 0o644


def _set_mtime(zi: zipfile.ZipInfo, path: str) -> None:
    try:
        zi.date_time = time.localtime(os.stat(path).st_mtime)[:6]
    except (OSError, ValueError):
        pass


def archive(src: str, out_path: str, compresslevel: int | None = None) -> None:
    """
    把目录重新打包成 IPA。

    compresslevel 是打包耗时的大头（IPA 体积多大、CPU 就烧多久）：
      None（默认）：智能。已经是压缩格式的资源（png / jpg / mp4 / astc / zip …）
                    再 deflate 一遍几乎不省体积，直接 STORED；其余用 deflate。
      0          ：全部 STORED，最快，体积最大。
      1-9        ：全部 deflate，数字越小越快、越大越慢越小。
    """
    # extract() 写下的原始 zip 元信息：时间戳 / 权限 / 符号链接 / 原始文件名。
    # 没有这个文件的场景（用户直接给已解包目录）走原来的推断逻辑。
    meta: dict[str, dict] = {}
    meta_path = os.path.join(src, ZIPMETA_NAME)
    if os.path.isfile(meta_path):
        try:
            with open(meta_path, encoding="utf-8") as fh:
                meta = json.load(fh)
        except (OSError, ValueError):
            meta = {}

    os.makedirs(os.path.dirname(os.path.abspath(out_path)) or ".", exist_ok=True)
    default_type = zipfile.ZIP_STORED if compresslevel == 0 else zipfile.ZIP_DEFLATED
    open_kwargs = {} if compresslevel in (None, 0) else {"compresslevel": compresslevel}
    with zipfile.ZipFile(out_path, "w", default_type, **open_kwargs) as zf:
        for root, dirs, files in os.walk(src):
            dirs.sort()
            files.sort()
            rel_root = os.path.relpath(root, src).replace(os.sep, "/")
            if rel_root != ".":
                m = meta.get(rel_root + "/") or {}
                zi = zipfile.ZipInfo(m.get("raw_name", rel_root + "/"))
                zi.external_attr = m.get("external_attr") or (
                    (_mode_of(root, True) | stat.S_IFDIR) << 16 | 0x10)
                zi.create_system = m.get("create_system", 0)
                zi.compress_type = zipfile.ZIP_STORED
                if m.get("date_time"):
                    zi.date_time = tuple(m["date_time"])
                else:
                    _set_mtime(zi, root)
                zf.writestr(zi, b"", compress_type=zipfile.ZIP_STORED)

            for name in files:
                if name == ZIPMETA_NAME:      # 元信息文件本身不进包
                    continue
                full = os.path.join(root, name)
                # 输出文件本身，以及工具在工作目录里生成的中间包（如 zsign 的 unsigned.ipa）
                # 都不属于 App，不能打进最终产物
                if os.path.abspath(full) == os.path.abspath(out_path):
                    continue
                if rel_root == "." and name.lower().endswith(".ipa"):
                    continue

                rel = name if rel_root == "." else f"{rel_root}/{name}"
                m = meta.get(rel) or {}
                zip_name = m.get("raw_name", rel)

                if os.path.islink(full) or m.get("is_symlink"):
                    # 符号链接：extract() 在 Windows 上会把链接目标写成普通文件，
                    # 这里读回内容作为链接目标，恢复成真正的 S_IFLNK 条目
                    if os.path.islink(full):
                        target = os.readlink(full).replace(os.sep, "/")
                    else:
                        with open(full, "rb") as fh:
                            target = fh.read().decode("utf-8", "replace")
                    zi = zipfile.ZipInfo(zip_name)
                    zi.external_attr = m.get("external_attr") or ((0o777 | stat.S_IFLNK) << 16)
                    zi.create_system = m.get("create_system", 0)
                    if m.get("date_time"):
                        zi.date_time = tuple(m["date_time"])
                    else:
                        _set_mtime(zi, full)
                    zf.writestr(zi, target, compress_type=zipfile.ZIP_STORED)
                    continue

                store = compresslevel == 0 or (
                    compresslevel is None and _already_compressed(name)
                )
                zi = zipfile.ZipInfo(zip_name)
                # 原先缺 S_IFREG：Windows 上 create_system=0 时整个 Unix mode 被忽略，
                # 严格读取端会把条目当成 unknown 而不是普通文件
                zi.external_attr = m.get("external_attr") or (
                    ((_mode_of(full) | stat.S_IFREG) << 16) | 0x20)
                zi.create_system = m.get("create_system", 0)
                if m.get("date_time"):
                    zi.date_time = tuple(m["date_time"])
                else:
                    _set_mtime(zi, full)
                with open(full, "rb") as f:
                    data = f.read()
                if store:
                    zf.writestr(zi, data, compress_type=zipfile.ZIP_STORED)
                else:
                    zf.writestr(zi, data, compress_type=zipfile.ZIP_DEFLATED,
                                compresslevel=compresslevel)


def is_bundle_dir(name: str) -> bool:
    return name.endswith(BUNDLE_SUFFIXES)


def is_dylib(name: str) -> bool:
    return name.endswith(DYLIB_SUFFIXES)
