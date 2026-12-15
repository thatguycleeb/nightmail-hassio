#!/usr/bin/env python3
"""Drift checker for the app's documentation (offline, standalone; needs PyYAML).

    python3 -I tests/check-docs.py [APP_DIR]        APP_DIR defaults to ../nightmail next to this file

Fails (exit 1, one FAIL line per problem) when the docs and the product disagree:

  options     every option in config.yaml (options + schema) has an entry in translations/en.yaml and is named
              as `option` in DOCS.md, with its default in the DOCS.md options table; the translations hold no
              option that does not exist; `network:` keys are ports of config.yaml
  changelog   CHANGELOG.md has an entry for the config.yaml version; DOCS.md names the pinned upstream commit
              of the Dockerfile
  commands    every nightmail-* helper named in DOCS.md/README.md/CHANGELOG.md is in rootfs/usr/local/bin, and
              every helper in that directory is documented in DOCS.md
  quotes      every line between <!-- quote:START --> and <!-- quote:END --> in DOCS.md occurs verbatim in the
              shell sources under rootfs (see QUOTES below for the exact rules)
  paths       every /data/... path in DOCS.md occurs in the sources (variables such as $NM_SECRETS expanded)
  links       relative markdown links exist; external links are on the ALLOWED_URLS list below
  facts       numbers and names in the prose that come from code appear in both places (FACTS below)
  hygiene     DOCS.md has the required headings in order and at most MAX_DOCS_LINES lines; docs are ASCII

QUOTES. DOCS.md quotes log lines and messages from the code so that they can be found by searching the Log tab.
Put them in a fenced block inside a quote region. For each non-blank line in the region:
  - a leading "[nightmail] " (and then "ERROR: " or "WARNING: ") is the prefix the logging functions print;
    the prefix itself must exist in the sources, and is not part of the text compared;
  - the rest is split at <placeholder> tokens and at "..." (an elision); every piece that holds a letter or
    digit, trimmed, must occur verbatim in one source file (shell escapes \\" and \\$ are undone first, and
    $NM_* path variables are expanded, so "$NM_SECRETS/x" matches "/data/secrets/x").
"""
import re
import sys
from pathlib import Path

import yaml

MAX_DOCS_LINES = 450
ALLOWED_URLS = {
    "https://github.com/anomalyco/nightmail",
}
REQUIRED_HEADINGS = [
    "What this is",
    "Before you install",
    "First run, step by step",
    "Options reference",
    "Network and HTTPS",
    "Data, backups and secrets",
    "Sending real email",
    "Helper commands",
    "Logs",
    "Updating",
    "What has and has not been verified",
]
# (text that must be in DOCS.md, where it must also be, text that must be there). where: rootfs | config | dockerfile
FACTS = [
    ("up to 20 refusals", "rootfs", "NM_SIGNIN_STARTUP_MAX=20"),
    ("last 24 hours", "rootfs", "NM_SIGNIN_WINDOW_HOURS=24"),
    ("every 10 seconds", "rootfs", "nm_positive_int NM_SIGNIN_INTERVAL 10"),
    ("whole number from 1 to 9999", "rootfs", "whole number from 1 to 9999"),
    ("at most 200 rows", "rootfs", 'nm_signin_sql table "$((10#$hours))" 200 0'),
    ("[ALTERED: do not copy]", "rootfs", "[ALTERED: do not copy]"),
    ('Outcomes "signed_in..." were admitted', "rootfs", 'Outcomes "signed_in..." were admitted'),
    ("contains a comma", "rootfs", "contains a comma"),
    ('"is empty"', "rootfs", "is empty"),
    ('"is not a string"', "rootfs", "is not a string"),
    ("must be 1 to 65535", "rootfs", "must be 1-65535"),
    ("`http://127.0.0.1:8787`", "rootfs", "NM_DEFAULT_PUBLIC_URL=http://127.0.0.1:8787"),
    ("mode 0600", "rootfs", "chmod 0600"),
    ("`/health/ready`", "config", "/health/ready"),
    ("`backup: cold`", "config", "backup: cold"),
    ("`amd64` and `aarch64`", "config", "- aarch64"),
    ("`amd64` and `aarch64`", "config", "- amd64"),
    ("PostgreSQL 17", "dockerfile", "postgresql17"),
    ("port 8787", "config", '"8787/tcp": 8787'),
]

