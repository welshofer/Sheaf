#!/usr/bin/env python3
"""Prepare/run a live Mac PDF component probe using generated files only.

No library, sync, credentials, or normal Sheaf preferences are opened. The probe
links production services but instantiates only the PDF controller/diagnostics.
For a control run, do not inspect its accessibility hierarchy while a PDF is open.
"""
import argparse
import datetime
import hashlib
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import time
import uuid

from make_performance_fixtures import generate


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--condition", choices=["control", "accessibility"], default="control")
    parser.add_argument("--cycles", type=int, choices=range(1, 11), default=3)
    parser.add_argument("--backend", choices=["native"], default="native")
    parser.add_argument("--layouts", choices=["all", "singlePage"], default="all")
    parser.add_argument("--dwell-seconds", type=int, choices=range(1, 31), default=5)
    parser.add_argument("--leaks", action="store_true", help="Save baseline/final live leak snapshots")
    options = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("Run on an unlocked Mac with Xcode selected.")
    repo = Path(__file__).resolve().parents[1]
    root = repo / "DerivedData/PDFWindowProbes" / (
        datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%dT%H%M%SZ") + "-" + uuid.uuid4().hex[:8])
    root.mkdir(parents=True)
    root.chmod(0o700)
    def inventory():
        # Rediscover membership as well as bytes: additions/removals during a
        # build must invalidate provenance just as edits do.
        inputs = sorted(set([*repo.glob("App/Services/*.swift"), *repo.glob("Shared/*.swift"),
                             *sorted(repo.glob("App/Models/*.swift")), repo / "Tests/Performance/PDFWindowProbe.swift",
                             *repo.glob("Sources/**/*.swift"), repo / "Package.swift",
                             *repo.glob("Package.resolved"), Path(__file__).resolve(),
                             repo / "Scripts/make_performance_fixtures.py"]))
        return {str(path.relative_to(repo)): hashlib.sha256(path.read_bytes()).hexdigest() for path in inputs}

    sources = inventory()
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
    print("Preparing:", root, flush=True)
    fixtures = generate(root / "Fixtures")
    app = root / "Sheaf PDF Window Probe.app"
    binary = app / "Contents/MacOS/PDFWindowProbe"
    binary.parent.mkdir(parents=True)
    identifier = "org.example.Sheaf.PDFWindowProbe.run" + uuid.uuid4().hex[:12]
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier, "CFBundleExecutable": binary.name,
        "CFBundleName": "Sheaf PDF Window Probe", "CFBundlePackageType": "APPL",
        "LSMinimumSystemVersion": "26.0", "NSHighResolutionCapable": True}))
    with (root / "build.log").open("w") as log:
        subprocess.run(["swift", "build"], cwd=repo, stdout=log, stderr=subprocess.STDOUT, check=True)
        build = Path(subprocess.check_output(["swift", "build", "--show-bin-path"], cwd=repo, text=True).strip())
        if (build / "Modules").is_dir():
            core = ["-I", str(build / "Modules"), *map(str, sorted((build / "SheafCore.build").glob("*.swift.o")))]
        else:
            core = ["-I", str(build), str(build / "SheafCore.o")]
        compiled = [*sorted(repo.glob("App/Services/*.swift")), *sorted(repo.glob("Shared/*.swift")),
                    *sorted(repo.glob("App/Models/*.swift")), repo / "Tests/Performance/PDFWindowProbe.swift"]
        subprocess.run(["xcrun", "swiftc", "-swift-version", "6", "-strict-concurrency=complete",
                        "-parse-as-library", "-Onone", "-g", "-module-name", "Sheaf", *core,
                        *map(str, compiled), "-o", str(binary)], cwd=repo,
                       stdout=log, stderr=subprocess.STDOUT, check=True)
    # Lab-only debugging; no system debugger-policy or normal app changes.
    entitlements = root / "probe.entitlements"
    entitlements.write_bytes(plistlib.dumps({"com.apple.security.get-task-allow": True}))
    subprocess.run(["codesign", "--force", "--sign", "-", "--entitlements", str(entitlements), str(app)], check=True)
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(app)], check=True)
    if sources != inventory() or revision != subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip():
        raise RuntimeError("Source changed during preparation; do not use this candidate")
    output = root / "Observations"
    output.mkdir()
    manifest = {"sourceRevision": revision, "sourceFilesSHA256": sources, "fixtures": fixtures,
                "condition": options.condition, "cycles": options.cycles, "bundleID": identifier,
                "backend": options.backend, "layouts": options.layouts, "dwellSeconds": options.dwell_seconds,
                "leakSnapshotsRequested": options.leaks,
                "application": str(app), "configuration": "Debug component probe",
                "binaryUUID": subprocess.check_output(["xcrun", "dwarfdump", "--uuid", str(binary)], text=True).strip(),
                "os": subprocess.check_output(["sw_vers"], text=True).strip(),
                "hardwareModel": subprocess.check_output(["sysctl", "-n", "hw.model"], text=True).strip(),
                "excluded": ["library", "full PDFPreview containment", "contact sheet", "indexing", "sync", "real documents"],
                "productAcceptance": False}
    # Avoid embedding inherited credentials in profiler process-launch metadata.
    environment = {key: os.environ[key] for key in ["HOME", "USER", "LOGNAME", "TMPDIR"] if key in os.environ}
    environment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
    with (root / "process.log").open("w") as log:
        manifest["launchedAtUTC"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
        process = subprocess.Popen([str(binary), str(root / "Fixtures"), str(output), str(options.cycles), options.condition,
                                    options.backend, options.layouts, str(options.dwell_seconds)],
                                   cwd=root, env=environment, stdout=log, stderr=subprocess.STDOUT)
        result = None
        snapshots = []
        try:
            manifest["pid"] = process.pid
            (root / "run.json").write_text(json.dumps(manifest, indent=2) + "\n")
            print("Running PID:", process.pid, flush=True)
            print("Events:", output / "events.jsonl", flush=True)
            print("Do not inspect the control process through accessibility tools while a PDF is open.", flush=True)
            deadline = time.monotonic() + options.cycles * (18 * options.dwell_seconds + 100) + 120
            observed = set()
            while process.poll() is None:
                if time.monotonic() >= deadline:
                    raise subprocess.TimeoutExpired(process.args, deadline)
                events = output / "events.jsonl"
                if options.leaks and events.exists():
                    # The file is intentionally small. Ignore a partially written last row.
                    lines = events.read_bytes().splitlines(keepends=True)
                    if lines and lines[-1].endswith(b"\n"):
                        row = json.loads(lines[-1])
                        stage = row.get("stage")
                        if stage in ["baseline", "final-hold"] and stage not in observed:
                            observed.add(stage)
                            started = datetime.datetime.now(datetime.timezone.utc).isoformat()
                            with (root / ("leaks-" + stage + ".txt")).open("w") as report:
                                try:
                                    scan = subprocess.run(["leaks", str(process.pid)], stdout=report,
                                                          stderr=subprocess.STDOUT, timeout=15)
                                    scan_result = {"exitCode": scan.returncode, "timedOut": False}
                                except subprocess.TimeoutExpired:
                                    scan_result = {"exitCode": None, "timedOut": True}
                            snapshots.append({"stage": stage, "startedUTC": started,
                                              "endedUTC": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                                              **scan_result})
                time.sleep(0.2)
            result = process.returncode
        except KeyboardInterrupt:
            result = 130
        except subprocess.TimeoutExpired:
            result = 124
        finally:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill(); process.wait()
            manifest["exitCode"] = result if result is not None else process.returncode
            manifest["leakSnapshots"] = snapshots
            (root / "run.json").write_text(json.dumps(manifest, indent=2) + "\n")
        raise SystemExit(result)


if __name__ == "__main__":
    main()
