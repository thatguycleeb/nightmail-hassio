#!/usr/bin/env python3
r"""Checker for the repository metadata and the GitHub workflows (offline, standalone; needs PyYAML).

    python3 -I tests/check-repo.py [--allow-pending] [--history] [ROOT]      ROOT defaults to the parent of tests/

Exit 1 (one FAIL line per problem) when something below is wrong. --allow-pending turns a MISSING repository file
(repository.yaml, LICENSE, README.md, or `image` in nightmail/config.yaml) into a PENDING line instead of a failure; it exists
for work in progress and must not be used in CI. --history adds the commit identity check (below); it is off by default
because it needs the full git history (CI checks out one commit) and a developer's scratch copies have none.

  yaml        every .yml/.yaml under .github/ parses
  triggers    no workflow uses pull_request_target; build-app.yaml is workflow_call only; every workflow's `on:` is
              exactly its entry in EXPECTED_TRIGGERS (so no workflow_run, issue_comment or other new trigger)
  pins        every `uses:` that is not a local ./ reference is pinned to a 40-hex commit SHA with a trailing
              `# <tag>` comment (docker:// references: by sha256 digest)
  permissions every workflow has top-level `permissions` with no write scope; every job has its own `permissions`
              block; a job with any write scope must be in WRITE_JOBS, may only use the scopes listed there, and
              its `if:` must contain the repository guard (and, for the publish job, the push/dispatch + main guard);
              the only caller of the reusable build-app.yaml is the publish job
  checkout    every actions/checkout step sets `persist-credentials: false`
  injection   no `${{ }}` expression inside a `run:` script (values go through `env:`), no `secrets: inherit`
  conditions  the job-level `if:` of every job is EXACTLY its entry in EXPECTED_JOB_IF (publish: repository guard, main,
              push/dispatch; builds of other branches never publish), `needs:` is exactly EXPECTED_NEEDS (publish
              builds only after the version guard), no `if:` anywhere uses always()/cancelled()/failure() or `|| true`,
              no `continue-on-error` anywhere
  publish     `force` is a boolean input, passed as exactly `github.event_name == 'workflow_dispatch' && inputs.force
              == true` and read by the guard through env FORCE; the guard script has one `exit 0` (the force branch)
              and two `exit 1`; the pull request / other-branch build passes `push: "false"` and the publish build
              `push: "true"`
  allow-lists third-party actions only from ALLOWED_ACTIONS; the only local `uses:` is the build-app.yaml call from the
              publish job (no local actions)
  untrusted   no `${{ github.event.* }}`, `github.head_ref` or `github.ref_name` in any `run:`, `env:` or `with:`
              (this includes the `script:` of actions/github-script); no `secrets.*` expression outside the publish path
              (build-app.yaml and the `publish` job)
  concurrency every `cancel-in-progress` is exactly the pull-request-only expression (never a publish run cancelled), and
              builder.yaml's group puts pull requests, main (publish) and other-branch manual builds in different groups
  runners     every `runs-on` is a GitHub-hosted label of ALLOWED_RUNNERS (ubuntu-24.04, ubuntu-24.04-arm), or exactly
              `${{ matrix.os }}` in a job whose matrix is the output of the pinned prepare-multi-arch-matrix action
              (a public repository must never run on a self-hosted runner)
  pip         every `pip install` in a `run:` script pins each requirement as name==x.y.z; no -r/-e/-c, index, URL,
              git or path installs and no flags outside ALLOWED_PIP_FLAGS
  license     LICENSE starts with `MIT License`, has a `Copyright (c) <year> thatguycleeb` line and the standard
              permission sentence
  metadata    repository.yaml has only the keys name, url, maintainer; url is exactly the repository's https address;
              no `@` anywhere in the file (no email address)
  ci          ci.yaml's static job runs the four checkers (config, docs, repo, repo selftest) and its smoke job needs
              `static` and runs `BUILD=1 tests/smoke.sh`
  dependabot  every update entry has a cooldown of at least 14 days
  dockerfile  in the final stage `ARG BUILD_VERSION` comes before the `apk add` RUN (a new app version must not reuse
              a cached package layer); no COPY or ADD has a symbolic --chmod with the conditional `X` (BuildKit 0.20,
              the engine on GitHub's runner, mis-applies it; octal is accepted); the licenses label is the SPDX
              expression of EXPECTED_LICENSES; NOTICE.md and the AGPL-3.0 text (sha256 below) are COPYed into the image
              (directly or through an earlier stage) and exist; NOTICE.md names the Garage source locations
  files       repository.yaml (with name and url), LICENSE and the root README.md exist; no Renovate config next
              to Dependabot; dependabot.yml covers github-actions and the Dockerfile directory; relative markdown
              links in README.md and PUBLISHING.md point at existing files
  image       nightmail/config.yaml `image` is exactly ghcr.io/<owner>/app-nightmail with the owner below;
              the workflows read image and version from nightmail/config.yaml and hard-code neither
  changelog   the config.yaml version has a `## <version>` entry in nightmail/CHANGELOG.md
  repository  the owner/name in the workflow guards, repository.yaml, config.yaml `url` and the My Home Assistant
              link in README.md are all the same
  history     (--history only) every author and committer email of every commit (git log --all) is the GitHub noreply
              address of the owner; only the NUMBER of offending commits and their short hashes are printed, never an
              address (the output may land in a public CI log)

tests/check-repo-selftest.py proves these checks: it applies one deliberate breakage at a time to a copy of the tree and
requires this script to fail with the expected message.

NOT CHECKED (read the workflows yourself when you change them): that the pinned SHAs exist and belong to the tag in
the comment (that needs the network: see PUBLISHING.md; a wrong `# <tag>` comment is not caught), what the actions do, the
version guard's registry query, and anything that only happens on GitHub.
"""
import hashlib
import json
import re
import shlex
import subprocess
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

