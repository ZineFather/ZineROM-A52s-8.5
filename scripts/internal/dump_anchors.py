#!/usr/bin/env python3
# Copyright (c) 2025 Salvo Giangreco
# SPDX-License-Identifier: GPL-3.0-or-later

# Copies the smali that the a52sxq patches anchor on out of a decoded donor work dir, so the anchors can be
# re-derived without downloading the multi-hundred-megabyte donor smali dump artifact.
#
# Usage: dump_anchors.py <output dir>   (needs APKTOOL_DIR in the environment)

import glob
import os
import sys

MAX_FILE = 1 << 20        # skip single files above 1 MiB when copying
MAX_TOTAL = 48 << 20      # and stop copying at 48 MiB in total

# partition, apk/jar (as the modules pass it to DECODE_APK), queries
#   paths: exact smali paths below a smali_classesN dir
#   globs: globs below a smali_classesN dir
#   grep:  tokens; every file containing one is copied and listed with its hit count
TARGETS = [
    ("system_ext", "priv-app/SystemUI/SystemUI.apk", {
        "paths": [
            "com/android/systemui/doze/AODScreenBrightness.smali",
            "com/android/systemui/facewidget/plugin/FaceWidgetContainerWrapper.smali",
            "com/android/systemui/statusbar/phone/ongoingactivity/OngoingActivityController.smali",
        ],
        "globs": [
            "com/android/systemui/media/colorfulwave/**/*.smali",
            "com/android/systemui/statusbar/phone/ongoingactivity/**/*.smali",
        ],
        "grep": [
            "setPorterDuffMode",
            "initCapsuleLayout",
            "setDarkAmounts",
            "updateDozeBrightness",
            "WaveTuning",
            "stepX",
        ],
    }),
    ("system", "system/priv-app/TouchWizHome_2017/TouchWizHome_2017.apk", {
        "paths": [],
        "globs": [],
        "grep": ["setPorterDuffMode"],
    }),
    ("system", "system/framework/services.jar", {
        "paths": [
            "com/android/server/NandswapManager.smali",
            "com/android/server/locksettings/LockSettingsService.smali",
        ],
        "globs": [],
        "grep": ["schedNextLimitReset", "unlockCeStorage"],
    }),
    ("system", "system/priv-app/SecSettings/SecSettings.apk", {
        "paths": [],
        "globs": [
            "com/samsung/android/knox/hdm/*.smali",
            "com/samsung/android/knox/ddar/*.smali",
        ],
        "grep": ["getHdmVersion"],
    }),
]


def apktool_root(part, apk):
    return os.path.join(os.environ["APKTOOL_DIR"], part, apk[len("system/"):] if apk.startswith("system/") else apk)


def smali_dirs(root):
    return sorted(d for d in glob.glob(os.path.join(root, "smali*")) if os.path.isdir(d))


def read(path):
    with open(path, encoding="utf-8", errors="replace") as f:
        return f.read()


def main():
    if len(sys.argv) != 2:
        sys.exit("usage: dump_anchors.py <output dir>")
    out = os.path.abspath(sys.argv[1])
    os.makedirs(out, exist_ok=True)

    manifest = []
    copied = {}
    total = 0

    for part, apk, query in TARGETS:
        root = apktool_root(part, apk)
        manifest.append("")
        manifest.append("== %s %s" % (part, apk))
        manifest.append("   decoded: %s" % root)
        if not os.path.isdir(root):
            manifest.append("   NOT DECODED")
            continue
        dirs = smali_dirs(root)
        manifest.append("   smali dirs: %s" % ", ".join(os.path.basename(d) for d in dirs))

        hits = []          # (reason, path)
        for rel in query["paths"]:
            found = [os.path.join(d, rel) for d in dirs if os.path.isfile(os.path.join(d, rel))]
            if found:
                hits += [("path", f) for f in found]
            else:
                manifest.append("   MISSING path %s" % rel)
        for pattern in query["globs"]:
            found = []
            for d in dirs:
                found += glob.glob(os.path.join(d, pattern), recursive=True)
            found = sorted(set(f for f in found if os.path.isfile(f)))
            if not found:
                manifest.append("   MISSING glob %s" % pattern)
            hits += [("glob:" + pattern, f) for f in found]

        if query["grep"]:
            scanned = 0
            for d in dirs:
                for dirpath, _dirnames, filenames in os.walk(d):
                    for name in filenames:
                        if not name.endswith(".smali"):
                            continue
                        path = os.path.join(dirpath, name)
                        scanned += 1
                        try:
                            text = read(path)
                        except OSError as e:
                            manifest.append("   READ ERROR %s: %s" % (path, e))
                            continue
                        found = [t for t in query["grep"] if t in text]
                        if found:
                            hits.append(("grep:" + ",".join(found), path))
                            manifest.append("   grep %-40s %s (%s)" % (
                                ",".join("%s x%d" % (t, text.count(t)) for t in found),
                                os.path.relpath(path, root), os.path.getsize(path)))
            manifest.append("   scanned %d smali files" % scanned)

        manifest.append("   %d matching files" % len(set(p for _r, p in hits)))
        for reason, path in sorted(set(hits), key=lambda h: h[1]):
            rel = os.path.relpath(path, root)
            if path in copied:
                continue
            size = os.path.getsize(path)
            if size > MAX_FILE or total + size > MAX_TOTAL:
                manifest.append("   SKIPPED (size) %s (%d bytes)" % (rel, size))
                continue
            dst = os.path.join(out, part, os.path.basename(apk), rel)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(path, "rb") as src, open(dst, "wb") as dstf:
                dstf.write(src.read())
            copied[path] = rel
            total += size
            manifest.append("   copied %-40s %s (%d bytes)" % (reason, rel, size))

    manifest.append("")
    manifest.append("total copied: %d bytes in %d files" % (total, len(copied)))

    with open(os.path.join(out, "MANIFEST.txt"), "w", encoding="utf-8") as f:
        f.write("\n".join(manifest) + "\n")
    print("\n".join(manifest))


if __name__ == "__main__":
    main()
