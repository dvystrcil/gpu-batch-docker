"""build.yaml: build each image once per change, and never pin a version flathub-bump moves.

compose-test's sidecar daemon starts empty every run. Without the Harbor layer
cache, every PR and then main again rebuilt every image from scratch (~7 min).

compose-test reads that cache with the plain docker driver and never writes it.
The docker-container driver (setup-buildx) needs --load, which streams each image
through the buildx client in the 512Mi ARC runner container: on PR #27 the
client hit 367 MiB on the freecad image and the kernel OOM-killed the runner
("lost communication"), three runs out of three. The build job writes the cache.
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
BUILD = (ROOT / ".github/workflows/build.yaml").read_text()
DOCKERFILE = (ROOT / "Dockerfile").read_text()


def _job(name: str) -> str:
    m = re.search(rf"^  {name}:\n(.*?)(?=^  [\w-]+:\n|\Z)", BUILD, re.M | re.S)
    assert m, name
    return m.group(1)


def test_compose_test_builds_from_the_shared_harbor_cache():
    job = _job("compose-test")
    build = job[job.index("- name: Build the images"):]
    builds = [b for b in re.split(r"\n\s*(?=docker buildx build)", build) if b.startswith("docker buildx build")]
    assert len(builds) == 2, builds                                    # the runner line and the tool loop
    assert all("--builder default" in b for b in builds), "a build is not on the docker driver"
    assert all("--cache-from" in b for b in builds), "a build reads no cache"
    assert ":buildcache" in build and ":buildcache" in _job("build-image")   # the same refs the push job writes
    assert "docker build --target" not in job                          # the uncached path is gone


def test_compose_test_never_streams_images_through_the_runner_container():
    job = "\n".join(l for l in _job("compose-test").splitlines() if not l.lstrip().startswith("#"))
    assert "docker/setup-buildx-action" not in job   # its docker-container builder needs --load
    assert "--load" not in job and "--cache-to" not in job   # the docker driver can't export cache anyway


def test_compose_test_can_log_in_to_harbor():
    job = _job("compose-test")
    assert "id-token: write" in job and "docker/login-action" in job


def test_no_slicer_version_is_hardcoded_in_the_build_checks():
    # flathub-bump moves these ARGs; a literal in build.yaml would fail the first update after merge.
    for arg in ("ORCASLICER_VERSION", "PRUSASLICER_VERSION"):
        version = re.search(rf"^ARG {arg}=(\S+)$", DOCKERFILE, re.M).group(1)
        assert version not in BUILD and version.replace(".", r"\.") not in BUILD, arg
        assert f"s/^ARG {arg}=//p" in BUILD, arg


def test_no_slicer_version_is_hardcoded_in_the_compose_harness():
    # The same leak in the harness failed PR #28 (OrcaSlicer 2.5.1): check.py and
    # compose.yaml defaulted EXPECT_ORCASLICER to 2.5.0. bin/compose-test.sh reads
    # each version from the Dockerfile ARG; nothing downstream may supply its own.
    harness = {f: (ROOT / f).read_text() for f in
               ("tests/compose/check.py", "tests/compose/compose.yaml", "bin/compose-test.sh")}
    # FREECAD_PILLOW_VERSION: the overlay that clears the AppImage's criticals (homelab#2544).
    for arg, env in (("ORCASLICER_VERSION", "EXPECT_ORCASLICER"), ("PRUSASLICER_VERSION", "EXPECT_PRUSASLICER"),
                     ("FREECAD_PILLOW_VERSION", "EXPECT_PILLOW")):
        version = re.search(rf"^ARG {arg}=(\S+)$", DOCKERFILE, re.M).group(1)
        for f, text in harness.items():
            assert version not in text, (f, arg)
        assert f"dockerfile_arg {arg}" in harness["bin/compose-test.sh"], arg
        assert f"${{{env}:?" in harness["tests/compose/compose.yaml"], env
        assert f'os.environ.get("{env}")' in harness["tests/compose/check.py"], env   # no default


def test_the_harness_imports_without_the_versions_but_refuses_to_assert():
    # seed.py and --print-starter import check.py and never get EXPECT_* (PR #29's
    # first push made them required at import and every case's seed died).
    import os, subprocess, sys
    env = {k: v for k, v in os.environ.items() if not k.startswith("EXPECT_")}
    compose = ROOT / "tests/compose"
    r = subprocess.run([sys.executable, "-c", "import check; print(len(check.CASES))"],
                       cwd=compose, env=env, capture_output=True, text=True)
    assert r.returncode == 0 and int(r.stdout) > 0, r.stderr
    r = subprocess.run([sys.executable, "-c", "import check, sys; sys.exit(check.run_assert('chain'))"],
                       cwd=compose, env=env, capture_output=True, text=True)
    assert r.returncode == 1 and "EXPECT_PRUSASLICER, EXPECT_ORCASLICER, EXPECT_PILLOW unset" in r.stdout, r.stdout + r.stderr


def _stage(name: str) -> str:
    m = re.search(rf"^FROM (\S+) AS {name}\n(.*?)(?=^FROM |\Z)", DOCKERFILE, re.M | re.S)
    assert m, name
    return m.group(1), m.group(2)


OURS = ("COPY src/gpu_batch", "COPY LICENSE", "COPY sources.json")


def test_base_holds_no_repo_file():
    # Anything COPYed into base invalidates every download in every image built on it.
    _, base = _stage("base")
    assert not re.search(r"^COPY (?!--from)", base, re.M)


def test_our_files_come_after_every_download():
    # A code change or a flathub-bump (sources.json) must rebuild only the last layers.
    for tool in ("blender", "freecad", "prusaslicer", "orcaslicer"):
        parent, body = _stage(tool)
        assert parent == "base", f"{tool} builds FROM {parent}: our files would sit under its downloads"
        first_ours = min(body.index(c) for c in OURS)
        heavy = [m.start() for m in re.finditer(r"^(RUN |COPY --from=)", body, re.M)]
        assert heavy and max(heavy) < first_ours, f"{tool}: a download layer comes after our files"


def test_a_newer_push_cancels_a_stale_pr_run_but_never_main():
    assert re.search(r"^concurrency:\n  group: build-\$\{\{ github\.ref \}\}\n"
                     r"  cancel-in-progress: \$\{\{ github\.event_name == 'pull_request' \}\}$", BUILD, re.M)


def test_the_required_build_check_is_a_gate_that_runs_on_prs():
    # homelab#2355: the ruleset requires the bare `build` context. A matrix job
    # reports `build (<leg>)` per leg, and a skipped job counts as passing, so
    # `build` is a non-matrix gate that always runs and checks its needs.
    gate = "\n".join(l for l in _job("build").splitlines() if not l.lstrip().startswith("#"))
    assert "needs: [compose-test, build-image]" in gate
    assert "if: always()" in gate
    assert "strategy:" not in gate and "matrix" not in gate
    assert "COMPOSE_TEST: ${{ needs.compose-test.result }}" in gate
    assert "BUILD_IMAGE: ${{ needs.build-image.result }}" in gate
    assert "'^(success|skipped)$'" in gate and "pull_request" in gate   # skip accepted on PRs only
    image = _job("build-image")
    assert "strategy:" in image and "github.event_name == 'push'" in image


def test_release_follows_the_pushed_images_not_the_gate():
    # The gate succeeds on PRs; a release that needed it would cut one per PR.
    assert "needs: build-image\n" in _job("release")