# The `on:` triggers each workflow may have, exactly. A new trigger (workflow_run, issue_comment, ...) needs a deliberate edit here.
EXPECTED_TRIGGERS = {
    "builder.yaml": {"pull_request", "push", "workflow_dispatch"},
    "build-app.yaml": {"workflow_call"},
    "ci.yaml": {"pull_request", "push", "workflow_dispatch"},
    "lint.yaml": {"pull_request", "push", "schedule", "workflow_dispatch"},
}
GUARD_IF = f"github.repository == '{REPO_SLUG}'"
# (workflow, job) -> the job's `if:` (whitespace collapsed), or None for "no if". Also the complete list of jobs.
EXPECTED_JOB_IF = {
    ("builder.yaml", "init"): None,
    ("builder.yaml", "build"): "github.event_name == 'pull_request' || (github.event_name == 'workflow_dispatch' && github.ref != 'refs/heads/main')",
    ("builder.yaml", "publish"): f"{GUARD_IF} && github.ref == 'refs/heads/main' && (github.event_name == 'push' || github.event_name == 'workflow_dispatch')",
    ("build-app.yaml", "guard"): GUARD_IF,
    ("build-app.yaml", "build"): GUARD_IF,
    ("build-app.yaml", "manifest"): GUARD_IF,
    ("ci.yaml", "static"): None,
    ("ci.yaml", "smoke"): None,
    ("lint.yaml", "lint"): None,
}
EXPECTED_NEEDS = {
    ("builder.yaml", "build"): ["init"],
    ("builder.yaml", "publish"): ["init"],
    ("build-app.yaml", "build"): ["guard"],
    ("build-app.yaml", "manifest"): ["build"],
    ("ci.yaml", "smoke"): ["static"],
}
FORCE_EXPR = "${{ github.event_name == 'workflow_dispatch' && inputs.force == true }}"
CANCEL_EXPR = "${{ github.event_name == 'pull_request' }}"
BUILDER_GROUP = (
    "builder-${{ github.event_name == 'pull_request' && format('pr-{0}', github.event.pull_request.number) "
    "|| (github.ref == 'refs/heads/main' && 'publish' || format('branch-{0}', github.ref)) }}"
)
ALLOWED_ACTIONS = {
    "actions/checkout",
    "home-assistant/builder/actions/prepare-multi-arch-matrix",
    "home-assistant/builder/actions/build-image",
    "home-assistant/builder/actions/publish-multi-arch-manifest",
    "frenck/action-app-linter",
}
ALLOWED_LOCAL_REUSABLE = {"./.github/workflows/build-app.yaml"}
CI_STATIC_RUNS = [
    "python3 -I tests/check-config.py nightmail/config.yaml",
    "python3 -I tests/check-docs.py",
    "python3 -I tests/check-repo.py",
    "python3 -I tests/check-repo-selftest.py",
]
CI_SMOKE_RUN = 'BUILD=1 tests/smoke.sh "$RUNNER_TEMP/smoke"'
RE_UNTRUSTED = re.compile(r"\$\{\{[^}]*\b(?:github\.event\.|github\.head_ref|github\.ref_name)")
RE_SECRETS = re.compile(r"\$\{\{[^}]*\bsecrets\b")
RE_BAD_IF = re.compile(r"\b(?:always|cancelled|failure)\s*\(|\|\|\s*true\b")
EXPECTED_LICENSES = {"MIT", "AGPL-3.0-only", "PostgreSQL", "Apache-2.0"}  # SPDX ids; the first three of NOTICE.md plus the base image
AGPL_SHA256 = "0d96a4ff68ad6d4b6f1f30f713b18d5184912ba8dd389f86aa7710db079abcb0"  # LICENSE of the Garage v2.3.0 tag
NOTICE_MUST_NAME = [
    "/opt/nightmail/licenses/AGPL-3.0.txt",
    "/opt/nightmail/NOTICE.md",
    "3.24-stable",
    "community/garage",
    "v2.3.0",
    "7b119c0b4fa58ab3cb6d5db435fe52d990f6a7aa",
    "git.deuxfleurs.fr/Deuxfleurs/garage",
    "github.com/deuxfleurs-org/garage",
]
NOTICE_MUST_NOT_SAY = ["Versions change when the image is rebuilt"]
ALLOWED_RUNNERS = {"ubuntu-24.04", "ubuntu-24.04-arm"}
# `runs-on: ${{ matrix.os }}` is allowed only where the matrix comes from the pinned prepare-multi-arch-matrix action
# (builder.yaml: the init job's output; build-app.yaml: the reusable's `matrix` input, which only the publish job fills
# from that same output).
ALLOWED_MATRICES = {"${{ fromJSON(needs.init.outputs.matrix) }}", "${{ fromJSON(inputs.matrix) }}"}
ALLOWED_PIP_FLAGS = {"--disable-pip-version-check", "--only-binary=:all:", "--no-cache-dir", "--quiet", "-q", "--no-input"}
RE_PIN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_.-]*(\[[A-Za-z0-9_,.-]+\])?==[0-9]+(\.[0-9]+)*$")
RE_PIP_INSTALL = re.compile(r"""pip3?["']?\s+install(?:\s|$)""")
RE_LICENSE_COPYRIGHT = re.compile(r"^Copyright \(c\) [0-9]{4} thatguycleeb$", re.M)
LICENSE_PERMISSION = "Permission is hereby granted, free of charge, to any person obtaining a copy"
REPOSITORY_YAML_KEYS = {"name", "url", "maintainer"}
RE_NOREPLY = re.compile(r"^([0-9]+\+)?thatguycleeb@users\.noreply\.github\.com$")