failures = []
passes = []


def fail(msg):
    failures.append(msg)
    print(f"FAIL  {msg}")


def ok(msg):
    passes.append(msg)
    print(f"ok    {msg}")


def read(path):
    return Path(path).read_text(encoding="utf-8")


def source_files(rootfs):
    return sorted(p for p in rootfs.rglob("*") if p.is_file())


def normalise(text, variables):
    """The text as the user would see it in a log: shell escapes undone, path variables expanded."""
    text = text.replace('\\"', '"').replace("\\$", "$")
    for name in sorted(variables, key=len, reverse=True):
        text = text.replace("${" + name + "}", variables[name])
        text = re.sub(r"\$" + name + r"(?![A-Za-z0-9_])", lambda _m, v=variables[name]: v, text)
    return text


def main(app):
    app = Path(app).resolve()
    config_path = app / "config.yaml"
    docs_path = app / "DOCS.md"
    required = [config_path, docs_path, app / "README.md", app / "CHANGELOG.md", app / "translations" / "en.yaml",
                app / "Dockerfile", app / "rootfs"]
    missing = [str(p) for p in required if not p.exists()]
    if missing:
        print("FAIL  missing: " + ", ".join(missing))
        return 1

    config_text = read(config_path)
    config = yaml.safe_load(config_text)
    docs = read(docs_path)
    readme = read(app / "README.md")
    changelog = read(app / "CHANGELOG.md")
    dockerfile = read(app / "Dockerfile")
    tr_text = read(app / "translations" / "en.yaml")
    tr = yaml.safe_load(tr_text)
    rootfs = app / "rootfs"
    files = source_files(rootfs)

    raw = {p: read(p) for p in files}
    variables = {}
    for text in raw.values():
        for m in re.finditer(r"^(NM_[A-Z_]+)=((?:/|https?://)[^\s#]*)\s*$", text, re.M):
            variables[m.group(1)] = m.group(2)
    corpus = []
    for text in raw.values():
        corpus.append(text)
        corpus.append(normalise(text, variables))

    def in_sources(s):
        return any(s in c for c in corpus)

    print(f"checking {app} ({len(files)} source files under rootfs, {len(variables)} path variables expanded)")

    # ---- options ---------------------------------------------------------------------------------
    options = config.get("options") or {}
    schema = config.get("schema") or {}
    names = sorted(set(options) | set(schema))
    if sorted(options) != sorted(schema):
        fail(f"config.yaml: options and schema list different keys: {sorted(set(options) ^ set(schema))}")
    tr_conf = (tr or {}).get("configuration") or {}
    for name in names:
        entry = tr_conf.get(name)
        if not isinstance(entry, dict) or not str(entry.get("name", "")).strip() or not str(entry.get("description", "")).strip():
            fail(f"translations/en.yaml: option {name} has no name and description")
        if f"`{name}`" not in docs:
            fail(f"DOCS.md: option `{name}` is not mentioned")
    for name in sorted(set(tr_conf) - set(names)):
        fail(f"translations/en.yaml: {name} is not an option in config.yaml")
    for name, entry in tr_conf.items():
        extra = set(entry) - {"name", "description"} if isinstance(entry, dict) else set()
        if extra:
            fail(f"translations/en.yaml: option {name} has unexpected keys {sorted(extra)}")
    if not [f for f in failures if f.startswith(("translations", "config.yaml: options", "DOCS.md: option"))]:
        ok(f"options: {len(names)} options in config.yaml, translations/en.yaml and DOCS.md agree ({', '.join(names)})")

    # defaults in the DOCS.md options table
    rows = {}
    for line in docs.splitlines():
        m = re.match(r"^\|\s*`([a-z_0-9]+)`\s*\|([^|]*)\|", line)
        if m:
            rows[m.group(1)] = m.group(2).strip()
    before = len(failures)
    for name in names:
        value = options.get(name)
        if value is None or value == "":
            expect = "empty"
        elif value == []:
            expect = "empty list"
        elif isinstance(value, bool):
            expect = f"`{str(value).lower()}`"
        else:
            expect = f"`{value}`"
        if name not in rows:
            fail(f"DOCS.md: no options table row for `{name}`")
        elif rows[name] != expect:
            fail(f"DOCS.md: default of `{name}` is {rows[name]!r} in the table, config.yaml says {expect!r}")
    if len(failures) == before:
        ok(f"defaults: all {len(names)} options table rows show the config.yaml default")

    # ports
    tr_net = (tr or {}).get("network") or {}
    ports = config.get("ports") or {}
    bad = set(tr_net) ^ set(ports)
    if bad:
        fail(f"translations/en.yaml network: ports differ from config.yaml ports: {sorted(bad)}")
    else:
        ok(f"network: translations describe exactly the ports of config.yaml ({', '.join(ports)})")

    # ---- changelog and pinned commit -------------------------------------------------------------
    version = str(config.get("version"))
    m = re.search(r"^##\s+\[?" + re.escape(version) + r"\]?\s*$(.*?)(?=^##\s|\Z)", changelog, re.M | re.S)
    if not m or not re.search(r"^\s*[-*]\s+\S", m.group(1), re.M):
        fail(f"CHANGELOG.md: no '## {version}' entry with a bullet list (config.yaml version is {version})")
    else:
        ok(f"changelog: entry for version {version} with {len(re.findall(r'^\s*[-*]\s', m.group(1), re.M))} bullets")
    ref = re.search(r"^ARG NIGHTMAIL_REF=([0-9a-f]{40})\s*$", dockerfile, re.M)
    if not ref:
        fail("Dockerfile: no 'ARG NIGHTMAIL_REF=<40 hex>' line")
    elif ref.group(1) not in docs or ref.group(1) not in changelog:
        fail(f"DOCS.md and CHANGELOG.md must both name the pinned upstream commit {ref.group(1)}")
    else:
        ok(f"pin: DOCS.md and CHANGELOG.md name the Dockerfile's upstream commit {ref.group(1)[:12]}...")
    tm = re.search(r"stop timeout (\d+) seconds", changelog)
    if tm and int(tm.group(1)) != config.get("timeout"):
        fail(f"CHANGELOG.md says stop timeout {tm.group(1)} seconds, config.yaml timeout is {config.get('timeout')}")

    # ---- helper commands -------------------------------------------------------------------------
    bin_dir = rootfs / "usr" / "local" / "bin"
    helpers = {p.name for p in bin_dir.iterdir()} if bin_dir.is_dir() else set()
    before = len(failures)
    for label, text in (("DOCS.md", docs), ("README.md", readme), ("CHANGELOG.md", changelog)):
        for cmd in sorted(set(re.findall(r"(?<![\w/.-])nightmail-[a-z]+\b", text))):
            if cmd not in helpers:
                fail(f"{label}: names the command {cmd}, which is not in rootfs/usr/local/bin ({sorted(helpers)})")
    for cmd in sorted(helpers):
        if not re.search(r"(?<![\w/.-])" + re.escape(cmd) + r"\b", docs):
            fail(f"DOCS.md: does not document the helper command {cmd}")
    if len(failures) == before:
        ok(f"commands: DOCS.md/README.md/CHANGELOG.md name only real helpers, and DOCS.md documents all of: {', '.join(sorted(helpers))}")

    # ---- quotes ----------------------------------------------------------------------------------
    starts, ends = docs.count("<!-- quote:START -->"), docs.count("<!-- quote:END -->")
    regions = re.findall(r"<!-- quote:START -->(.*?)<!-- quote:END -->", docs, re.S)
    if starts != ends or starts != len(regions) or starts == 0:
        fail(f"DOCS.md: quote markers are unbalanced or missing (START={starts}, END={ends}, regions={len(regions)})")
    prefixes = ["[nightmail] ERROR: ", "[nightmail] WARNING: ", "[nightmail] "]
    checked = pieces = 0
    before = len(failures)
    for region in regions:
        for line in region.splitlines():
            line = line.rstrip()
            if not line.strip() or line.strip().startswith("```"):
                continue
            body = line
            for prefix in prefixes:
                if line.startswith(prefix):
                    if not in_sources(prefix):
                        fail(f"DOCS.md quote: the prefix {prefix!r} is not printed by the sources: {line[:80]!r}")
                    body = line[len(prefix):]
                    break
            checked += 1
            for piece in re.split(r"<[^<>]+>|\.\.\.", body):
                piece = piece.strip()
                if not re.search(r"[A-Za-z0-9]", piece):
                    continue
                pieces += 1
                if not in_sources(piece):
                    fail(f"DOCS.md quote not found in the sources: {piece[:110]!r}")
    if checked and len(failures) == before:
        ok(f"quotes: {checked} quoted lines ({pieces} verbatim pieces) all occur in the sources under rootfs")
    elif not checked:
        fail("DOCS.md: no quoted lines found")

    # ---- paths -----------------------------------------------------------------------------------
    paths = set()
    for p in re.findall(r"/data/[A-Za-z0-9_./-]+", docs):
        paths.add(p.rstrip(".,:;)/"))
    before = len(failures)
    for p in sorted(paths):
        if not in_sources(p):
            fail(f"DOCS.md: the path {p} does not occur in the sources")
    secrets = set(re.findall(r"nm_ensure_secret (\w+)", "\n".join(raw.values()))) | {"oidc_client_key.json"}
    for s in sorted(secrets):
        if f"`{s}`" not in docs:
            fail(f"DOCS.md: the secret file `{s}` that the code creates is not listed")
    if len(failures) == before:
        ok(f"paths: {len(paths)} /data paths found in the sources; all {len(secrets)} secret files the code creates are listed")

    # ---- links -----------------------------------------------------------------------------------
    before = len(failures)
    nlinks = 0
    for label, text in (("DOCS.md", docs), ("README.md", readme), ("CHANGELOG.md", changelog)):
        for target in re.findall(r"\]\(([^)\s]+)\)", text):
            nlinks += 1
            if target.startswith("#"):
                continue
            if re.match(r"^[a-z][a-z0-9+.-]*:", target):
                if target not in ALLOWED_URLS:
                    fail(f"{label}: link {target} is not on the verified list of the checker")
            elif not (app / target.split("#")[0]).exists():
                fail(f"{label}: relative link {target} does not exist")
    if len(failures) == before:
        ok(f"links: {nlinks} markdown links, all relative targets exist or the URL is on the verified list")

    # ---- facts -----------------------------------------------------------------------------------
    where = {"rootfs": None, "config": config_text, "dockerfile": dockerfile}
    before = len(failures)
    for doc_text, kind, code_text in FACTS:
        if doc_text not in docs:
            fail(f"fact: DOCS.md no longer says {doc_text!r}")
        found = in_sources(code_text) if kind == "rootfs" else code_text in where[kind]
        if not found:
            fail(f"fact: {code_text!r} is not in the {kind} (DOCS.md says {doc_text!r})")
    if len(failures) == before:
        ok(f"facts: {len(FACTS)} statements in DOCS.md match the code, config.yaml or Dockerfile")

    # ---- hygiene ---------------------------------------------------------------------------------
    before = len(failures)
    headings = [h.strip() for h in re.findall(r"^## (.+)$", docs, re.M)]
    cursor = -1
    for want in REQUIRED_HEADINGS:
        if want not in headings:
            fail(f"DOCS.md: heading '## {want}' is missing")
        elif headings.index(want) < cursor:
            fail(f"DOCS.md: heading '## {want}' is out of order")
        else:
            cursor = headings.index(want)
    nlines = len(docs.splitlines())
    if nlines > MAX_DOCS_LINES:
        fail(f"DOCS.md has {nlines} lines (limit {MAX_DOCS_LINES})")
    for label, text in (("DOCS.md", docs), ("README.md", readme), ("CHANGELOG.md", changelog), ("translations/en.yaml", tr_text)):
        bad = sorted({c for c in text if ord(c) > 127})
        if bad:
            fail(f"{label}: non-ASCII characters {bad[:5]!r}")
    if len(failures) == before:
        ok(f"hygiene: all {len(REQUIRED_HEADINGS)} headings in order, DOCS.md {nlines} lines (limit {MAX_DOCS_LINES}), all docs ASCII")

    print()
    if failures:
        print(f"{len(failures)} problem(s), {len(passes)} check group(s) passed")
        return 1
    print(f"all {len(passes)} check groups passed")
    return 0


if __name__ == "__main__":
    target = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent / "nightmail"
    sys.exit(main(target))
