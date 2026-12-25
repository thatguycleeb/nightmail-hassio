#!/usr/bin/env python3
r"""Drift checker for the app's documentation (offline, standalone; needs PyYAML).

    python3 -I tests/check-docs.py [APP_DIR]        APP_DIR defaults to ../nightmail next to this file

Fails (exit 1, one FAIL line per problem) when the docs and the product disagree:

  options     every option in config.yaml (options + schema) has an entry in translations/en.yaml and is named
              as `option` in DOCS.md, with its default in the DOCS.md options table; the translations hold no
              option that does not exist; `network:` keys are ports of config.yaml
  changelog   CHANGELOG.md has an entry for the config.yaml version; DOCS.md names the pinned upstream commit
              of the Dockerfile
  commands    every nightmail-* helper named in DOCS.md/README.md/CHANGELOG.md is in rootfs/usr/local/bin, and
              every helper in that directory is documented in DOCS.md
  quotes      every line between <!-- quote:START --> and <!-- quote:END --> in DOCS.md occurs in the shell
              sources under rootfs (rules below); the same rules apply to the lines before the table in an
              <!-- example:START --> ... <!-- example:END --> region
  examples    in an example region the psql table header must list the columns of the SELECT in signin.sh,
              in that order, and the prose "The columns are ..." must list the same names; the data rows and
              the row count are illustrative and are NOT checked
  halts       every `<option> '<value>' is not valid/invalid` message in the sources is quoted in DOCS.md
  paths       every /data/... path in DOCS.md occurs in the sources (variables such as $NM_SECRETS expanded)
  links       relative markdown links exist; external links are on the ALLOWED_URLS list below
  facts       numbers and names in the prose that come from the code are compared with the code
              (FACT_VALUES: the captured values must be EQUAL; FACT_STRINGS: the text must exist on both sides)
  hygiene     DOCS.md has the required headings in order and at most MAX_DOCS_LINES lines; docs are ASCII

QUOTES. DOCS.md quotes log lines and messages from the code so that they can be found by searching the Log tab.
Put them in a fenced block inside a quote region. For each non-blank line in the region:
  - a leading "[nightmail] " (and then "ERROR: " or "WARNING: ") is the prefix the logging functions print;
    the prefix itself must exist in the sources and is not part of the text compared;
  - the rest is split at <placeholder> tokens and at "..." (an elision) into pieces. ALL pieces of one doc line
    must occur, in order, in ONE physical line of ONE source file (shell escapes \" and \$ are undone and
    $NM_* path variables are expanded first, so "$NM_SECRETS/x" matches "/data/secrets/x"). A piece is trimmed
    next to an elision and at the ends of the line, and exact next to a placeholder. The code between two
    pieces that a <placeholder> stands for must contain an interpolation ($..., %s, %d or \(...) in the source;
    only "..." may skip other text. So a line cannot be assembled from fragments of different source lines.

WHAT THIS DOES NOT CHECK (read the docs yourself when you change these):
  - upstream facts and numbers that are not in this repository: the Supervisor's 120 second startup timeout (read from
    supervisor/apps/app.py, STARTUP_TIMEOUT), the 40 requests/minute sign-in limit, the 7 day
    session, outcome names other than method_required, JOB_DRAIN, CONFIG_INVALID, Origin/X-Forwarded-For behaviour,
    what Nightmail does in simulated mode;
  - measurements and test counts: "about 411 checks", memory, log volume;
  - Home Assistant UI wording and menu paths, and the container or host path names of a real installation;
  - the severity prefix (ERROR/WARNING/none) against the function that prints the line, and what a <placeholder>
    contains beyond "an interpolation exists there";
  - docker command lines (only the helper names in them), the data rows of example output, and prose wording.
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
# Existence on both sides: (text that must be in DOCS.md, where it must also be, text that must be there).
# where: rootfs | config | dockerfile
FACT_STRINGS = [
    ("[ALTERED: do not copy]", "rootfs", "[ALTERED: do not copy]"),
    ("contains a comma", "rootfs", "contains a comma"),
    ('"is empty"', "rootfs", "is empty"),
    ('"is not a string"', "rootfs", "is not a string"),
    ("`method_required`", "rootfs", "method_required"),
    ("`http://127.0.0.1:8787`", "rootfs", "NM_DEFAULT_PUBLIC_URL=http://127.0.0.1:8787"),
    ("`/health/ready`", "dockerfile", "http://127.0.0.1:8787/health/ready"),
    ("`https://` URL", "rootfs", "It must be an https:// URL"),
    ("It must not be empty", "rootfs", "and must not be empty"),
    ("single spaces", "rootfs", "separated by single spaces"),
]
# Values that must be EQUAL: (regex in DOCS.md, where, regex in the code). Every capture group of the first
# regex is compared with the same group of the second; "{1}" in the code regex stands for the first DOCS value.
# With no group in the code regex the (substituted) pattern must just occur. DOCS.md's first match is used.
FACT_VALUES = [
    (r"up to (\d+) refusals", "rootfs", r"NM_SIGNIN_STARTUP_MAX=(\d+)"),
    (r"last (\d+) hours", "rootfs", r"NM_SIGNIN_WINDOW_HOURS=(\d+)"),
    (r"every (\d+) seconds", "rootfs", r"nm_positive_int NM_SIGNIN_INTERVAL (\d+)"),
    (r"whole number from 1 to (\d+), default (\d+)", "rootfs", r"whole number from 1 to (\d+), default (\d+)\)"),
    (r"default (\d+), at most", "rootfs", r"local hours=\$\{1:-(\d+)\}"),
    (r"at most (\d+) rows", "rootfs", r'nm_signin_sql table "\$\(\(10#\$hours\)\)" (\d+) 0'),
    (r"it must be 1 to (\d+)\)", "rootfs", r"must be 1-(\d+)\)"),
    (r"mode (0\d{3})", "rootfs", r"chmod {1}\b"),
    (r"listens on port (\d+)", "config", r'"(\d+)/tcp": \d+'),
    (r"exposed on host port (\d+)", "config", r'"\d+/tcp": (\d+)'),
    (r"PostgreSQL (\d+)", "dockerfile", r"postgresql(\d+)\b"),
    (r"`backup: (\w+)`", "config", r"^backup: (\w+)"),
    (r"single spaces \(no tabs or double spaces, at most (\d+) characters", "rootfs", r"and at most (\d+) characters\. Leave it empty"),
    # the Docker health check (Dockerfile HEALTHCHECK), compared as numbers of seconds
    (r"at an interval of (\d+) seconds(?= \(at an interval)", "dockerfile", r"^HEALTHCHECK .*--interval=(\d+)s\b"),
    (r"at an interval of (\d+) seconds until the first success", "dockerfile", r"^HEALTHCHECK .*--start-interval=(\d+)s\b"),
    (r"longer than (\d+) seconds counts as failed", "dockerfile", r"^HEALTHCHECK .*--timeout=(\d+)s\b"),
    (r"after (\d+) failed checks in a row", "dockerfile", r"^HEALTHCHECK .*--retries=(\d+)\b"),
    (r"for up to (\d+) seconds after a start", "dockerfile", r"^HEALTHCHECK .*--start-period=(\d+)s\b"),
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


def split_items(body):
    """A quote line as alternating ("text", t) and ("gap", "ph" | "el") items, whitespace trimmed as the rules say."""
    tokens = re.split(r"(<[^<>]+>|\.\.\.)", body)
    items = []
    for n, token in enumerate(tokens):
        if n % 2:
            items.append(("gap", "el" if token == "..." else "ph"))
        else:
            before = tokens[n - 1] if n else None
            after = tokens[n + 1] if n + 1 < len(tokens) else None
            if before is None or before == "...":
                token = token.lstrip()
            if after is None or after == "...":
                token = token.rstrip()
            if token:
                items.append(("text", token))
    return items


INTERPOLATION = re.compile(r"\$|%[sd]|\\\(")


def match_line(items, line):
    """True when the text pieces occur in order in `line` and each <placeholder> gap holds an interpolation."""
    pos = 0
    seen_text = False
    gap = None
    for kind, value in items:
        if kind == "gap":
            gap = value
            continue
        idx = line.find(value, pos)
        if idx < 0:
            return False
        if gap == "ph" and seen_text and not INTERPOLATION.search(line[pos:idx]):
            return False
        pos = idx + len(value)
        seen_text = True
        gap = None
    if gap == "ph" and seen_text and not INTERPOLATION.search(line[pos:]):
        return False
    return seen_text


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

    src_lines = []
    for text in raw.values():
        for line in text.splitlines():
            src_lines.append(line)
            src_lines.append(normalise(line, variables))

    def line_in_sources(items):
        return any(match_line(items, line) for line in src_lines)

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

    # ---- quotes and examples ---------------------------------------------------------------------
    starts, ends = docs.count("<!-- quote:START -->"), docs.count("<!-- quote:END -->")
    regions = re.findall(r"<!-- quote:START -->(.*?)<!-- quote:END -->", docs, re.S)
    if starts != ends or starts != len(regions) or starts == 0:
        fail(f"DOCS.md: quote markers are unbalanced or missing (START={starts}, END={ends}, regions={len(regions)})")
    estarts, eends = docs.count("<!-- example:START -->"), docs.count("<!-- example:END -->")
    examples = re.findall(r"<!-- example:START -->(.*?)<!-- example:END -->", docs, re.S)
    if estarts != eends or estarts != len(examples):
        fail(f"DOCS.md: example markers are unbalanced (START={estarts}, END={eends}, regions={len(examples)})")
    prefixes = ["[nightmail] ERROR: ", "[nightmail] WARNING: ", "[nightmail] "]
    counters = {"lines": 0, "pieces": 0}
    before = len(failures)

    def check_quote_line(line, where):
        body = line
        for prefix in prefixes:
            if line.startswith(prefix):
                if not in_sources(prefix):
                    fail(f"DOCS.md {where}: the prefix {prefix!r} is not printed by the sources: {line[:80]!r}")
                body = line[len(prefix):]
                break
        items = split_items(body)
        counters["lines"] += 1
        counters["pieces"] += sum(1 for kind, _ in items if kind == "text")
        if not line_in_sources(items):
            fail(f"DOCS.md {where}: no single source line holds these pieces in order: {line[:120]!r}")

    def region_lines(region):
        return [ln.rstrip() for ln in region.splitlines() if ln.strip() and not ln.strip().startswith("```")]

    for region in regions:
        for line in region_lines(region):
            check_quote_line(line, "quote")
    if regions and len(failures) == before:
        ok(f"quotes: {counters['lines']} quoted lines ({counters['pieces']} pieces) each found, in order, in one line of one source file under rootfs")
    elif not regions:
        fail("DOCS.md: no quoted lines found")

    # every option-named "... 'value' is not valid / is invalid" halt in the sources is quoted in DOCS.md
    halting = sorted(set(re.findall(r"([a-z_]+) '[^']*' is (?:not valid|invalid)", "\n".join(raw.values()))) |
                     set(re.findall(r"([a-z_]+) '\$\w+' is (?:not valid|invalid)", "\n".join(raw.values()))))
    quoted = "\n".join("\n".join(region_lines(r)) for r in regions)
    before_cov = len(failures)
    for name in halting:
        if f"[nightmail] ERROR: {name} '" not in quoted:
            fail(f"DOCS.md: the source halts the app for a bad {name} but no quoted '[nightmail] ERROR: {name} '...' line shows it")
    if halting and len(failures) == before_cov:
        ok(f"halts: all {len(halting)} option halts of the sources are quoted in DOCS.md ({', '.join(halting)})")
    elif not halting:
        fail("halts: found no option halt messages in the sources (the pattern is out of date)")

    # example regions: the lines before the psql table are quotes; the table header is checked against the SELECT
    before = len(failures)
    sql_text = ""
    for text in raw.values():
        if "nm_signin_sql()" in text:
            sql_text = text[text.index("nm_signin_sql()"):]
    columns = []
    for region in examples:
        lines = region_lines(region)
        sep = next((n for n, ln in enumerate(lines) if re.match(r"^-+(\+-+)+\s*$", ln)), None)
        if sep is None or sep == 0:
            fail("DOCS.md example: no psql table (header row followed by a ---+--- line) found")
            continue
        for line in lines[:sep - 1]:
            check_quote_line(line, "example")
        columns = [c.strip() for c in lines[sep - 1].split("|")]
        pos = sql_text.find("SELECT")
        for col in columns:
            m = re.compile(r"\bAS\s+" + re.escape(col) + r"\b|(?<![\w])" + re.escape(col) + r",").search(sql_text, pos)
            if not m:
                fail(f"DOCS.md example: column {col!r} is not in the SELECT of nm_signin_sql, in this order")
                break
            pos = m.end()
    if examples:
        m = re.search(r"The columns are (.*?)\. ", docs)
        listed = re.findall(r"`(\w+)`", m.group(1)) if m else []
        if listed != columns:
            fail(f"DOCS.md: 'The columns are ...' lists {listed}, the example table shows {columns}")
        if len(failures) == before:
            ok(f"examples: {len(examples)} example region(s); table columns {', '.join(columns)} match the SELECT in order and the prose; data rows are illustrative (not checked)")
    else:
        fail("DOCS.md: no <!-- example:START --> region (the nightmail-signins output example) found")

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
    for doc_text, kind, code_text in FACT_STRINGS:
        if doc_text not in docs:
            fail(f"fact: DOCS.md no longer says {doc_text!r}")
        found = in_sources(code_text) if kind == "rootfs" else code_text in where[kind]
        if not found:
            fail(f"fact: {code_text!r} is not in the {kind} (DOCS.md says {doc_text!r})")
    shown = []
    for doc_re, kind, code_re in FACT_VALUES:
        dm = re.search(doc_re, docs)
        if not dm:
            fail(f"fact: DOCS.md no longer matches /{doc_re}/")
            continue
        wanted = dm.groups()
        pattern = code_re.replace("{1}", re.escape(wanted[0]))
        texts = [t for t in corpus] if kind == "rootfs" else [where[kind]]
        got = None
        for text in texts:
            cm = re.search(pattern, text, re.M)
            if cm:
                got = cm.groups()
                break
        if got is None:
            fail(f"fact: the {kind} has nothing matching /{pattern}/ (DOCS.md says {dm.group(0)!r})")
        elif got and got != wanted[:len(got)]:
            fail(f"fact: DOCS.md says {dm.group(0)!r} but the {kind} says {got}")
        else:
            shown.append(dm.group(0))
    # the short translations descriptions repeat the rules of the three options Nightmail validates
    def source_number(pattern):
        for text in corpus:
            m = re.search(pattern, text)
            if m:
                return m.group(1)
        return None

    def tr_desc(name):
        return " ".join(str((tr_conf.get(name) or {}).get("description", "")).split())

    acr_max = source_number(r"and at most (\d+) characters\. Leave it empty")
    if f"at most {acr_max} characters" not in tr_desc("account_required_acr"):
        fail(f"translations/en.yaml: account_required_acr should say 'at most {acr_max} characters' (the source limit)")
    if "https://" not in tr_desc("account_issuer"):
        fail("translations/en.yaml: account_issuer should say that it must be an https:// URL")
    if "must not be empty" not in tr_desc("default_ses_region"):
        fail("translations/en.yaml: default_ses_region should say that it must not be empty")
    # architectures and the allowed algorithm values come straight from config.yaml
    am = re.search(r"\*\*Architectures:\*\*([^\n]*)", docs)
    doc_arch = set(re.findall(r"`(\w+)`", am.group(1))) if am else set()
    if doc_arch != set(config.get("arch") or []):
        fail(f"fact: DOCS.md architectures {sorted(doc_arch)} differ from config.yaml arch {config.get('arch')}")
    alg = re.fullmatch(r"list\((.+)\)", str(schema.get("account_id_token_alg", "")))
    for value in (alg.group(1).split("|") if alg else []):
        if f"`{value}`" not in rows.get("account_id_token_alg", "") + docs:
            fail(f"fact: DOCS.md does not name the allowed account_id_token_alg value `{value}`")
    if len(failures) == before:
        ok(f"facts: {len(FACT_STRINGS)} strings exist on both sides; {len(FACT_VALUES)} values equal the code ({'; '.join(shown)}); architectures {sorted(doc_arch)}")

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