args = [a for a in sys.argv[1:] if not a.startswith("--")]
ALLOW_PENDING = "--allow-pending" in sys.argv[1:]
HISTORY = "--history" in sys.argv[1:]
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
for name, doc in workflows.items():
    want = EXPECTED_TRIGGERS.get(name)
    got = {str(x) for x in triggers(doc)}
    if want is None:
        fail("triggers", f"{name} is not in EXPECTED_TRIGGERS (a new workflow needs a deliberate entry)")
    elif got != want:
        fail("triggers", f"{name} triggers are {sorted(got)}, expected exactly {sorted(want)} (allow-list)")
if not any(f.startswith("triggers:") for f in failures):
    ok("triggers", "no pull_request_target; build-app.yaml is workflow_call only; every workflow's triggers match the allow-list")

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

# ---------------------------------------------------------------------------- conditions
def walk(node, key):
    """Every value stored under `key` anywhere in a parsed YAML document."""
    if isinstance(node, dict):
        for k, v in node.items():
            if k == key:
                yield v
            yield from walk(v, key)
    elif isinstance(node, list):
        for v in node:
            yield from walk(v, key)


def as_list(v):
    return [] if v is None else ([v] if isinstance(v, str) else list(v))


def steps_of(job):
    return job.get("steps") or []


for name, doc in workflows.items():
    for _ in walk(doc, "continue-on-error"):
        fail("conditions", f"{name}: `continue-on-error` is used (a failing guard or build must fail the run)")
        break
    for job_id, job in jobs(doc).items():
        key = (name, job_id)
        if key not in EXPECTED_JOB_IF:
            fail("conditions", f"{name} job {job_id} is not in EXPECTED_JOB_IF (a new job needs a deliberate entry)")
        else:
            want = EXPECTED_JOB_IF[key]
            got = collapse(job["if"]) if "if" in job else None
            if got != want:
                fail("conditions", f"{name} job {job_id}: `if:` is {got!r}, expected exactly {want!r}")
        want_needs = EXPECTED_NEEDS.get(key, [])
        if as_list(job.get("needs")) != want_needs:
            fail("conditions", f"{name} job {job_id}: `needs:` is {as_list(job.get('needs'))}, expected exactly {want_needs}")
        conds = [("job", job.get("if"))] + [(f"step {s.get('name', '?')!r}", s.get("if")) for s in steps_of(job)]
        for where, cond in conds:
            if cond is not None and RE_BAD_IF.search(str(cond)):
                fail("conditions", f"{name} job {job_id} {where}: `if:` uses always()/cancelled()/failure() or `|| true`: {collapse(cond)!r}")
