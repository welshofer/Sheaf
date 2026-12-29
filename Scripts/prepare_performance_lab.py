#!/usr/bin/env python3
"""Build a separate sandboxed Mac profiling app with no cloud/network entitlements.

Does not launch, import into, reset, or change preferences of the normal Sheaf app.
Each invocation creates a new app identity and retained run directory.
"""
import argparse
import datetime
import hashlib
import json
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import uuid

from make_performance_fixtures import generate


def run(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def output(*args):
    return subprocess.check_output(args).decode().strip()


def source_inventory(repo):
    # Include untracked compile inputs, but never library data or unrelated files.
    paths = subprocess.check_output([
        "git", "-C", str(repo), "ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
        "App", "Shared", "Sources", "Config", "Sheaf.xcodeproj", "Package.swift", "Package.resolved",
        "Scripts/generate_project.py", "Scripts/make_performance_fixtures.py", "Scripts/prepare_performance_lab.py",
    ]).decode().split("\0")
    return {path: hashlib.sha256((repo / path).read_bytes()).hexdigest()
            for path in sorted(set(paths)) if path and (repo / path).is_file()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--allow-debugger", action="store_true",
                        help="Allow Instruments/debugger attachment to this disposable lab only; never distribute it")
    options = parser.parse_args()
    if sys.platform != "darwin":
        raise SystemExit("Run on a Mac with Xcode selected.")
    repo = Path(__file__).resolve().parents[1]
    token = uuid.uuid4().hex[:12]
    name = "Sheaf Performance Lab"
    identifier = "org.example.Sheaf.PerformanceLab.run" + token
    root = repo / "DerivedData" / "PerformanceLabs" / (
        datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + token)
    root.mkdir(parents=True, exist_ok=False)
    root.chmod(0o700)
    revision = output("git", "-C", str(repo), "rev-parse", "HEAD")
    sources = source_inventory(repo)
    print("Preparing", root, flush=True)
    with (root / "build.log").open("w") as log:
        run("xcodebuild", "-project", str(repo / "Sheaf.xcodeproj"), "-scheme", "Sheaf macOS",
            "-destination", "platform=macOS", "-derivedDataPath", str(root / "Build"),
            "SHEAF_BUNDLE_ID=" + identifier, "CODE_SIGNING_ALLOWED=NO", "build",
            cwd=repo, stdout=log, stderr=subprocess.STDOUT)
    app = root / (name + ".app")
    shutil.copytree(root / "Build/Build/Products/Debug/Sheaf.app", app, symlinks=True)
    info_path = app / "Contents/Info.plist"
    info = plistlib.loads(info_path.read_bytes())
    if info["CFBundleIdentifier"] != identifier:
        raise RuntimeError("Build did not use the isolated bundle identity")
    info["CFBundleDisplayName"] = name
    info["CFBundleName"] = name
    for key in ("NSUbiquitousContainers", "SheafAppGroupIdentifier"):
        info.pop(key, None)
    info_path.write_bytes(plistlib.dumps(info))
    profile = app / "Contents/embedded.provisionprofile"
    if profile.exists():
        profile.unlink()
    entitlements = {"com.apple.security.app-sandbox": True,
                    "com.apple.security.files.user-selected.read-write": True}
    if options.allow_debugger:
        entitlements["com.apple.security.get-task-allow"] = True
    entitlements_path = root / "lab.entitlements"
    entitlements_path.write_bytes(plistlib.dumps(entitlements))
    for dylib in (app / "Contents/MacOS").glob("*.dylib"):
        run("codesign", "--force", "--sign", "-", str(dylib), capture_output=True)
    run("codesign", "--force", "--sign", "-", "--entitlements", str(entitlements_path), str(app), capture_output=True)
    run("codesign", "--verify", "--deep", "--strict", str(app), capture_output=True)
    signed = subprocess.check_output(["codesign", "-d", "--entitlements", ":-", str(app)], stderr=subprocess.DEVNULL)
    if plistlib.loads(signed) != entitlements:
        raise RuntimeError("Lab signing does not match the isolated capability set")
    fixture_manifest = generate(root / "Fixtures")
    if sources != source_inventory(repo) or revision != output("git", "-C", str(repo), "rev-parse", "HEAD"):
        raise RuntimeError("Source changed during preparation; retained output is not an identified candidate")
    executable = app / "Contents/MacOS" / info["CFBundleExecutable"]
    debug_library = executable.with_suffix(".debug.dylib")
    debug_binary = debug_library if debug_library.exists() else executable
    manifest = {"sourceRevision": revision,
                "sourceFilesSHA256": sources,
                "configuration": "Debug", "bundleID": identifier, "application": str(app),
                "applicationDebugUUID": output("xcrun", "dwarfdump", "--uuid", str(debug_binary)),
                "entitlements": entitlements, "fixtures": fixture_manifest,
                "excludedScenarios": ["real document imports", "share extension"],
                "started": False, "acceptancePassed": False}
    (root / "run.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print("Prepared:", app)
    print("Verify the empty library and choose the folder of generated PDFs at", root / "Fixtures")
    print("Keep personal documents out of this Debug profiling build.")
    if options.allow_debugger:
        print("Debugger attachment is permitted for this lab only. Never distribute this bundle.")


if __name__ == "__main__":
    main()
