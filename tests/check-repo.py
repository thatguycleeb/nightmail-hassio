#!/usr/bin/env python3
r"""Checker for the repository metadata and the GitHub workflows (offline, standalone; needs PyYAML).

    python3 -I tests/check-repo.py [--allow-pending] [ROOT]      ROOT defaults to the parent of tests/

Exit 1 (one FAIL line per problem) when something below is wrong. --allow-pending turns a MISSING repository file
(repository.yaml, LICENSE, README.md, or `image` in nightmail/config.yaml) into a PENDING line instead of a failure; it exists
for work in progress and must not be used in CI.

  yaml        every .yml/.yaml under .github/ parses
  triggers    no workflow uses pull_request_target; build-app.yaml is workflow_call only
  pins        every `uses:` that is not a local ./ reference is pinned to a 40-hex commit SHA with a trailing
              `# <tag>` comment (docker:// references: by sha256 digest)
  permissions every workflow has top-level `permissions` with no write scope; every job has its own `permissions`
              block; a job with any write scope must be in WRITE_JOBS, may only use the scopes listed there, and
              its `if:` must contain the repository guard (and, for the publish job, the push/dispatch + main guard);
              the only caller of the reusable build-app.yaml is the publish job
  checkout    every actions/checkout step sets `persist-credentials: false`
  injection   no `${{ }}` expression inside a `run:` script (values go through `env:`), no `secrets: inherit`
  files       repository.yaml (with name and url), LICENSE and the root README.md exist; no Renovate config next
              to Dependabot; dependabot.yml covers github-actions and the Dockerfile directory
  image       nightmail/config.yaml `image` is exactly ghcr.io/<owner>/app-nightmail with the owner below;
              the workflows read image and version from nightmail/config.yaml and hard-code neither
  changelog   the config.yaml version has a `## <version>` entry in nightmail/CHANGELOG.md
  repository  the owner/name in the workflow guards, repository.yaml, config.yaml `url` and the My Home Assistant
              link in README.md are all the same

NOT CHECKED (read the workflows yourself when you change them): that the pinned SHAs exist and belong to the tag in
the comment (that needs the network: see PUBLISHING.md), what the actions do, the version guard's registry query,
and anything that only happens on GitHub.
"""
import re
import sys
from pathlib import Path
from urllib.parse import parse_qs, urlparse

import yaml

OWNER = "thatguycleeb"
REPO_SLUG = f"{OWNER}/nightmail-hassio"
IMAGE = f"ghcr.io/{OWNER}/app-nightmail"
# (workflow file, job id) -> the write scopes that job may use. These are the publishing jobs.
WRITE_JOBS = {
    ("builder.yaml", "publish"): {"id-token", "packages"},
    ("build-app.yaml", "build"): {"id-token", "packages"},
    ("build-app.yaml", "manifest"): {"id-token", "packages"},
}
PUBLISH_CALLER = ("builder.yaml", "publish")
REUSABLE = "build-app.yaml"
# Substrings the publish job's `if:` must contain (after whitespace is collapsed).
PUBLISH_IF = [
    f"github.repository == '{REPO_SLUG}'",
    "github.ref == 'refs/heads/main'",
    "github.event_name == 'push'",
    "github.event_name == 'workflow_dispatch'",
]

RE_ACTION_PIN = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_./-]+)?@[0-9a-f]{40}$")
RE_DOCKER_PIN = re.compile(r"^docker://\S+@sha256:[0-9a-f]{64}$")
RE_USES_LINE = re.compile(r"^\s*(?:-\s+)?uses:\s*(?P<ref>\S+)(?P<rest>.*)$")
RE_GUARD = re.compile(r"github\.repository\s*==\s*'([^']*)'")
RE_GITHUB_URL = re.compile(r"https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)")

args = [a for a in sys.argv[1:] if not a.startswith("--")]
ALLOW_PENDING = "--allow-pending" in sys.argv[1:]
ROOT = Path(args[0]).resolve() if args else Path(__file__).resolve().parent.parent
GH = ROOT / ".github"
WF = GH / "workflows"

failures = []
pending = []


def ok(group, text):
    print(f"ok    {group}: {text}")


def fail(group, text):
    failures.append(f"{group}: {text}")
    print(f"FAIL  {group}: {text}")