for key in EXPECTED_JOB_IF:
    if key[0] in workflows and key[1] not in jobs(workflows[key[0]]):
        fail("conditions", f"expected job {key[0]}:{key[1]} does not exist (update EXPECTED_JOB_IF)")
for key in EXPECTED_JOB_IF:
    if key[0] not in workflows:
        fail("conditions", f"expected workflow {key[0]} does not exist")
if not any(f.startswith("conditions:") for f in failures):
    ok("conditions", f"{len(EXPECTED_JOB_IF)} job conditions and needs match exactly; no always()/`|| true`/continue-on-error")

# ---------------------------------------------------------------------------- publish
def step_with(wf, job_id, uses_prefix):
    job = jobs(workflows.get(wf, {})).get(job_id) or {}
    return [s for s in steps_of(job) if str(s.get("uses", "")).startswith(uses_prefix)]


BUILD_IMAGE = "home-assistant/builder/actions/build-image@"
if "builder.yaml" in workflows and "build-app.yaml" in workflows:
    b, a = workflows["builder.yaml"], workflows["build-app.yaml"]
    publish = jobs(b).get("publish") or {}
    force_in = ((b.get("on") or b.get(True) or {}).get("workflow_dispatch") or {}).get("inputs", {}).get("force") or {}
    if force_in.get("type") != "boolean" or force_in.get("default") is not False:
        fail("publish", "builder.yaml workflow_dispatch input `force` must be type boolean with default false")
    if (publish.get("with") or {}).get("force") != FORCE_EXPR:
        fail("publish", f"builder.yaml publish `with: force` must be exactly {FORCE_EXPR!r}, found {(publish.get('with') or {}).get('force')!r}")
    force_call = (((a.get("on") or a.get(True) or {}).get("workflow_call") or {}).get("inputs") or {}).get("force") or {}
    if force_call.get("type") != "boolean":
        fail("publish", "build-app.yaml input `force` must be type boolean")
    guard_steps = steps_of(jobs(a).get("guard") or {})
    guard_run = ""
    for s in guard_steps:
        if (s.get("env") or {}).get("FORCE") is not None:
            if s["env"]["FORCE"] != "${{ inputs.force }}":
                fail("publish", "the version guard must read `FORCE: ${{ inputs.force }}`")
            guard_run = str(s.get("run", ""))
    if not guard_run:
        fail("publish", "build-app.yaml guard has no step with env FORCE and a run script")
    else:
        if guard_run.count("exit 0") != 1 or not re.search(r"\[\[ \$FORCE == true \]\]; then\n[^\n]*\n\s+exit 0\n\s*fi", guard_run):
            fail("publish", "the version guard script must have exactly one `exit 0`, inside the `$FORCE == true` branch")
        if guard_run.count("exit 1") != 2:
            fail("publish", f"the version guard script must have exactly two `exit 1` (exists / cannot tell), found {guard_run.count('exit 1')}")
    for wf, job_id, want in (("builder.yaml", "build", "false"), ("build-app.yaml", "build", "true")):
        steps = step_with(wf, job_id, BUILD_IMAGE)
        if len(steps) != 1:
            fail("publish", f"{wf} job {job_id}: expected exactly one build-image step, found {len(steps)}")
        for s in steps:
            if (s.get("with") or {}).get("push") != want:
                fail("publish", f"{wf} job {job_id}: build-image must have `push: \"{want}\"`, found {(s.get('with') or {}).get('push')!r}")
if not any(f.startswith("publish:") for f in failures):
    ok("publish", "force is a boolean input with the exact workflow_dispatch-only expression; guard script exits; builds push exactly as intended")

