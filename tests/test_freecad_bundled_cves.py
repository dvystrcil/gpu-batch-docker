"""The freecad stage replaces the AppImage's vulnerable bundled packages (homelab#2544).

FreeCAD's AppImage bundles its own Python. In 26.3 (and its main branch on
2026-12-18) that bundle carries 7 critical CVEs no FreeCAD release fixes yet:

  * pillow 12.3.0: CVE-2026-112393, -112398, -112403, -112900, -96639 (fixed in 13.0.0)
  * certifi 2026.6.17, vendored inside pip 26.2.1: CVE-2026-144304
    (fixed in certifi 2026.10.18; pip 26.3.1 vendors 2026.10.23)
  * the Rust `zip` 8.6.0 crate inside py-rattler 0.25.0: CVE-2026-115905.
    py-rattler is the conda solver's backend. Headless FreeCAD never runs
    conda, and nothing else in the bundle imports it, so the stage removes it.

ai/fc-convert is built FROM this image, so it inherits the fix.

These tests keep the overlay from being lost or downgraded in a FreeCAD
bump. The compose harness (tests/compose) proves the built image really
imports the pinned pillow and has no rattler.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
DOCKERFILE = (ROOT / "Dockerfile").read_text()

# The lowest version that clears the criticals above. Raise, never lower.
FLOORS = {"FREECAD_PILLOW_VERSION": "13.0.0", "FREECAD_PIP_VERSION": "26.3.1"}


def _freecad_stage() -> str:
    m = re.search(r"^FROM \S+ AS freecad\n(.*?)(?=^FROM |\Z)", DOCKERFILE, re.M | re.S)
    assert m, "no freecad stage"
    return m.group(1)


def _arg(stage: str, name: str) -> str:
    m = re.search(rf"^ARG {name}=(\S+)$", stage, re.M)
    assert m, f"freecad stage has no ARG {name}"
    return m.group(1)


def _v(s: str) -> tuple:
    return tuple(int(x) for x in s.split("."))


def test_overlay_versions_are_at_or_above_the_cve_floors():
    stage = _freecad_stage()
    for name, floor in FLOORS.items():
        assert _v(_arg(stage, name)) >= _v(floor), f"{name} below {floor}: the critical CVEs come back"


def test_every_overlay_wheel_is_sha256_pinned_and_installed_offline():
    stage = _freecad_stage()
    for pkg in ("PILLOW", "PIP"):
        assert re.fullmatch(r"[0-9a-f]{64}", _arg(stage, f"FREECAD_{pkg}_SHA256")), pkg
        assert re.search(rf"\$\{{FREECAD_{pkg}_SHA256\}}  /tmp/\$\w+\" \| sha256sum -c -", stage), \
            f"{pkg} wheel is not checked against its sha256"
    # --no-index: pip resolves nothing from the network, so only the checked wheels go in.
    assert re.search(r"/opt/freecad/usr/bin/python -m pip install --no-deps --no-index", stage)


def test_the_stage_removes_py_rattler_and_proves_it():
    stage = _freecad_stage()
    assert re.search(r"pip uninstall -y [^;]*\bpy-rattler\b", stage)
    assert "! /opt/freecad/usr/bin/python -c 'import rattler'" in stage


def test_the_overlay_runs_after_the_appimage_is_extracted():
    stage = _freecad_stage()
    assert stage.index("mv /tmp/squashfs-root /opt/freecad") < stage.index("pip install --no-deps --no-index")
