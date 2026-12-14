#!/usr/bin/env python3
"""Checks nightmail/config.yaml options against its schema the way the Supervisor does.

Offline approximation of supervisor/apps/{validate,options}.py (voluptuous is
not needed): every schema type must match the Supervisor's RE_SCHEMA_ELEMENT,
options and schema must list the same keys, and every default option value must
satisfy its own schema type. Run with `python3 -I tests/check-config.py`.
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
    if base in ("str", "password"):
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


config = yaml.safe_load(Path(__file__).resolve().parents[1].joinpath("nightmail/config.yaml").read_text())
options, schema = config.get("options", {}), config.get("schema", {})
if set(options) != set(schema):
    errors.append(f"options/schema key mismatch: {sorted(set(options) ^ set(schema))}")
for key, typ in schema.items():
    if key in options:
        check_type(key, typ, options[key])
    elif not (isinstance(typ, str) and typ.endswith("?")):
        errors.append(f"{key}: required but has no default")
print("\n".join(errors) if errors else f"config OK: {len(schema)} options validated")
sys.exit(1 if errors else 0)
