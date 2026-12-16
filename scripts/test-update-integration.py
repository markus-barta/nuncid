#!/usr/bin/env python3
"""Run real Sparkle rejection/install/relaunch only on an isolated CI Mac."""
import base64
import functools
import hashlib
import http.server
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import threading
import time
import uuid
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parent.parent
if os.environ.get("CI") != "true" or not __debug__:
    raise SystemExit("Run only on CI with assertions enabled, never on the operator's displays")
SIGN = ROOT / ".build/artifacts/sparkle/Sparkle/bin/sign_update"
SEED = base64.b64encode(bytes.fromhex("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60")).decode()
PUBLIC = base64.b64encode(bytes.fromhex("d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a")).decode()
NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", NS)


class QuietHandler(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *_args):
        pass


def sign(path):
    return subprocess.check_output([str(SIGN), "--ed-key-file", "-", "-p", str(path)], input=SEED, text=True).strip()


def wait_for_quit_install(process, installed, identifier):
    exit_status = process.wait(timeout=15)
    assert exit_status == 0, "Normal quit did not succeed"
    for _ in range(300):
        try:
            info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
        except FileNotFoundError:
            pass  # The bundle may be between moves.
        else:
            assert info["CFBundleIdentifier"] == identifier
            if info["CFBundleVersion"] == "2":
                subprocess.run(["codesign", "--verify", "--deep", "--strict", str(installed)], check=True)
                return time.monotonic()
        time.sleep(0.1)
    raise AssertionError("Sparkle did not install build 2 after normal quit")


def verify_later_launch(installed, output, installed_at):
    # Observe the quit fixture while the other two update cycles run.
    time.sleep(max(0, installed_at + 5 - time.monotonic()))
    assert output.read_text() == "quitting-with-update", "Unexpected relaunch after normal quit"
    subprocess.run([str(installed / "Contents/MacOS/Nuncid"), "--reopen-after-quit-probe"],
                   check=True, timeout=15)
    assert output.read_text() == "installed;preferences-preserved"
    print("Normal quit installed signed build 2 without a relaunch during observation, later launch preserved preferences")


def verify_agent_loss(process, installed, identifier, output, started, old_hash):
    # The helper was inside this randomized, signed CI bundle. A missing
    # stage by itself would also pass on unrelated installer failures.
    assert process.wait(timeout=15) == 0, "Interrupted fixture did not quit cleanly"
    installer = (installed / "Contents/Frameworks/Sparkle.framework/Versions/Current/Autoupdate").resolve(strict=True)
    assert installer.is_relative_to(installed.resolve(strict=True))
    diagnostic = "Agent connection invalidated before installation began"
    predicate = f"processImagePath == {json.dumps(str(installer))} AND eventMessage CONTAINS {json.dumps(diagnostic)}"
    deadline = time.monotonic() + 15
    while True:
        evidence = subprocess.run(["/usr/bin/log", "show", "--style", "ndjson", "--start", started,
                                   "--predicate", predicate], capture_output=True, timeout=15, check=True)
        matches = []
        for line in evidence.stdout.splitlines():
            if not line.startswith(b"{"):
                continue
            row = json.loads(line)
            if row.get("processImagePath") == str(installer) and diagnostic in (row.get("eventMessage") or ""):
                matches.append(row.get("processID"))
        if matches:
            assert len(matches) == 1 and isinstance(matches[0], int)
            break
        if time.monotonic() >= deadline:
            raise AssertionError("Missing Sparkle agent-loss diagnostic for this fixture")
        time.sleep(0.25)

    info = plistlib.loads((installed / "Contents/Info.plist").read_bytes())
    assert info["CFBundleIdentifier"] == identifier and info["CFBundleVersion"] == "1"
    executable = installed / "Contents/MacOS/Nuncid"
    assert hashlib.sha256(executable.read_bytes()).digest() == old_hash
    subprocess.run(["codesign", "--verify", "--deep", "--strict", str(installed)], check=True)
    assert output.read_text() == "interrupted-stage-cleared"
    subprocess.run([str(executable), "--check-after-interruption-probe"], timeout=15, check=True)
    assert output.read_text() == "interrupted-preferences-preserved"
    print("Agent loss before installation cleared the fixture stage and preserved signed build 1 and preferences")


