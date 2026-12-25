#!/usr/bin/env python3
"""Checks nightmail/config.yaml options against its schema the way the Supervisor does.

Offline approximation of supervisor/apps/{validate,options}.py (voluptuous is
not needed): every schema type must match the Supervisor's RE_SCHEMA_ELEMENT,
options and schema must list the same keys, and every default option value must
satisfy its own schema type; a list(a|b) option's default must be one of its choices. Options that
other code depends on are pinned (PINNED below), so dropping one from `schema` or changing its choices
is an error. The `image` key (container registry, HA publishing docs) must be a generic image name
`ghcr.io/<owner>/<name>`: no tag, no {arch}, and <owner> must be the owner in `url`. Two keys the Home
Assistant app linter (frenck/action-app-linter) rejects must stay out: `watchdog` (obsolete, the Dockerfile
HEALTHCHECK replaces it) and `boot` with its default value `auto` (`boot: manual` is allowed). Run with
`python3 -I tests/check-config.py [config.yaml]`.
"""
import re
import sys
from pathlib import Path
from urllib.parse import urlparse

import yaml

# Copied from supervisor/apps/options.py.
RE_SCHEMA_ELEMENT = re.compile(
    r"^(?:"
    r"|bool"
    r"|email"
    r"|url"
    r"|port"
    r"|device(?:\((?P<filter>subsystem=[a-z]+)\))?"
    r"|str(?:\((?P<s_min>\d+)?,(?P<s_max>\d+)?\))?"
    r"|password(?:\((?P<p_min>\d+)?,(?P<p_max>\d+)?\))?"
    r"|int(?:\((?P<i_min>-?\d+)?,(?P<i_max>-?\d+)?\))?"
    r"|float(?:\((?P<f_min>-?\d*\.?\d+)?,(?P<f_max>-?\d*\.?\d+)?\))?"
    r"|match\((?P<match>.*)\)"
    r"|list\((?P<list>.+)\)"
    r")\??$"
)

# Options the shipped scripts rely on: exact schema type and default. lib.sh accepts exactly the values
# ES256 and RS256 for account_id_token_alg (nm_resolve_id_token_alg), as upstream's z.enum does.
PINNED = {
    "account_id_token_alg": ("list(ES256|RS256)", "ES256"),
}

# ghcr.io/<owner>/<name>: lowercase, no tag (":"), no digest ("@"), no {arch} placeholder.
RE_IMAGE = re.compile(r"^ghcr\.io/(?P<owner>[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)/(?P<name>[a-z0-9]+(?:[._-][a-z0-9]+)*)$")
RE_URL_OWNER = re.compile(r"^https://github\.com/(?P<owner>[A-Za-z0-9-]+)/[^/\s]+(?:/.*)?$")

errors = []


def check_type(key, typ, value):
    if isinstance(typ, list):
        if not isinstance(value, list):
            errors.append(f"{key}: expected a list")
            return
        for item in value:
            check_type(key, typ[0], item)
        return
    if not RE_SCHEMA_ELEMENT.match(typ):
        errors.append(f"{key}: unknown schema type {typ!r}")
        return
    base = typ.rstrip("?")
    choices = re.fullmatch(r"list\((.+)\)", base)
    if choices:
        # vol.In(list): the value must be exactly one of the choices
        ok = value in choices.group(1).split("|")
    elif base in ("str", "password"):
        ok = isinstance(value, str)
    elif base == "bool":
        ok = isinstance(value, bool)
    elif base == "url":
        parsed = urlparse(value) if isinstance(value, str) else None
        ok = bool(parsed and parsed.scheme and parsed.netloc)  # vol.Url rejects ""
    else:
        ok = True
    if not ok:
        errors.append(f"{key}: default {value!r} does not satisfy {typ!r}")


config_path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parents[1] / "nightmail/config.yaml"
config = yaml.safe_load(config_path.read_text())
options, schema = config.get("options", {}), config.get("schema", {})
if set(options) != set(schema):
    errors.append(f"options/schema key mismatch: {sorted(set(options) ^ set(schema))}")
for key, (want_type, want_default) in PINNED.items():
    if key not in schema:
        errors.append(f"{key}: missing from schema (expected {want_type!r})")
    elif schema[key] != want_type:
        errors.append(f"{key}: schema is {schema[key]!r}, expected {want_type!r}")
    if key not in options:
        errors.append(f"{key}: missing from options (expected default {want_default!r})")
    elif options[key] != want_default:
        errors.append(f"{key}: default is {options[key]!r}, expected {want_default!r}")
# The app linter's findings on these two keys (v2.21.3): `deprecated-watchdog` and "'boot' should be removed, it uses a default value".
if "watchdog" in config:
    errors.append("watchdog: the key is obsolete, remove it and use a HEALTHCHECK in the Dockerfile (the linter rule deprecated-watchdog fails on it)")
if config.get("boot") == "auto":
    errors.append("boot: 'auto' is the default value, remove the line (the linter fails on it); only `boot: manual` is meaningful")
image = config.get("image")
if not isinstance(image, str) or not image:
    errors.append("image: missing (expected a generic image name such as ghcr.io/<owner>/<name>)")
else:
    m = RE_IMAGE.match(image)
    if not m:
        errors.append(f"image: {image!r} is not ghcr.io/<owner>/<name> (lowercase, no tag, no digest, no {{arch}})")
    else:
        um = RE_URL_OWNER.match(str(config.get("url", "")))
        if not um:
            errors.append(f"url: {config.get('url')!r} is not a https://github.com/<owner>/<repo> address")
        elif um.group("owner").lower() != m.group("owner"):
            errors.append(f"image: owner {m.group('owner')!r} differs from the owner in url ({um.group('owner')!r})")
for key, typ in schema.items():
    if key in options:
        check_type(key, typ, options[key])
    elif not (isinstance(typ, str) and typ.endswith("?")):
        errors.append(f"{key}: required but has no default")
print("\n".join(errors) if errors else f"config OK: {len(schema)} options validated, image {image}")
sys.exit(1 if errors else 0)