def missing(group, text):
    if ALLOW_PENDING:
        pending.append(f"{group}: {text}")
        print(f"PENDING {group}: {text}")
    else:
        fail(group, text)


def collapse(s):
    return " ".join(str(s).split())


def load_yaml(path):
    with open(path, encoding="utf-8") as fp:
        return yaml.safe_load(fp)


# ---------------------------------------------------------------------------- yaml
workflows = {}  # file name -> parsed document
raw = {}  # file name -> text
yaml_files = sorted(p for p in GH.rglob("*") if p.is_file() and p.suffix in (".yml", ".yaml")) if GH.is_dir() else []
if not yaml_files:
    fail("yaml", "no .yml/.yaml files under .github/")
bad = 0
for p in yaml_files:
    try:
        doc = load_yaml(p)
    except yaml.YAMLError as e:
        fail("yaml", f"{p.relative_to(ROOT)} does not parse: {str(e).splitlines()[0]}")
        bad += 1
        continue
    if p.parent == WF:
        if not isinstance(doc, dict):
            fail("yaml", f"{p.relative_to(ROOT)} is not a mapping")
            bad += 1
            continue
        workflows[p.name] = doc
        raw[p.name] = p.read_text(encoding="utf-8")
if yaml_files and not bad:
    ok("yaml", f"{len(yaml_files)} files parse ({len(workflows)} workflows)")
if not workflows:
    fail("yaml", "no workflows found under .github/workflows")


def triggers(doc):
    on = doc.get("on", doc.get(True))  # YAML 1.1 reads the key `on` as boolean True
    if isinstance(on, dict):
        return set(on)
    if isinstance(on, list):
        return set(on)
    return {on} if on else set()


def jobs(doc):
    return doc.get("jobs") or {}


# ---------------------------------------------------------------------------- triggers
for name, doc in workflows.items():
    t = triggers(doc)
    if "pull_request_target" in t:
        fail("triggers", f"{name} uses pull_request_target")
    if not t:
        fail("triggers", f"{name} has no trigger")
if REUSABLE in workflows and triggers(workflows[REUSABLE]) != {"workflow_call"}:
    fail("triggers", f"{REUSABLE} must be triggered by workflow_call only, found {sorted(map(str, triggers(workflows[REUSABLE])))}")
if not any(f.startswith("triggers:") for f in failures):
    ok("triggers", "no pull_request_target; build-app.yaml is workflow_call only")

# ---------------------------------------------------------------------------- pins
n_uses = 0
for name, doc in workflows.items():
    found = []
    for job_id, job in jobs(doc).items():
        if isinstance(job.get("uses"), str):
            found.append((job_id, job["uses"]))
        for step in job.get("steps") or []:
            if isinstance(step.get("uses"), str):
                found.append((job_id, step["uses"]))
    lines = []
    for lineno, line in enumerate(raw[name].splitlines(), 1):
        m = RE_USES_LINE.match(line)
        if m:
            lines.append((lineno, m.group("ref"), m.group("rest")))
    if len(lines) != len(found):
        fail("pins", f"{name}: {len(found)} uses: keys in the YAML but {len(lines)} matched in the text (unusual formatting?)")
    for job_id, ref in found:
        if ref.startswith("./"):
            continue
        n_uses += 1
        if ref.startswith("docker://"):
            if not RE_DOCKER_PIN.match(ref):
                fail("pins", f"{name} job {job_id}: {ref} is not pinned by sha256 digest")
        elif not RE_ACTION_PIN.match(ref):
            fail("pins", f"{name} job {job_id}: {ref} is not pinned to a 40-hex commit SHA")
    for lineno, ref, rest in lines:
        if ref.startswith("./"):
            continue
        if not re.match(r"^\s+#\s*\S", rest):
            fail("pins", f"{name}:{lineno}: {ref} has no trailing `# <tag>` comment")
if not any(f.startswith("pins:") for f in failures):
    ok("pins", f"{n_uses} non-local uses: all pinned by SHA/digest with a tag comment")

