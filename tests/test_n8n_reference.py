"""examples/n8n: the scrubbed n8n workflows, published as a reference (n8n-workflow#414).

They are generated in a private repo, whose exporter is the real scrub. These
tests are the last look on the public side: a copy pasted here by hand, past the
exporter, must not bring a private identifier with it.
"""
import json
import pathlib
import re

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
DIR = ROOT / "examples/n8n"
FILES = [
    "gpu_batch_chain_vt350_refresh.json",
    "gpu_batch_chain_vt350_render.json",
    "gpu_batch_completion.json",
    "gpu_batch_step_subworkflow.json",
]
K8S_API = "https://kubernetes.default.svc/"
PRIVATE = {
    "in-cluster host": r"\.svc\b|cluster\.local",
    "homelab domain": r"sirddail",
    "private ip": r"\b(?:10\.\d+|192\.168|172\.(?:1[6-9]|2\d|3[01]))\.\d+\.\d+\b",
    "github token": r"\bgh[pousr]_\w{20,}|\bgithub_pat_\w{20,}",
    "jwt": r"\beyJ[\w-]{5,}\.[\w-]{5,}\.",
}


def leaks(text: str) -> list[str]:
    text = text.replace(K8S_API, "")   # the same address in every cluster
    found = [name for name, pattern in PRIVATE.items() if re.search(pattern, text, re.I)]
    for node in json.loads(text)["nodes"]:
        for cred in node.get("credentials", {}).values():
            if not re.fullmatch(r"REPLACE_WITH_[A-Z0-9_]+_CREDENTIAL_ID", cred["id"]):
                found.append("credential id")
    return found


def test_exactly_the_four_workflows_are_published():
    assert sorted(p.name for p in DIR.glob("*.json")) == FILES


@pytest.mark.parametrize("name", FILES)
def test_a_published_workflow_carries_no_private_identifier(name):
    text = (DIR / name).read_text()
    assert leaks(text) == []
    assert set(json.loads(text)) == {"name", "nodes", "connections", "settings"}


@pytest.mark.parametrize("cls, planted", [
    ("in-cluster host", "http://n8n.apps" + ".svc.cluster" + ".local/webhook/x"),
    ("in-cluster host", "https://other.default" + ".svc/x"),
    ("homelab domain", "https://n8n.sird" + "dail.net/"),
    ("private ip", "http://192" + ".168.1.2/"),
    ("github token", "gh" + "p_" + "A" * 36),
    ("jwt", "ey" + "JhbGciOiJI.eyJzdWIiOiIx.c2ln"),
])
def test_the_leak_check_fires(cls, planted):
    assert leaks(json.dumps({"nodes": [{"parameters": {"s": planted}}]})) == [cls]


def test_the_leak_check_fires_on_a_real_credential_id():
    assert leaks(json.dumps({"nodes": [{"credentials": {"x": {"id": "abc123", "name": "x"}}}]})) == ["credential id"]


def test_the_readme_says_what_it_assumes_and_names_every_placeholder():
    readme = (DIR / "README.md").read_text()
    assert "reference: assumes Kubernetes + NFS" in readme
    assert "CUSTOM.kubernetesBatch" in readme and "https://github.com/dvystrcil/n8n-nodes-k8s" in readme
    text = "".join((DIR / f).read_text() for f in FILES)
    placeholders = set(re.findall(r"REPLACE_WITH_\w+|YOUR_GITHUB_OWNER|[a-z0-9]+\.internal\.example", text))
    assert len(placeholders) >= 5
    assert [p for p in sorted(placeholders) if p not in readme] == []


def test_an_example_change_does_not_build_and_release_the_images():
    # Every build on main cuts a release, and examples/ is in no image.
    on_push = (ROOT / ".github/workflows/build.yaml").read_text().split("pull_request:")[0]
    assert "- 'examples/**'" in on_push.split("paths-ignore:")[1]
    assert "examples" not in (ROOT / "Dockerfile").read_text()