# ---------------------------------------------------------------------------- allow-lists
n_actions = 0
for name, doc in workflows.items():
    for job_id, job in jobs(doc).items():
        if isinstance(job.get("uses"), str) and job["uses"].startswith("./"):
            if job["uses"] not in ALLOWED_LOCAL_REUSABLE:
                fail("allow-lists", f"{name} job {job_id}: local reusable workflow {job['uses']} is not in ALLOWED_LOCAL_REUSABLE")
        for s in steps_of(job):
            ref = s.get("uses")
            if not isinstance(ref, str):
                continue
            n_actions += 1
            if ref.startswith("./"):
                fail("allow-lists", f"{name} job {job_id}: local action {ref} is not allowed")
            elif ref.split("@")[0] not in ALLOWED_ACTIONS:
                fail("allow-lists", f"{name} job {job_id}: action {ref.split('@')[0]} is not on the ALLOWED_ACTIONS allow-list")
if not any(f.startswith("allow-lists:") for f in failures):
    ok("allow-lists", f"{n_actions} step actions all on the allow-list; the only local uses is build-app.yaml")

# ---------------------------------------------------------------------------- untrusted
def strings(node):
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for v in node.values():
            yield from strings(v)
    elif isinstance(node, list):
        for v in node:
            yield from strings(v)


for name, doc in workflows.items():
    scopes = [("workflow env", doc.get("env"))]
    for job_id, job in jobs(doc).items():
        scopes.append((f"job {job_id} env/with", [job.get("env"), job.get("with")]))
        for s in steps_of(job):
            scopes.append((f"job {job_id} step {s.get('name', s.get('uses', '?'))!r} run/env/with", [s.get("run"), s.get("env"), s.get("with")]))
    for where, node in scopes:
        for text in strings(node):
            if RE_UNTRUSTED.search(text):
                fail("untrusted", f"{name} {where}: expression with an attacker-controllable value (github.event.*, github.head_ref, github.ref_name): {collapse(text)[:90]!r}")
    # secrets only on the publish path: build-app.yaml, and the `publish` job of builder.yaml
    for job_id, job in jobs(doc).items():
        if name == REUSABLE or (name, job_id) == PUBLISH_CALLER:
            continue
        for text in strings(job):
            if RE_SECRETS.search(text):
                fail("untrusted", f"{name} job {job_id}: a `secrets.*` expression outside the publish path: {collapse(text)[:90]!r}")
    for text in strings({k: v for k, v in doc.items() if k != "jobs"}):
        if RE_SECRETS.search(text):
            fail("untrusted", f"{name}: a workflow-level `secrets.*` expression: {collapse(text)[:90]!r}")
if not any(f.startswith("untrusted:") for f in failures):
    ok("untrusted", "no attacker-controllable expression in run/env/with; no secrets.* outside the publish path")

# ---------------------------------------------------------------------------- concurrency
for name, doc in workflows.items():
    conc = doc.get("concurrency")
    if name == "build-app.yaml":
        continue
    if conc is None and name not in ("builder.yaml", "ci.yaml"):
        continue
    if not isinstance(conc, dict):
        fail("concurrency", f"{name}: no workflow-level `concurrency` mapping")
        continue
    if conc.get("cancel-in-progress") != CANCEL_EXPR:
        fail("concurrency", f"{name}: cancel-in-progress must be exactly {CANCEL_EXPR!r} (only pull request runs are cancelled), found {conc.get('cancel-in-progress')!r}")
    for job_id, job in jobs(doc).items():
        if "concurrency" in job:
            fail("concurrency", f"{name} job {job_id}: job-level concurrency is not expected (a cancelled publish job)")
if "builder.yaml" in workflows and (workflows["builder.yaml"].get("concurrency") or {}).get("group") != BUILDER_GROUP:
    fail("concurrency", "builder.yaml group must be exactly the pr / publish (main) / branch group expression: manual builds of other branches must not share the publish group")
if not any(f.startswith("concurrency:") for f in failures):
    ok("concurrency", "cancel-in-progress is pull-request-only everywhere; publish and branch builds have separate groups")

# ---------------------------------------------------------------------------- runners
n_runs = 0
for name, doc in workflows.items():
    for job_id, job in jobs(doc).items():
        if "runs-on" not in job:
            if not isinstance(job.get("uses"), str):
                fail("runners", f"{name} job {job_id}: no `runs-on`")
            continue
        n_runs += 1
        ro = job["runs-on"]
        matrix = (job.get("strategy") or {}).get("matrix")
        if isinstance(ro, str) and ro in ALLOWED_RUNNERS:
            continue
        if ro == "${{ matrix.os }}" and isinstance(matrix, str) and matrix in ALLOWED_MATRICES:
            continue
        fail("runners", f"{name} job {job_id}: runs-on {ro!r} (matrix {matrix!r}) is not one of {sorted(ALLOWED_RUNNERS)} or `${{{{ matrix.os }}}}` from the pinned matrix action; a public repository must not use self-hosted or floating runners")