# ---------------------------------------------------------------------------- permissions
callers = []
for name, doc in workflows.items():
    top = doc.get("permissions")
    if not isinstance(top, dict):
        fail("permissions", f"{name}: no top-level `permissions` mapping")
    elif any(v == "write" for v in top.values()):
        fail("permissions", f"{name}: top-level permissions contain a write scope")
    for job_id, job in jobs(doc).items():
        perms = job.get("permissions")
        if not isinstance(perms, dict):
            fail("permissions", f"{name} job {job_id}: no `permissions` mapping")
            continue
        writes = {k for k, v in perms.items() if v == "write"}
        if isinstance(job.get("uses"), str) and job["uses"] == f"./.github/workflows/{REUSABLE}":
            callers.append((name, job_id))
        if not writes:
            continue
        allowed = WRITE_JOBS.get((name, job_id))
        if allowed is None:
            fail("permissions", f"{name} job {job_id}: write permission {sorted(writes)} outside the allow-list {sorted(WRITE_JOBS)}")
            continue
        extra = writes - allowed
        if extra:
            fail("permissions", f"{name} job {job_id}: write scopes {sorted(extra)} are not allowed for this job")
        cond = collapse(job.get("if", ""))
        guards = PUBLISH_IF if (name, job_id) == PUBLISH_CALLER else PUBLISH_IF[:1]
        for needle in guards:
            if needle not in cond:
                fail("permissions", f"{name} job {job_id}: `if:` must contain {needle!r}")
for key in WRITE_JOBS:
    if key[0] in workflows and key[1] not in jobs(workflows[key[0]]):
        fail("permissions", f"allow-listed job {key[0]}:{key[1]} does not exist (update WRITE_JOBS)")
if callers != [PUBLISH_CALLER]:
    fail("permissions", f"the only caller of {REUSABLE} must be {PUBLISH_CALLER[0]}:{PUBLISH_CALLER[1]}, found {callers}")
if not any(f.startswith("permissions:") for f in failures):
    n_jobs = sum(len(jobs(d)) for d in workflows.values())
    ok("permissions", f"{n_jobs} jobs all declare permissions; write scopes only on {len(WRITE_JOBS)} guarded publish jobs")

# ---------------------------------------------------------------------------- checkout
n_checkout = 0
for name, doc in workflows.items():
    for job_id, job in jobs(doc).items():
        for step in job.get("steps") or []:
            if str(step.get("uses", "")).startswith("actions/checkout@"):
                n_checkout += 1
                if (step.get("with") or {}).get("persist-credentials") is not False:
                    fail("checkout", f"{name} job {job_id}: checkout without `persist-credentials: false`")
if n_checkout == 0:
    fail("checkout", "no actions/checkout step found")
if not any(f.startswith("checkout:") for f in failures):
    ok("checkout", f"{n_checkout} checkout steps, all with persist-credentials: false")

# ---------------------------------------------------------------------------- injection
for name, doc in workflows.items():
    for job_id, job in jobs(doc).items():
        for step in job.get("steps") or []:
            if "${{" in str(step.get("run", "")):
                fail("injection", f"{name} job {job_id}: a `run:` script contains a ${{{{ }}}} expression (use env:)")
    if "secrets: inherit" in raw[name] or any(j.get("secrets") == "inherit" for j in jobs(doc).values()):
        fail("injection", f"{name}: secrets: inherit")
if not any(f.startswith("injection:") for f in failures):
    ok("injection", "no ${{ }} in run: scripts, no secrets: inherit")

# ---------------------------------------------------------------------------- files
repo_yaml = None
for fname in ("repository.yaml", "LICENSE", "README.md"):
    path = ROOT / fname
    if not path.is_file() or path.stat().st_size == 0:
        missing("files", f"{fname} is missing or empty")
    elif fname == "repository.yaml":
        try:
            repo_yaml = load_yaml(path)
        except yaml.YAMLError as e:
            fail("files", f"repository.yaml does not parse: {str(e).splitlines()[0]}")
        else:
            if not isinstance(repo_yaml, dict) or not repo_yaml.get("name") or not repo_yaml.get("url"):
                fail("files", "repository.yaml needs `name` and `url`")
                repo_yaml = None
if list(ROOT.glob("renovate.json*")) or list(GH.glob("renovate.json*")) or (ROOT / "renovate.json").exists():
    fail("files", "a Renovate config exists next to Dependabot (use one updater)")
dep = GH / "dependabot.yml"
if not dep.is_file():
    fail("files", ".github/dependabot.yml is missing")
