"""Exercise the release workflow offline with Python 3, PyYAML, Bash and jq."""

import hashlib
import json
import subprocess
import tempfile
from pathlib import Path

import yaml


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = yaml.safe_load((ROOT / ".github/workflows/windows.yml").read_text())
PACKAGE = WORKFLOW["env"]["PACKAGE"]
CHECKSUM = PACKAGE + ".sha256"
SCRIPT = WORKFLOW["jobs"]["release"]["steps"][-1]["run"]

# Simulate a live GitHub release. Any overwrite or unexpected call fails.
GH = """#!/usr/bin/env bash
set -eu
[[ $1 == release && $3 == --repo && $4 == example/project && $* != *--clobber* ]]
case "$2" in
    view) printf '%s' "$ASSETS" ;;
    download)
        [[ $5 == --pattern && $7 == --dir ]]
        mkdir -p "$8"
        cp "remote/$6" "$8/"
        ;;
    upload)
        [[ $5 == -- && $6 == v0 ]]
        shift 6
        for file; do
            [[ ! -e remote/${file##*/} ]] || exit 2
            cp "$file" remote
        done
        ;;
    *) exit 99 ;;
esac
"""


def checksum(data):
    return f"{hashlib.sha256(data).hexdigest()}  {PACKAGE}\n".encode()


def check(label, assets, *, error=None, starter=None):
    with tempfile.TemporaryDirectory(dir=ROOT / "tests") as directory:
        path = Path(directory)
        remote = path / "remote"
        remote.mkdir()
        (path / PACKAGE).write_bytes(b"new")
        (path / CHECKSUM).write_bytes(checksum(b"new"))
        metadata = []
        for name, data in assets.items():
            (remote / name).write_bytes(data)
            state = "starter" if name == starter else "uploaded"
            metadata.append({"name": name, "size": len(data), "state": state})

        stub = path / "gh"
        stub.write_text(GH)
        stub.chmod(0o755)
        result = subprocess.run(
            ["/bin/bash", "-c", SCRIPT], cwd=path, text=True, capture_output=True,
            env={"PATH": f"{path}:/usr/bin:/bin", "PACKAGE": PACKAGE, "RELEASE_TAG": "v0",
                 "GITHUB_REPOSITORY": "example/project", "ASSETS": json.dumps({"assets": metadata})},
        )
        actual = {file.name: file.read_bytes() for file in remote.iterdir()}
        if error:
            assert result.returncode and error in result.stderr, (label, result)
            assert actual == assets, label
        else:
            assert result.returncode == 0, (label, result)
            data = assets.get(PACKAGE, b"new")
            assert actual == {PACKAGE: data, CHECKSUM: checksum(data)}, label
        print("PASS", label)


if __name__ == "__main__":
    check("new release", {})
    check("retry", {PACKAGE: b"old", CHECKSUM: checksum(b"old")})
    check("ZIP only", {PACKAGE: b"old"})
    check("checksum only", {CHECKSUM: checksum(b"new")})
    check("different build", {CHECKSUM: checksum(b"old")}, error="differs from this build")
    check("wrong checksum", {PACKAGE: b"old", CHECKSUM: checksum(b"new")}, error="disagree")
    check("incomplete ZIP", {PACKAGE: b"", CHECKSUM: checksum(b"new")},
          starter=PACKAGE, error="Incomplete release asset")
    check("empty checksum", {PACKAGE: b"old", CHECKSUM: b""}, error="Incomplete release asset")