if not any(f.startswith("runners:") for f in failures):
    ok("runners", f"{n_runs} jobs run on GitHub-hosted labels of the allow-list (or the pinned matrix action's os)")

# ---------------------------------------------------------------------------- pip
n_pip = 0
for name, doc in workflows.items():
    for job_id, job in jobs(doc).items():
        for s in steps_of(job):
            script = str(s.get("run", "")).replace("\\\n", " ")
            for line in script.splitlines():
                m = RE_PIP_INSTALL.search(line)
                if not m:
                    continue
                n_pip += 1
                cmd = re.split(r"&&|\|\||;|\|", line[m.end():])[0]
                try:
                    tokens = shlex.split(cmd, comments=True)
                except ValueError:
                    fail("pip", f"{name} job {job_id}: cannot parse `pip install{cmd}`")
                    continue
                reqs = [x for x in tokens if not x.startswith("-")]
                for tok in tokens:
                    if tok.startswith("-") and tok not in ALLOWED_PIP_FLAGS:
                        fail("pip", f"{name} job {job_id}: pip flag {tok!r} is not allowed (no -r/-e/-c, index or find-links options)")
                if not reqs:
                    fail("pip", f"{name} job {job_id}: `pip install` without a requirement")
                for r in reqs:
                    if not RE_PIN.match(r):
                        fail("pip", f"{name} job {job_id}: requirement {r!r} is not pinned as name==x.y.z (no ranges, URLs, git or paths)")
if not any(f.startswith("pip:") for f in failures):
    ok("pip", f"{n_pip} pip install commands, every requirement pinned with ==")

# ---------------------------------------------------------------------------- license
lic_path = ROOT / "LICENSE"
if lic_path.is_file():
    lic = lic_path.read_text(encoding="utf-8")
    if lic.splitlines()[:1] != ["MIT License"]:
        fail("license", "the first line of LICENSE must be `MIT License`")
    if not RE_LICENSE_COPYRIGHT.search(lic):
        fail("license", "LICENSE needs a line `Copyright (c) <4-digit year> thatguycleeb`")
    if LICENSE_PERMISSION not in " ".join(lic.split()):
        fail("license", f"LICENSE is missing the standard permission sentence ({LICENSE_PERMISSION!r})")
    if not any(f.startswith("license:") for f in failures):
        ok("license", "LICENSE: MIT License, Copyright (c) <year> thatguycleeb, standard permission sentence")

# ---------------------------------------------------------------------------- metadata
ry_path = ROOT / "repository.yaml"
if ry_path.is_file():
    ry_text = ry_path.read_text(encoding="utf-8")
    try:
        ry = yaml.safe_load(ry_text)
    except yaml.YAMLError:
        ry = None  # the files group reports a repository.yaml that does not parse
    if "@" in ry_text:
        fail("metadata", "repository.yaml contains an `@` (an email address?)")
    if isinstance(ry, dict):
        extra = set(ry) - REPOSITORY_YAML_KEYS
        if extra:
            fail("metadata", f"repository.yaml has keys {sorted(map(str, extra))}; only the keys {sorted(REPOSITORY_YAML_KEYS)} are allowed")
        if ry.get("url") != f"https://github.com/{REPO_SLUG}":
            fail("metadata", f"repository.yaml url must be exactly https://github.com/{REPO_SLUG}, found {ry.get('url')!r}")
        if "maintainer" in ry and not isinstance(ry["maintainer"], str):
            fail("metadata", "repository.yaml maintainer must be a plain string")
    if not any(f.startswith("metadata:") for f in failures):
        ok("metadata", "repository.yaml: only name/url/maintainer, the exact repository url, no email address")

# ---------------------------------------------------------------------------- ci
if "ci.yaml" in workflows:
    ci = jobs(workflows["ci.yaml"])
    static_runs = [collapse(s.get("run", "")) for s in steps_of(ci.get("static") or {})]
    for want in CI_STATIC_RUNS:
        if want not in static_runs:
            fail("ci", f"ci.yaml static job has no step running `{want}`")
    smoke_runs = [s.get("run", "").strip() for s in steps_of(ci.get("smoke") or {})]
    if CI_SMOKE_RUN not in smoke_runs:
        fail("ci", f"ci.yaml smoke job has no step running `{CI_SMOKE_RUN}`")
