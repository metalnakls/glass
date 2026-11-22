#!/usr/bin/env python3
"""Exercise the signed Debug startup path against an isolated launchd job."""
import argparse
import os
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile
import time

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--adhoc", action="store_true", help="use distribution-style signatures")
args = parser.parse_args()
root = Path(__file__).resolve().parents[1]
product = root / ".build/Xcode/Build/Products/Debug/Glass.app"
identifier = "tsmc.glass.recovery-unsigned" if args.adhoc else "tsmc.glass.recovery-probe"
label = identifier + ".downloads"
domain = f"gui/{os.getuid()}"
job = f"{domain}/{label}"
identity = "-" if args.adhoc else (root / ".signing-identity").read_text().strip()


def run(*command):
    subprocess.run(command, check=True)


def job_state():
    return subprocess.run(["launchctl", "print", job], capture_output=True, text=True)


def running_pid():
    deadline = time.monotonic() + 15
    while time.monotonic() < deadline:
        output = job_state().stdout
        pid = re.search(r"^\s*pid = (\d+)$", output, re.MULTILINE)
        if pid and "state = running" in output:
            return int(pid[1])
        time.sleep(.2)
    raise AssertionError(f"{label} did not start")


def update_plist(path, **values):
    contents = plistlib.loads(path.read_bytes())
    contents.update(values)
    path.write_bytes(plistlib.dumps(contents))


assert job_state().returncode == 113, "The test job is already in use"
with tempfile.TemporaryDirectory(prefix="glass-startup-") as tmp, tempfile.TemporaryDirectory(
    prefix="Glass worker test ", dir=Path.home() / "Downloads"
) as downloads:
    run("tmutil", "addexclusion", tmp)
    assert "[Excluded]" in subprocess.check_output(["tmutil", "isexcluded", tmp], text=True)
    app = Path(tmp) / "Fixture.app"
    run("cp", "-cR", product, app)
    executable = app / "Contents/MacOS/Glass"
    assert b"--check-worker-startup" in executable.read_bytes(), "Build the Debug app first"
    worker = app / "Contents/Library/LoginItems/GlassWorker.app"
    update_plist(app / "Contents/Info.plist", CFBundleIdentifier=identifier)
    update_plist(worker / "Contents/Info.plist", CFBundleIdentifier=identifier + ".worker")
    agent = app / "Contents/Library/LaunchAgents/tsmc.glass.downloads.plist"
    agent = agent.rename(agent.with_name(label + ".plist"))
    arguments = ["GlassWorker", "--background-worker-directory", downloads]
    update_plist(agent, Label=label, ProgramArguments=arguments)
    for bundle, entitlements in [(worker, "Apps/GlassWorker/GlassWorker.entitlements"),
                                 (app, "Resources/Glass.entitlements")]:
        run("codesign", "--force", "--sign", identity, "--entitlements", root / entitlements, bundle)

    def startup(enabled):
        run(executable, "--check-worker-startup", "-GlassBackground.launchAgentInstalled", "YES",
            "-GlassBackground.enabled", "YES" if enabled else "NO")

    try:
        # Start with the same kind of manually bootstrapped job as the installer.
        legacy = Path(tmp) / (label + ".plist")
        legacy.write_bytes(plistlib.dumps(dict(Label=label, KeepAlive=True, RunAtLoad=True,
            ProgramArguments=[str(worker / "Contents/MacOS/GlassWorker"), *arguments[1:]])))
        run("launchctl", "bootstrap", domain, legacy)
        first_pid = running_pid()
        startup(True)
        assert running_pid() == first_pid
        for attempt in range(2):
            run("launchctl", "bootout", job)
            startup(False)
            assert job_state().returncode == 113
            run("launchctl", "disable", job)
            try:
                startup(True)
                assert job_state().returncode == 113
            finally:
                run("launchctl", "enable", job)
            startup(True)
            pid = running_pid()
            title = f"Glass Recovery {attempt}"
            media = (title + ".mkv").encode()
            data = (b"d4:infod6:lengthi100e4:name" + str(len(media)).encode() + b":" + media
                    + b"12:piece lengthi16384e6:pieces20:" + b"0" * 20 + b"ee")
            source = Path(downloads) / "Unprocessed.torrent"
            target = Path(downloads) / (title + ".torrent")
            source.write_bytes(data)
            os.utime(source, (time.time() - 5,) * 2)
            deadline = time.monotonic() + 45
            while not target.exists() and time.monotonic() < deadline:
                time.sleep(.2)
            assert target.read_bytes() == data and not source.exists()
            startup(True)
            assert running_pid() == pid
    finally:
        run(executable, "--remove-background-launch-agent")
        if job_state().returncode == 0:
            run("launchctl", "bootout", job)
    assert job_state().returncode == 113
    print("Recovered twice, preserved both off switches and healthy PIDs, and verified both renames.")
