"""Prepare a separate Flutter OHOS checkout without changing the upstream lockfile or Pub cache."""

import argparse
import json
import os
import shutil
import subprocess
from pathlib import Path
from urllib.parse import urlparse
from urllib.request import url2pathname

root = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser()
parser.add_argument("flutter", type=Path, help="Path to the OpenHarmony Flutter executable")
parser.add_argument("--offline", action="store_true")
args = parser.parse_args()
flutter = args.flutter.resolve(strict=True)
work = root / "build" / "ohos-workspace"
work.mkdir(parents=True, exist_ok=True)


def resolve():
    sdk = flutter.parent.parent
    dart = sdk / "bin/cache/dart-sdk/bin" / ("dart.exe" if os.name == "nt" else "dart")
    subprocess.run([dart, "pub", "get", *(["--offline"] if args.offline else [])],
                   cwd=work, env=dict(os.environ, FLUTTER_ROOT=str(sdk)), check=True)


# A fresh SDK needs sky_engine before the first direct Dart dependency resolution.
if not args.offline:
    subprocess.run([flutter, "precache", "--universal", "--ohos"], check=True)
else:
    subprocess.run([flutter, "--version"], check=True)
for name in ["pubspec.yaml", "pubspec.lock", "l10n.yaml", "analysis_options.yaml"]:
    shutil.copy2(root / name, work / name)
for name in ["lib", "assets", "ohos"]:
    shutil.copytree(root / name, work / name, dirs_exist_ok=True,
                    ignore=shutil.ignore_patterns("oh_modules", ".hvigor", ".idea", "build", "local.properties"))

# Resolve the locked packages before applying the two OHOS-only source fixes.
overrides = work / "pubspec_overrides.yaml"
overrides.unlink(missing_ok=True)
resolve()
config = json.loads((work / ".dart_tool/package_config.json").read_text("utf-8"))
packages = {p["name"]: Path(url2pathname(urlparse(p["rootUri"]).path)) for p in config["packages"]}
if "  ohos," not in (packages["flutter"] / "lib/src/foundation/platform.dart").read_text("utf-8"):
    raise SystemExit("Expected the OpenHarmony Flutter SDK.")
for name, source, before, after in [
    ("flutter_riverpod", "src/core.dart", "package:material_ui/material_ui.dart", "package:flutter/material.dart"),
    ("xterm2", "src/ui/shortcut/shortcuts.dart", "case TargetPlatform.android:",
     "case TargetPlatform.ohos:\n    case TargetPlatform.android:"),
]:
    target = work / "compat" / name
    target.mkdir(parents=True, exist_ok=True)
    for file in ["pubspec.yaml", "LICENSE"]:
        shutil.copy2(packages[name] / file, target / file)
    shutil.copytree(packages[name] / "lib", target / "lib", dirs_exist_ok=True)
    path = target / "lib" / source
    text = path.read_text("utf-8")
    if text.count(before) != 1:
        raise SystemExit(f"Review OHOS compatibility for {name} before building.")
    path.write_text(text.replace(before, after), encoding="utf-8")
overrides.write_text("dependency_overrides:\n  flutter_riverpod:\n    path: compat/flutter_riverpod\n"
                     "  xterm2:\n    path: compat/xterm2\n", encoding="utf-8")
resolve()
print(work)