if not any(f.startswith("ci:") for f in failures):
    ok("ci", "ci.yaml runs the four checkers and the smoke suite (after the static job)")

# ---------------------------------------------------------------------------- dependabot
try:
    updates = (load_yaml(GH / "dependabot.yml") or {}).get("updates") or []
except (OSError, yaml.YAMLError):
    updates = []
for u in updates:
    days = (u.get("cooldown") or {}).get("default-days")
    if not isinstance(days, int) or days < 14:
        fail("dependabot", f"{u.get('package-ecosystem')}: needs `cooldown: default-days:` of at least 14, found {days!r}")
if not updates:
    fail("dependabot", "dependabot.yml has no update entries")
if not any(f.startswith("dependabot:") for f in failures):
    ok("dependabot", f"{len(updates)} update entries, each with a cooldown of at least 14 days")

# ---------------------------------------------------------------------------- dockerfile
df_path = ROOT / "nightmail" / "Dockerfile"
if not df_path.is_file():
    fail("dockerfile", "nightmail/Dockerfile is missing")
else:
    df_text = df_path.read_text(encoding="utf-8")
    logical = []  # instructions with continuation lines joined and comment lines dropped
    cur = ""
    for line in df_text.splitlines():
        if line.lstrip().startswith("#"):
            continue
        cur += line.rstrip("\\").rstrip() + " " if line.rstrip().endswith("\\") else line + "\n"
        if not line.rstrip().endswith("\\"):
            logical.append(" ".join(cur.split()))
            cur = ""
    logical = [x for x in logical if x]
    froms = [i for i, x in enumerate(logical) if x.upper().startswith("FROM ")]
    final = logical[froms[-1] + 1:] if froms else []
    arg_at = next((i for i, x in enumerate(final) if x == "ARG BUILD_VERSION"), None)
    apk_at = next((i for i, x in enumerate(final) if x.upper().startswith("RUN ") and "apk add" in x), None)
    if apk_at is None:
        fail("dockerfile", "the final stage has no `RUN apk add` (update this check if the packages moved)")
    elif arg_at is None or arg_at > apk_at:
        fail("dockerfile", "the final stage must declare `ARG BUILD_VERSION` before its `RUN apk add` (a new app version must not reuse a cached package layer)")
    m = re.search(r'org\.opencontainers\.image\.licenses="([^"]*)"', " ".join(logical))
    if not m:
        fail("dockerfile", "no org.opencontainers.image.licenses label")
    else:
        ids = {x for x in re.split(r"\s+(?:AND|OR)\s+", m.group(1).strip()) if x}
        if ids != EXPECTED_LICENSES:
            fail("dockerfile", f"licenses label names {sorted(ids)}, expected exactly {sorted(EXPECTED_LICENSES)} (the software NOTICE.md lists)")
    # Stage-aware view of the COPY instructions: (stage name or None) -> [(--from value or None, sources, destination)].
    stage_copies = {}
    stage_now = None
    final_stage = None
    for x in logical:
        words = x.split()
        if words[0].upper() == "FROM":
            stage_now = next((words[i + 1] for i, w in enumerate(words[:-1]) if w.upper() == "AS"), f"#{len(stage_copies)}")
            final_stage = stage_now
            stage_copies[stage_now] = []
        elif words[0].upper() == "COPY" and stage_now is not None:
            flags = [w for w in words[1:] if w.startswith("--")]
            args = [w for w in words[1:] if not w.startswith("--")]
            frm = next((f.split("=", 1)[1] for f in flags if f.startswith("--from=")), None)
            if len(args) >= 2:
                stage_copies[stage_now].append((frm, args[:-1], args[-1]))
    # A symbolic --chmod with the conditional `X` is applied wrongly by older engines (see the message), so none may be used.
    for x in logical:
        if x.split()[0].upper() in ("COPY", "ADD"):
            for mode in re.findall(r"--chmod=(\S+)", x):
                if "X" in mode and not re.fullmatch(r"[0-7]{3,4}", mode):
                    fail("dockerfile", f"`--chmod={mode}` uses the symbolic `X`, which BuildKit 0.20 (Docker 28.0.4, the engine on GitHub's ubuntu-24.04 runner) does not apply below the copied directory (nested directories lose the execute bit and the unprivileged user cannot read them): normalise modes in the stage that produces the files (`RUN chmod -R u=rwX,go=rX <dir>`) and copy without --chmod, or use an octal mode for a single file")

    def local_sources(stage):  # sources the stage copies from the build context (no --from)
        return [s for frm, srcs, _ in stage_copies.get(stage, []) if frm is None for s in srcs]

    def lands_at(src, dst):  # does the final stage put the build-context file `src` at `dst`?
        for frm, srcs, dest in stage_copies.get(final_stage, []):
            if not (dst == dest or dst.startswith(dest.rstrip("/") + "/")):
                continue
            if frm is None:
                if src in srcs:
                    return True
            elif any(src == s or src.startswith(s.rstrip("/") + "/") for s in local_sources(frm)):
                return True  # copied into the stage `frm` from the build context, and from there to dst
        return False

    for src, dst in (("NOTICE.md", "/opt/nightmail/NOTICE.md"), ("licenses/AGPL-3.0.txt", "/opt/nightmail/licenses/AGPL-3.0.txt")):
        if not lands_at(src, dst):
            fail("dockerfile", f"the Dockerfile must COPY {src} to {dst}")
        if not (ROOT / "nightmail" / src).is_file():
            fail("dockerfile", f"nightmail/{src} is missing")
    agpl = ROOT / "nightmail" / "licenses" / "AGPL-3.0.txt"
    if agpl.is_file():
        digest = hashlib.sha256(agpl.read_bytes()).hexdigest()
        if digest != AGPL_SHA256:
            fail("dockerfile", f"nightmail/licenses/AGPL-3.0.txt has sha256 {digest}, expected the Garage v2.3.0 LICENSE ({AGPL_SHA256})")
        elif "GNU AFFERO GENERAL PUBLIC LICENSE" not in agpl.read_text(encoding="utf-8"):
            fail("dockerfile", "nightmail/licenses/AGPL-3.0.txt does not contain the AGPL title")
    notice = ROOT / "nightmail" / "NOTICE.md"
    if notice.is_file():
        nt = notice.read_text(encoding="utf-8")
        for needle in NOTICE_MUST_NAME:
            if needle not in nt:
                fail("dockerfile", f"nightmail/NOTICE.md does not name {needle!r}")
        for needle in NOTICE_MUST_NOT_SAY:
            if needle in nt:
                fail("dockerfile", f"nightmail/NOTICE.md still says {needle!r} (each release reinstalls the packages)")