def fixture(mode):
    name, expected = {
        "reject": ("rejection", "rejected;installed-app-preserved"),
        "restart": ("upgrade", "installed;preferences-preserved"),
        "quit": ("quit", "quitting-with-update"),
        "interrupt": ("interrupt", "interrupted-stage-cleared"),
    }[mode]
    expect_failure = mode == "reject"
    # Keep test bundles out of Trash (AppCleaner may watch it). CI disposes of
    # its isolated machine; no local app or preference domain is touched.
    root = Path(tempfile.mkdtemp(prefix="nuncid-update-integration-"))
    (root / "download").mkdir()
    identifier = "at.markusbarta.nuncid.update-fixture." + uuid.uuid4().hex
    output = root / "result.txt"
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), functools.partial(QuietHandler, directory=str(root / "download")))
    threading.Thread(target=server.serve_forever, daemon=True).start()
    base = f"http://127.0.0.1:{server.server_port}"
    installed = root / "installed/Nuncid.app"
    target = root / "target/Nuncid.app"
    for app, build in [(installed, "1"), (target, "2")]:
        subprocess.run(["ditto", str(ROOT / "dist/Nuncid.app"), str(app)], check=True)
        path = app / "Contents/Info.plist"
        data = plistlib.loads(path.read_bytes())
        data.update(CFBundleIdentifier=identifier, CFBundleVersion=build,
                    SUPublicEDKey=PUBLIC, SUFeedURL=base + "/appcast.xml",
                    SURequireSignedFeed=True, SUVerifyUpdateBeforeExtraction=True,
                    NuncidProbeResultPath=str(output), NuncidProbeExpectsFailure=expect_failure,
                    NuncidProbeNormalQuit=mode == "quit",
                    NuncidProbeInterruptStage=mode == "interrupt",
                    SUEnableAutomaticChecks=True, SUAutomaticallyUpdate=True, SUAllowsAutomaticUpdates=True)
        if build == "2":
            data.update(NuncidVersionScheme="inspr-calver-3", NuncidCanonicalVersion="991231235959.0.0", NuncidReleaseSequence=9999)
        path.write_bytes(plistlib.dumps(data))
        subprocess.run(["codesign", "--force", "--sign", "-", "--requirements", f'=designated => identifier "{identifier}"', str(app)], check=True)
    archive = root / "download/Nuncid-fixture.zip"
    subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", str(target), str(archive)], check=True)
    signature = sign(archive)
    if expect_failure:
        with archive.open("ab") as stream:
            stream.write(b"tampered-after-signing")
    rss = ET.Element("rss", version="2.0")
    item = ET.SubElement(ET.SubElement(rss, "channel"), "item")
    ET.SubElement(item, "title").text = "Synthetic CI upgrade fixture"
    ET.SubElement(item, f"{{{NS}}}version").text = "2"
    ET.SubElement(item, f"{{{NS}}}shortVersionString").text = "991231235959.0.0"
    ET.SubElement(item, "description").text = "\n".join([
        "<!-- nuncid-release-metadata", "version-scheme: inspr-calver-3", "version: 991231235959.0.0",
        "release-channel: stable", "release-sequence: 9999", "-->"])
    ET.SubElement(item, "enclosure", {"url": base + "/Nuncid-fixture.zip", "type": "application/octet-stream",
                                    "length": str(archive.stat().st_size), f"{{{NS}}}edSignature": signature})
    feed = root / "download/appcast.xml"
    feed.write_bytes(ET.tostring(rss, encoding="utf-8", xml_declaration=True) + b"\n")
    sign(feed)
    log_path = ROOT / ".build" / f"update-{name}.log"
    with log_path.open("w") as log:
        if mode == "interrupt":
            started = time.strftime("%Y-%m-%d %H:%M:%S")
            old_hash = hashlib.sha256((installed / "Contents/MacOS/Nuncid").read_bytes()).digest()
        process = subprocess.Popen([str(installed / "Contents/MacOS/Nuncid")], stdout=log, stderr=log)
        try:
            observed = ""
            for _ in range(120):
                if output.exists():
                    observed = output.read_text()
                    if observed == expected:
                        break
                    if observed not in ["", "ready;waiting-for-user"]:
                        raise AssertionError(f"Sparkle integration: {observed}; inspect {log_path}")
                time.sleep(1)
            assert observed == expected, f"Sparkle integration timed out: {observed}; inspect {log_path}"
            if mode == "interrupt":
                return verify_agent_loss(process, installed, identifier, output, started, old_hash)
            if mode == "quit":
                return installed, output, wait_for_quit_install(process, installed, identifier)
            installed_build = plistlib.loads((installed / "Contents/Info.plist").read_bytes())["CFBundleVersion"]
            assert installed_build == ("1" if expect_failure else "2")
            print(expected)
        finally:
            if process.poll() is None:
                process.terminate()
                process.wait(timeout=10)
            server.shutdown()


