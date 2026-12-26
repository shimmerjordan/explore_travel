#!/usr/bin/env python3
"""给一个目录里的安装包写一份更新清单 latest.json，应用里的「检查更新」读它。

    scripts/update-manifest.py <目录>

清单里只写文件名，整个目录原样放到 GitHub Release，或者自己服务器的 app/ 下面，都能直接用。
版本号、构建号、处理器架构全从安装包里读，不会和文件对不上。格式见 docs/car.md。
"""
import glob
import hashlib
import json
import os
import re
import subprocess
import sys
import zipfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def badging(apk):
    tools = sorted(glob.glob(os.environ["ANDROID_HOME"] + "/build-tools/*/aapt2"))
    out = subprocess.run([tools[-1], "dump", "badging", apk],
                         check=True, capture_output=True, text=True).stdout
    # 最低系统版本那一行，34 以前的 aapt2 写作 sdkVersion。
    build, version = re.search(r"versionCode='(\d+)' versionName='([^']+)'", out).groups()
    return version, int(build), int(re.search(r"^(?:minSdk|sdk)Version:'(\d+)'", out, re.M).group(1))


def notes(version):
    """CHANGELOG 里这一版「### 更新说明」下面的文字，是写给用户看的；没写就留空。"""
    with open(os.path.join(ROOT, "CHANGELOG.md"), encoding="utf-8") as f:
        log = f.read()
    section = re.search(rf"^## \[{re.escape(version)}\].*?$(.*?)(?=^## |\Z)", log, re.M | re.S)
    said = section and re.search(r"^### 更新说明$(.*?)(?=^### |\Z)", section[1], re.M | re.S)
    return said[1].strip() if said else ""


def main(folder):
    apks = sorted(glob.glob(os.path.join(folder, "*.apk")))
    facts = {badging(a) for a in apks}
    if len(facts) != 1:
        sys.exit(f"目录里要有安装包，而且是同一个版本：{apks} {facts}")
    (version, build, min_sdk), = facts
    packages = []
    for apk in apks:
        with open(apk, "rb") as f:
            data = f.read()
        with zipfile.ZipFile(apk) as z:
            # 只看引擎在不在：个别插件会给没打进来的架构也带上自己的库。
            abis = sorted(n.split("/")[1] for n in z.namelist() if n.endswith("/libflutter.so"))
        packages.append({
            "abis": abis,
            "url": os.path.basename(apk),
            "size": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
        })
    manifest = {
        "format": 1,
        "version": version,
        "build": build,
        "minSdk": min_sdk,
        "notes": notes(version),
        "packages": packages,
    }
    with open(os.path.join(folder, "latest.json"), "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)
        f.write("\n")
    print(json.dumps(manifest, ensure_ascii=False, indent=2))


main(sys.argv[1])