if not any(f.startswith("dockerfile:") for f in failures):
    ok("dockerfile", "ARG BUILD_VERSION before apk add; no symbolic --chmod with X; SPDX licenses label; NOTICE.md and the AGPL text copied into the image and verified")

# ---------------------------------------------------------------------------- links
n_links = 0
for fname in ("README.md", "PUBLISHING.md"):
    path = ROOT / fname
    if not path.is_file():
        continue
    for m in re.finditer(r"\]\(([^)\s#]+)(?:#[^)\s]*)?\)", path.read_text(encoding="utf-8")):
        target = m.group(1)
        if re.match(r"^[a-z][a-z0-9+.-]*:", target):
            continue
        n_links += 1
        if not (ROOT / target).exists():
            fail("links", f"{fname}: relative link {target!r} does not exist")
if not any(f.startswith("links:") for f in failures):
    ok("links", f"{n_links} relative links in README.md and PUBLISHING.md exist")

# ---------------------------------------------------------------------------- history
if HISTORY:
    try:
        out = subprocess.run(
            ["git", "-C", str(ROOT), "log", "--all", "--format=%h%x09%ae%x09%ce"],
            check=True, capture_output=True, text=True,
        ).stdout
    except (OSError, subprocess.CalledProcessError):
        out = None
        fail("history", "cannot read the git history (no git, or ROOT is not a repository)")
    if out is not None:
        rows = [r.split("\t") for r in out.splitlines() if r.strip()]
        bad = [r[0] for r in rows if len(r) != 3 or not (RE_NOREPLY.match(r[1]) and RE_NOREPLY.match(r[2]))]
        if not rows:
            fail("history", "the repository has no commits")
        elif bad:
            # Never print an address: the output may end up in a public log.
            fail("history", f"{len(bad)} of {len(rows)} commits have an author or committer email that is not the GitHub noreply address: {' '.join(bad)}")
        else:
            ok("history", f"all {len(rows)} commits (git log --all) have the GitHub noreply address as author and committer")

# ---------------------------------------------------------------------------- result
if pending:
    print(f"\n{len(pending)} item(s) PENDING (allowed by --allow-pending)")
if failures:
    print(f"\n{len(failures)} check(s) FAILED")
    sys.exit(1)
print("\nall checks passed")