subprocess.run([str(ROOT / "scripts/package-app.sh"), "debug"], check=True)
preview = ROOT / ".build/update-settings.png"
# Only this run's fresh, complete PNG may satisfy the preview check.
with tempfile.TemporaryDirectory(dir=ROOT / ".build") as directory:
    home = Path(directory)
    (home / "Library/Preferences").mkdir(parents=True)
    target = home / preview.name
    isolated = {"HOME": directory, "CFFIXED_USER_HOME": directory, "PATH": "/usr/bin:/bin"}
    with subprocess.Popen([str(ROOT / ".build/debug/Nuncid"), "--settings-updates-probe",
                           "--settings-capture-probe", str(target)], env=isolated,
                          stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL) as process:
        try:
            for _ in range(50):
                if target.is_file() or process.poll() is not None:
                    break
                time.sleep(0.2)
            png = target.read_bytes() if target.is_file() else b""
            if not (png.startswith(b"\x89PNG\r\n\x1a\n") and png.endswith(b"IEND\xaeB\x60\x82")):
                raise AssertionError("Updates settings preview failed")
            target.replace(preview)
        finally:
            if process.poll() is None:
                process.terminate()
            process.wait(timeout=10)


def exercise_updates():
    quit_install = fixture("quit")
    fixture("reject")
    fixture("restart")
    if os.environ.get("GITHUB_ACTIONS") == "true":
        assert os.environ.get("RUNNER_ENVIRONMENT") == "github-hosted", "Stage interruption requires a disposable runner"
        fixture("interrupt")
    verify_later_launch(*quit_install)


if "--build-release" in sys.argv[1:]:
    # The debug fixture is fully packaged. Compile into .build/release while
    # Sparkle installs temporary copies. Only the later packaging step can
    # replace dist/Nuncid.app, after both the build and update checks pass.
    sdk = subprocess.check_output([ROOT / "scripts/select-swift-sdk.sh"], text=True).strip()
    command = ["swift", "build", "-c", "release", "-Xswiftc", "-warnings-as-errors"]
    if sdk:
        command.extend(["--sdk", sdk])
    with subprocess.Popen(command, cwd=ROOT) as build:
        exercise_updates()
        status = build.wait()
        if status:
            raise subprocess.CalledProcessError(status, command)
    binary = (ROOT / ".build/release/Nuncid").read_bytes()
    if b"_colorSchemeContrast" in binary or b"--overlay-contrast-probe" in binary:
        raise AssertionError("Debug contrast override reached the release executable")
    print("Release executable excludes the preview contrast override")
    if b"NuncidProbeInterruptStage" in binary or b"--check-after-interruption-probe" in binary:
        raise AssertionError("Debug-only stage interruption fixture reached the release executable")
    print("Release executable excludes the stage interruption fixture")
else:
    exercise_updates()
print("Real Sparkle signature rejection, staging, user-triggered install, relaunch and preference preservation passed")
