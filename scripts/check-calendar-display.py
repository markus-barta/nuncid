#!/usr/bin/env python3
"""Verify the complete immutable INSPR presentation bundle on every build."""
import hashlib
import json
from pathlib import Path
import subprocess

ROOT = Path(__file__).resolve().parent.parent
REVISION = "01b3080948c21899cbbacbfa3447da6799af1b56"
CONFIG_SHA256 = "bf6aa144cd73dc97dc941f0f0914138b04ae0a28fbead5123465b15b1f2a2fd9"
MANIFEST_SHA256 = "d4dcb8c05d0fcad7d60183156166c5a30f21e6abc1ac0c274ee3e0791e5ea912"
BUNDLE = Path("Sources/Nuncid/Resources/VersioningBundle")


def verify(root=ROOT):
    bundle = root / BUNDLE
    assert bundle.is_dir() and not bundle.is_symlink(), "Bundle must be a regular directory"
    manifest_path = bundle / "manifest.json"
    assert manifest_path.is_file() and not manifest_path.is_symlink(), "Missing regular manifest"
    data = manifest_path.read_bytes()
    assert hashlib.sha256(data).hexdigest() == MANIFEST_SHA256, "Manifest pin mismatch"
    manifest = json.loads(data)
    assert manifest["repository"] == "inspr-at/inspr" and manifest["revision"] == REVISION
    assert manifest["expectedConfigSha256"] == CONFIG_SHA256
    assert manifest["schema"] == "inspr.calver-display.v3"
    expected = {entry["outputPath"] for entry in manifest["files"]} | {"manifest.json"}
    assert {path.name for path in bundle.iterdir()} == expected, "Bundle file set mismatch"
    tracked = set(subprocess.check_output(
        ["git", "-C", str(root), "ls-files", "-z", "--", str(BUNDLE)]
    ).decode().rstrip("\0").split("\0"))
    assert tracked == {str(BUNDLE / name) for name in expected}, "Bundle must be entirely tracked"
    for entry in manifest["files"]:
        name = entry["outputPath"]
        assert Path(name).name == name, "Unsafe bundle filename"
        path = bundle / name
        assert path.is_file() and not path.is_symlink(), "Payload must be a regular file"
        payload = path.read_bytes()
        assert len(payload) == entry["size"] and hashlib.sha256(payload).hexdigest() == entry["sha256"], "Payload digest mismatch"
    labels = json.loads((bundle / "schemes.json").read_bytes())
    assert labels["current"] == "inspr-calver-3" and "inspr-calendar-v2" in labels["deprecated"]
    assert hashlib.sha256((bundle / "display.json").read_bytes()).hexdigest() == CONFIG_SHA256


if __name__ == "__main__":
    verify()
    print("Pinned INSPR presentation bundle verified")
