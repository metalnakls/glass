"""Run offscreen production paths before signing either configuration."""
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
# Use exact test identities. SwiftPM can exit successfully for a filter matching zero tests.
REQUIRED = (
    "LibraryLifecycleTests/flingAndClose",
    "TorrentHeaderContinuityTests/immediateHandoff",
    "TorrentNativeListTests/liveHeaderSpacing",
    "TorrentArtworkPreloaderTests/busyFrame",
    "TorrentArtworkSurfaceSizingTests/scrollHandoff",
    "TorrentInspectorCacheTests/telemetryKeepsLayoutAndRefreshesActions",
    "CompletionNotificationTests/fastScrollBatchesOnlyAdjacentVisibilityEvents",
    "RemoteAppModelTests/overlappingFileReads",
    "RemoteAppModelTests/idleDelta",
)


def verify(directory):
    passed = set()
    # SwiftPM may write separate XCTest and Swift Testing reports.
    for path in directory.glob("*.xml"):
        if not path.stat().st_size:
            continue
        for case in ET.parse(path).iter("testcase"):
            if any(case.find(tag) is not None for tag in ("failure", "error", "skipped")):
                raise SystemExit(f"Required regression did not pass: {case.attrib}")
            suite = case.attrib["classname"].split(".")[-1]
            passed.add(suite + "/" + case.attrib["name"].split("(")[0])
    missing = set(REQUIRED) - passed
    if missing:
        raise SystemExit("Missing required regressions: " + ", ".join(sorted(missing)))


def main(configuration):
    if configuration not in ("debug", "release"):
        raise SystemExit("Expected debug or release")
    if not (ROOT / ".build").exists():
        build = ROOT / ".build"
        build.mkdir()
        subprocess.run(["tmutil", "addexclusion", str(build)], check=True)
        status = subprocess.check_output(["tmutil", "isexcluded", str(build)], text=True)
        if "[Excluded]" not in status:
            raise SystemExit("Unable to verify build exclusion")
    pattern = "|".join(re.escape(name) + r"\(" for name in REQUIRED)
    with tempfile.TemporaryDirectory(prefix="regressions-", dir=ROOT / ".build") as directory:
        report = Path(directory) / "results.xml"
        result = subprocess.run([
            "swift", "test", "--package-path", str(ROOT), "--disable-sandbox",
            "--configuration", configuration, "--no-parallel", "--jobs", "2",
            "--filter", pattern, "--xunit-output", str(report),
        ])
        if result.returncode:
            raise SystemExit(result.returncode)
        verify(report.parent)
    print(f"Verified {len(REQUIRED)} required Glass regressions ({configuration})")


if __name__ == "__main__":
    main(sys.argv[1])