else:
    try:
        d = load_yaml(dep)
        eco = {(u.get("package-ecosystem"), u.get("directory")) for u in d.get("updates", [])}
    except (yaml.YAMLError, AttributeError, TypeError):
        eco = set()
    for want in (("github-actions", "/"), ("docker", "/nightmail")):
        if want not in eco:
            fail("files", f"dependabot.yml has no update entry for {want[0]} in {want[1]}")
if not any(f.startswith("files:") for f in failures) and not any(p.startswith("files:") for p in pending):
    ok("files", "repository.yaml, LICENSE, README.md present; dependabot.yml covers actions and the Dockerfile; no Renovate")

# ---------------------------------------------------------------------------- image, changelog
config = {}
cfg_path = ROOT / "nightmail" / "config.yaml"
try:
    config = load_yaml(cfg_path) or {}
except (OSError, yaml.YAMLError) as e:
    fail("image", f"nightmail/config.yaml cannot be read: {e}")
image = config.get("image")
version = str(config.get("version", ""))
if not image:
    missing("image", "nightmail/config.yaml has no `image`")
elif image != IMAGE:
    fail("image", f"config.yaml image is {image!r}, expected {IMAGE!r}")
else:
    ok("image", f"config.yaml image is {IMAGE}")
if "builder.yaml" in workflows:
    text = raw["builder.yaml"]
    if "nightmail/config.yaml" not in text or "get '.image'" not in text or "get '.version'" not in text:
        fail("image", "builder.yaml must read .image and .version from nightmail/config.yaml")
for name, text in raw.items():
    for ref in {IMAGE, str(image or "")} - {""}:
        if ref in text:
            fail("image", f"{name}: hard-coded image name {ref!r}; derive it from config.yaml")
    if version and re.search(rf"(?<![\w.]){re.escape(version)}(?![\w.])", text):
        fail("image", f"{name}: hard-coded version {version!r}; derive it from config.yaml")
if not any(f.startswith("image:") for f in failures) and not any(p.startswith("image:") for p in pending):
    ok("image", "workflows read image and version from config.yaml and hard-code neither")

changelog = ROOT / "nightmail" / "CHANGELOG.md"
if not version:
    fail("changelog", "config.yaml has no version")
elif not changelog.is_file():
    fail("changelog", "nightmail/CHANGELOG.md is missing")
elif not re.search(rf"^## {re.escape(version)}\s*$", changelog.read_text(encoding="utf-8"), re.M):
    fail("changelog", f"nightmail/CHANGELOG.md has no `## {version}` entry")
else:
    ok("changelog", f"CHANGELOG.md has `## {version}`")

# ---------------------------------------------------------------------------- repository
slugs = {}  # where -> owner/name
guards = {m.group(1) for text in raw.values() for m in RE_GUARD.finditer(text)}
for g in guards:
    slugs[f"workflow guard {g!r}"] = g
for label, url in (("repository.yaml url", (repo_yaml or {}).get("url")), ("config.yaml url", config.get("url"))):
    m = RE_GITHUB_URL.match(str(url or ""))
    if m:
        slugs[label] = f"{m.group(1)}/{m.group(2)}"
    elif url:
        fail("repository", f"{label} {url!r} is not a https://github.com/<owner>/<name> address")
readme = ROOT / "README.md"
if readme.is_file():
    for m in re.finditer(r"repository_url=([^)\s&]+)", readme.read_text(encoding="utf-8")):
        mm = RE_GITHUB_URL.match(parse_qs("u=" + m.group(1))["u"][0])
        slugs["README My Home Assistant link"] = f"{mm.group(1)}/{mm.group(2)}" if mm else m.group(1)
if not guards:
    fail("repository", "no `github.repository == '...'` guard found in the workflows")
wrong = {k: v for k, v in slugs.items() if v != REPO_SLUG}
if wrong:
    for k, v in sorted(wrong.items()):
        fail("repository", f"{k} names {v!r}, expected {REPO_SLUG!r}")
elif guards:
    ok("repository", f"{REPO_SLUG} in {len(slugs)} places (guards, repository.yaml, config.yaml, README link)")

# ---------------------------------------------------------------------------- result
if pending:
    print(f"\n{len(pending)} item(s) PENDING (allowed by --allow-pending)")
if failures:
    print(f"\n{len(failures)} check(s) FAILED")
    sys.exit(1)
print("\nall checks passed")
