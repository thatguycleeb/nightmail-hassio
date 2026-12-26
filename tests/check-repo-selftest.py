#!/usr/bin/env python3
r"""Proof that tests/check-repo.py catches what it claims to catch (offline; needs git and PyYAML).

    python3 -I tests/check-repo-selftest.py [ROOT]      ROOT defaults to the parent of tests/

For every row of MUTATIONS it copies the repository (the files git tracks, plus new files that are not ignored; the
working tree, so uncommitted work is tested) into a fresh temporary directory, applies ONE deliberate breakage there
(the old text must occur exactly once in the file, so a table that drifted from the files fails loudly), runs the copy's
own tests/check-repo.py and requires exit status 1 and a FAIL line that contains the expected text. The unchanged copy
must exit 0. A second part builds throwaway git repositories (a copy of the tree plus `git init`, with a fake
`x@example.test` identity or a fake noreply identity) and proves the `--history` check: a wrong identity fails, the
noreply identity passes, a mixed author/committer fails, and the output never contains an address.

The real repository, its history and its git configuration are never changed. The temporary directories are removed.

Known gap, not testable here: a wrong `# <tag>` comment after a pinned SHA (it needs the network to find out; see
PUBLISHING.md). The mutations below therefore do not include it.
"""
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve() if len(sys.argv) > 1 else Path(__file__).resolve().parent.parent

GUARD = "if: github.repository == 'thatguycleeb/nightmail-hassio'"
FAKE_SHA = "0123456789abcdef0123456789abcdef01234567"
WORKFLOW_RUN = "  workflow_dispatch:\n  workflow_run:\n    workflows: [Builder]\n    types: [completed]\n\npermissions:"

# (name, file, old text (exactly once, or exactly `count` times when a 6th element is given), new text, text the FAIL output must contain)
MUTATIONS = [
    # --- caught by the first version of the checker, kept so that they stay caught
    ("pull_request_target trigger", ".github/workflows/builder.yaml",
     "on:\n  pull_request:\n    branches:", "on:\n  pull_request_target:\n    branches:", "uses pull_request_target"),
    ("action pinned by tag, not SHA", ".github/workflows/lint.yaml",
     "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1", "actions/checkout@v7", "is not pinned to a 40-hex commit SHA"),
    ("top-level write permission", ".github/workflows/lint.yaml",
     "permissions:\n  contents: read\n\njobs:", "permissions:\n  contents: write\n\njobs:", "top-level permissions contain a write scope"),
    ("checkout keeps credentials", ".github/workflows/lint.yaml",
     "        with:\n          persist-credentials: false\n", "        with:\n          persist-credentials: true\n", "checkout without `persist-credentials: false`"),
    ("${{ }} inside run:", ".github/workflows/ci.yaml",
     "run: python3 -I tests/check-docs.py", "run: echo ${{ github.sha }} && python3 -I tests/check-docs.py", "a `run:` script contains a ${{ }} expression"),
    ("secrets: inherit on the publish call", ".github/workflows/builder.yaml",
     "    uses: ./.github/workflows/build-app.yaml\n    with:", "    uses: ./.github/workflows/build-app.yaml\n    secrets: inherit\n    with:", "secrets: inherit"),
    ("write permission on a job outside the allow-list", ".github/workflows/builder.yaml",
     "    permissions:\n      contents: read\n    outputs:", "    permissions:\n      contents: read\n      packages: write\n    outputs:", "outside the allow-list"),
    ("repository guard removed from a write job", ".github/workflows/build-app.yaml",
     "    needs: guard\n    if: github.repository == 'thatguycleeb/nightmail-hassio'\n", "    needs: guard\n", "`if:` must contain"),
    ("guard names another repository", ".github/workflows/build-app.yaml",
     "    name: Version guard\n    if: github.repository == 'thatguycleeb/", "    name: Version guard\n    if: github.repository == 'someone/", "names 'someone/nightmail-hassio'"),
    ("image name hard-coded in a workflow", ".github/workflows/ci.yaml",
     "# Nothing here pushes, signs or needs a secret.", "# Nothing here pushes ghcr.io/thatguycleeb/app-nightmail.", "hard-coded image name"),
    ("changelog entry for the version missing", "nightmail/CHANGELOG.md",
     "## 0.1.0\n", "## 0.1.1\n", "has no `## 0.1.0` entry"),
    # --- the review's list (M2): each of these passed the first version of the checker
    ("force input always true", ".github/workflows/builder.yaml",
     "force: ${{ github.event_name == 'workflow_dispatch' && inputs.force == true }}", "force: true", "`with: force` must be exactly"),
    ("force no longer limited to workflow_dispatch", ".github/workflows/builder.yaml",
     "force: ${{ github.event_name == 'workflow_dispatch' && inputs.force == true }}", "force: ${{ inputs.force == true }}", "`with: force` must be exactly"),
    ("force input defaults to true", ".github/workflows/builder.yaml",
     "        type: boolean\n        default: false\n", "        type: boolean\n        default: true\n", "input `force` must be type boolean with default false"),
    ("publish build no longer needs the version guard", ".github/workflows/build-app.yaml",
     "    name: Build and push ${{ matrix.arch }} image\n    needs: guard\n", "    name: Build and push ${{ matrix.arch }} image\n", "expected exactly ['guard']"),
    ("continue-on-error on the version guard", ".github/workflows/build-app.yaml",
     "    name: Version guard\n", "    name: Version guard\n    continue-on-error: true\n", "`continue-on-error` is used"),
    ("continue-on-error on a build step", ".github/workflows/ci.yaml",
     "      - name: Build the image and run tests/smoke.sh\n", "      - name: Build the image and run tests/smoke.sh\n        continue-on-error: true\n", "`continue-on-error` is used"),
    ("version guard exits 0 where it should refuse", ".github/workflows/build-app.yaml",
     "            exit 1\n          elif [[ $result", "            exit 0\n          elif [[ $result", "exactly one `exit 0`"),
    ("always() on the publish build job", ".github/workflows/build-app.yaml",
     "    needs: guard\n    if: github.repository == 'thatguycleeb/nightmail-hassio'\n", "    needs: guard\n    if: always() && github.repository == 'thatguycleeb/nightmail-hassio'\n", "uses always()"),
    ("`|| true` on the publish job's if", ".github/workflows/builder.yaml",
     "github.event_name == 'workflow_dispatch')\n    permissions:", "github.event_name == 'workflow_dispatch') || true\n    permissions:", "or `|| true`"),
    ("pull request build pushes", ".github/workflows/builder.yaml",
     '          push: "false"', '          push: "true"', 'must have `push: "false"`'),
    ("pull request build pushes (boolean)", ".github/workflows/builder.yaml",
     '          push: "false"', "          push: true", 'must have `push: "false"`'),
    ("publish build does not push", ".github/workflows/build-app.yaml",
     '          push: "true"', '          push: "false"', 'must have `push: "true"`'),
    ("github-script with a pull request title", ".github/workflows/lint.yaml",
     "          path: ./nightmail\n",
     "          path: ./nightmail\n\n      - name: Comment\n        uses: actions/github-script@" + FAKE_SHA + " # v7\n        with:\n"
     "          script: |\n            console.log(\"${{ github.event.pull_request.title }}\")\n", "attacker-controllable"),
    ("github.head_ref in an env value", ".github/workflows/builder.yaml",
     "          OWNER: ${{ github.repository_owner }}", "          OWNER: ${{ github.head_ref }}", "attacker-controllable"),
    ("github.event.* in a with value", ".github/workflows/lint.yaml",
     "          path: ./nightmail", "          path: ${{ github.event.pull_request.head.ref }}", "attacker-controllable"),
    ("workflow_run trigger", ".github/workflows/lint.yaml",
     "  workflow_dispatch:\n\npermissions:", WORKFLOW_RUN, "triggers are"),
    ("issue_comment trigger", ".github/workflows/ci.yaml",
     "  workflow_dispatch:\n\npermissions:", "  workflow_dispatch:\n  issue_comment:\n    types: [created]\n\npermissions:", "triggers are"),
    ("secrets.* in the pull request build", ".github/workflows/builder.yaml",
     "container-registry-password: ${{ github.token }}", "container-registry-password: ${{ secrets.GHCR_PAT }}", "outside the publish path"),
    ("secrets.* in the smoke job", ".github/workflows/ci.yaml",
     '        run: BUILD=1 tests/smoke.sh "$RUNNER_TEMP/smoke"', '        env:\n          TOKEN: ${{ secrets.TOKEN }}\n        run: BUILD=1 tests/smoke.sh "$RUNNER_TEMP/smoke"', "outside the publish path"),
    ("unknown local reusable workflow", ".github/workflows/lint.yaml",
     "          path: ./nightmail\n", "          path: ./nightmail\n\n  extra:\n    permissions:\n      contents: read\n    uses: ./.github/workflows/other.yaml\n", "ALLOWED_LOCAL_REUSABLE"),
    ("local action", ".github/workflows/ci.yaml",
     "      - name: Install PyYAML\n        run: |\n          set -euo pipefail\n          python3 -m venv \"$RUNNER_TEMP/venv\"\n          \"$RUNNER_TEMP/venv/bin/pip\" install --disable-pip-version-check --only-binary=:all: PyYAML==6.0.3\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      - name: Check config",
     "      - uses: ./.github/actions/extra\n\n      - name: Install PyYAML\n        run: |\n          set -euo pipefail\n          python3 -m venv \"$RUNNER_TEMP/venv\"\n          \"$RUNNER_TEMP/venv/bin/pip\" install --disable-pip-version-check --only-binary=:all: PyYAML==6.0.3\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      - name: Check config",
     "local action ./.github/actions/extra is not allowed"),
    ("smoke suite replaced by a no-op", ".github/workflows/ci.yaml",
     '        run: BUILD=1 tests/smoke.sh "$RUNNER_TEMP/smoke"', "        run: echo skipped", "smoke job has no step running"),
    ("smoke job no longer waits for the static checks", ".github/workflows/ci.yaml",
     "    name: Smoke suite (amd64)\n    needs: static\n", "    name: Smoke suite (amd64)\n", "expected exactly ['static']"),
    ("selftest step replaced by a no-op", ".github/workflows/ci.yaml",
     "        run: python3 -I tests/check-repo-selftest.py", "        run: echo skipped", "has no step running `python3 -I tests/check-repo-selftest.py`"),
    ("cooldown removed from the github-actions updates", ".github/dependabot.yml",
     "      day: monday\n    cooldown:\n      default-days: 14\n    open-pull-requests-limit: 5\n\n  - package-ecosystem: docker",
     "      day: monday\n    open-pull-requests-limit: 5\n\n  - package-ecosystem: docker", "needs `cooldown: default-days:` of at least 14"),
    ("cooldown shortened", ".github/dependabot.yml",
     "    directory: /nightmail\n    schedule:\n      interval: weekly\n      day: monday\n    cooldown:\n      default-days: 14",
     "    directory: /nightmail\n    schedule:\n      interval: weekly\n      day: monday\n    cooldown:\n      default-days: 1", "needs `cooldown: default-days:` of at least 14"),
    ("cancel-in-progress true", ".github/workflows/builder.yaml",
     "  cancel-in-progress: ${{ github.event_name == 'pull_request' }}\n\njobs:", "  cancel-in-progress: true\n\njobs:", "cancel-in-progress must be exactly"),
    ("manual builds of other branches share the publish group", ".github/workflows/builder.yaml",
     "|| (github.ref == 'refs/heads/main' && 'publish' || format('branch-{0}', github.ref)) }}", "|| 'publish' }}", "must not share the publish group"),
    # --- runners, pip pins, LICENSE and repository.yaml
    ("runs-on: self-hosted", ".github/workflows/lint.yaml",
     "    runs-on: ubuntu-24.04\n", "    runs-on: self-hosted\n", "runs-on 'self-hosted'"),
    ("runs-on: a list with self-hosted", ".github/workflows/lint.yaml",
     "    runs-on: ubuntu-24.04\n", "    runs-on: [self-hosted, linux]\n", "is not one of"),
    ("runs-on: a floating label", ".github/workflows/ci.yaml",
     "    name: Smoke suite (amd64)\n    needs: static\n    runs-on: ubuntu-24.04\n", "    name: Smoke suite (amd64)\n    needs: static\n    runs-on: ubuntu-latest\n", "runs-on 'ubuntu-latest'"),
    ("runs-on: matrix.os from a matrix the pinned action does not produce", ".github/workflows/builder.yaml",
     "      matrix: ${{ fromJSON(needs.init.outputs.matrix) }}\n", "      matrix:\n        os: [self-hosted]\n        arch: [amd64]\n", "is not one of"),
    ("pip install without a version pin (both occurrences)", ".github/workflows/ci.yaml",
     "--only-binary=:all: PyYAML==6.0.3", "--only-binary=:all: PyYAML", "is not pinned as name==x.y.z", 2),
    ("pip install with a version range", ".github/workflows/ci.yaml",
     "--only-binary=:all: PyYAML==6.0.3\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      - name: Check config.yaml against",
     "--only-binary=:all: PyYAML>=6\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      - name: Check config.yaml against", "is not pinned as name==x.y.z"),
    ("pip install -r a requirements file", ".github/workflows/ci.yaml",
     "--only-binary=:all: PyYAML==6.0.3\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      - name: Check config.yaml against",
     "--only-binary=:all: -r requirements.txt\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      - name: Check config.yaml against", "pip flag '-r' is not allowed"),
    ("pip install from a git URL", ".github/workflows/ci.yaml",
     "--only-binary=:all: PyYAML==6.0.3\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      # About 10 minutes.",
     "--only-binary=:all: git+https://example.test/x.git\n          echo \"$RUNNER_TEMP/venv/bin\" >> \"$GITHUB_PATH\"\n\n      # About 10 minutes.", "is not pinned as name==x.y.z"),
    ("LICENSE holder changed", "LICENSE",
     "Copyright (c) 2026 thatguycleeb", "Copyright (c) 2026 someone-else", "`Copyright (c) <4-digit year> thatguycleeb`"),
    ("LICENSE year is not four digits", "LICENSE",
     "Copyright (c) 2026 thatguycleeb", "Copyright (c) 26 thatguycleeb", "`Copyright (c) <4-digit year> thatguycleeb`"),
    ("LICENSE first line changed", "LICENSE",
     "MIT License\n\nCopyright", "The MIT License\n\nCopyright", "first line of LICENSE must be `MIT License`"),
    ("LICENSE permission sentence removed", "LICENSE",
     "Permission is hereby granted, free of charge, to any person obtaining a copy", "Permission is denied to any person obtaining a copy", "missing the standard permission sentence"),
    ("repository.yaml maintainer with an email address", "repository.yaml",
     "maintainer: thatguycleeb", "maintainer: thatguycleeb <x@example.test>", "repository.yaml contains an `@`"),
    ("repository.yaml with an extra key", "repository.yaml",
     "maintainer: thatguycleeb", "maintainer: thatguycleeb\nextra: value", "only the keys"),
    ("repository.yaml url is not exactly the repository", "repository.yaml",
     "url: https://github.com/thatguycleeb/nightmail-hassio", "url: https://github.com/thatguycleeb/nightmail-hassio/tree/main", "url must be exactly"),
    ("repository.yaml with an @ in a comment", "repository.yaml",
     "# https://developers.home-assistant.io/docs/apps/repository", "# https://developers.home-assistant.io/docs/apps/repository\n# contact: x@example.test", "repository.yaml contains an `@`"),
    # --- the Dockerfile and the notices (M1, M3, L3)
    ("ARG BUILD_VERSION missing before apk add", "nightmail/Dockerfile",
     "ARG BUILD_VERSION\n", "ARG BUILD_VERSIONS\n", "must declare `ARG BUILD_VERSION` before its `RUN apk add`"),
    ("licenses label says MIT only", "nightmail/Dockerfile",
     'licenses="MIT AND AGPL-3.0-only AND PostgreSQL AND Apache-2.0"', 'licenses="MIT"', "licenses label names"),
    ("NOTICE.md not copied into the image", "nightmail/Dockerfile",
     "/files/NOTICE.md    /opt/nightmail/NOTICE.md\n", "/files/NOTICE.md    /opt/nightmail/NOTICE.txt\n", "must COPY NOTICE.md to /opt/nightmail/NOTICE.md"),
    ("NOTICE.md no longer copied into the stage the image takes it from", "nightmail/Dockerfile",
     "COPY NOTICE.md ./\n", "COPY NOTICE.md.bak ./\n", "must COPY NOTICE.md to /opt/nightmail/NOTICE.md"),
    ("AGPL text not copied into the image", "nightmail/Dockerfile",
     "/files/licenses     /opt/nightmail/licenses\n", "/files/licenses     /opt/nightmail/AGPL\n", "must COPY licenses/AGPL-3.0.txt"),
    ("licenses directory no longer copied into the stage the image takes it from", "nightmail/Dockerfile",
     "COPY licenses ./licenses\n", "COPY licences ./licenses\n", "must COPY licenses/AGPL-3.0.txt"),
    # --- the engine bug the first CI run found: a symbolic --chmod with X is mis-applied by BuildKit 0.20 (Docker 28.0.4)
    ("symbolic --chmod with X on a COPY (the old form)", "nightmail/Dockerfile",
     "COPY --from=production-deps /app/node_modules   /opt/nightmail/node_modules\n",
     "COPY --from=production-deps --chmod=u=rwX,go=rX /app/node_modules   /opt/nightmail/node_modules\n", "uses the symbolic `X`"),
    ("symbolic --chmod with X on a COPY, other spelling", "nightmail/Dockerfile",
     "COPY --from=image-files     /files/LICENSE      /opt/nightmail/LICENSE\n",
     "COPY --from=image-files     --chmod=a+rX /files/LICENSE      /opt/nightmail/LICENSE\n", "uses the symbolic `X`"),
    ("symbolic --chmod with X on an ADD", "nightmail/Dockerfile",
     "ADD https://github.com/anomalyco/nightmail.git#${NIGHTMAIL_REF} /\n",
     "ADD --chmod=go=rX https://github.com/anomalyco/nightmail.git#${NIGHTMAIL_REF} /\n", "uses the symbolic `X`"),
    ("AGPL text altered", "nightmail/licenses/AGPL-3.0.txt",
     "Version 3, 19 November 2007", "Version 3, 20 November 2007", "has sha256"),
    ("NOTICE.md no longer names the upstream tag commit", "nightmail/NOTICE.md",
     "7b119c0b4fa58ab3cb6d5db435fe52d990f6a7aa", "0000000000000000000000000000000000000000", "does not name '7b119c0b4fa58ab3cb6d5db435fe52d990f6a7aa'"),
    ("NOTICE.md says versions change on rebuild again", "nightmail/NOTICE.md",
     "Every release rebuilds the image and installs", "Versions change when the image is rebuilt. Every release rebuilds the image and installs", "still says 'Versions change when the image is rebuilt'"),
    ("README links a file that does not exist", "README.md",
     "](nightmail/NOTICE.md)", "](NOTICE.md)", "relative link 'NOTICE.md' does not exist"),
]

# (name, file, old text, new text): each of these must still PASS (exit 0), so that the rules above do not reject what is fine.
ACCEPTED = [
    ("octal --chmod on a single-file COPY", "nightmail/Dockerfile",
     "COPY --from=image-files     /files/LICENSE      /opt/nightmail/LICENSE\n",
     "COPY --from=image-files     --chmod=0644 /files/LICENSE      /opt/nightmail/LICENSE\n"),
    ("symbolic --chmod without X", "nightmail/Dockerfile",
     "COPY --from=image-files     /files/LICENSE      /opt/nightmail/LICENSE\n",
     "COPY --from=image-files     --chmod=u=rw,go=r /files/LICENSE      /opt/nightmail/LICENSE\n"),
    ("NOTICE.md copied straight from the build context into the final stage", "nightmail/Dockerfile",
     "COPY --from=image-files     /files/NOTICE.md    /opt/nightmail/NOTICE.md\n",
     "COPY --chmod=0644 NOTICE.md /opt/nightmail/NOTICE.md\n"),
]


def tree_files(root):
    """The files git knows (tracked, or new and not ignored) that exist in the working tree, as relative paths."""
    out = subprocess.run(["git", "-C", str(root), "ls-files", "--cached", "--others", "--exclude-standard", "-z"],
                         check=True, capture_output=True).stdout
    names = sorted({n.decode() for n in out.split(b"\0") if n})
    return [n for n in names if (root / n).is_file()]


def copy_tree(root, names, dest):
    for n in names:
        target = dest / n
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / n, target)


def run_checker(tree, *flags):
    proc = subprocess.run([sys.executable, "-I", str(tree / "tests" / "check-repo.py"), *flags, str(tree)],
                          capture_output=True, text=True)
    return proc.returncode, proc.stdout + proc.stderr


def git(tree, *args, env=None):
    base = {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull, "PATH": os.environ.get("PATH", "")}
    base.update(env or {})
    subprocess.run(["git", "-C", str(tree), *args], check=True, capture_output=True, env=base)


def main():
    failures = []
    names = tree_files(ROOT)
    with tempfile.TemporaryDirectory(prefix="nm-repo-selftest.") as tmp:
        tmp = Path(tmp)
        base = tmp / "base"
        copy_tree(ROOT, names, base)

        rc, out = run_checker(base)
        if rc == 0:
            print(f"ok    baseline: the unmutated copy ({len(names)} files) passes")
        else:
            print("FAIL  baseline: the unmutated copy does not pass:\n" + out)
            return 1

        caught = 0
        for n, (name, rel, old, new, expect, *opt) in enumerate(MUTATIONS, 1):
            count = opt[0] if opt else 1
            tree = tmp / f"m{n}"
            shutil.copytree(base, tree)
            path = tree / rel
            text = path.read_text(encoding="utf-8")
            if text.count(old) != count:
                failures.append(name)
                print(f"FAIL  {name}: the old text occurs {text.count(old)} times in {rel}, the table says {count} (the table has drifted from the file)")
                shutil.rmtree(tree)
                continue
            path.write_text(text.replace(old, new), encoding="utf-8")
            rc, out = run_checker(tree)
            fail_lines = [l for l in out.splitlines() if l.startswith("FAIL")]
            if rc == 1 and any(expect in l for l in fail_lines):
                caught += 1
                print(f"ok    caught: {name}")
            else:
                failures.append(name)
                print(f"FAIL  NOT caught: {name} (exit {rc}; expected a FAIL line containing {expect!r}); FAIL lines: {fail_lines or 'none'}")
            shutil.rmtree(tree)
        print(f"      {caught} of {len(MUTATIONS)} mutations caught")

        # ---- variants that must still pass
        accepted = 0
        for n, (name, rel, old, new) in enumerate(ACCEPTED, 1):
            tree = tmp / f"a{n}"
            shutil.copytree(base, tree)
            path = tree / rel
            text = path.read_text(encoding="utf-8")
            if text.count(old) != 1:
                failures.append("accepted: " + name)
                print(f"FAIL  accepted: {name}: the old text occurs {text.count(old)} times in {rel}, expected 1 (the table has drifted from the file)")
                shutil.rmtree(tree)
                continue
            path.write_text(text.replace(old, new), encoding="utf-8")
            rc, out = run_checker(tree)
            if rc == 0:
                accepted += 1
                print(f"ok    still passes: {name}")
            else:
                failures.append("accepted: " + name)
                print(f"FAIL  wrongly rejected: {name} (exit {rc}); FAIL lines: {[l for l in out.splitlines() if l.startswith('FAIL')]}")
            shutil.rmtree(tree)
        print(f"      {accepted} of {len(ACCEPTED)} acceptable variants still pass")

        # ---- --history, on throwaway repositories (a copy of the tree, git init, fake identities)
        bad = "x@example.test"
        good = "1+thatguycleeb@users.noreply.github.com"
        cases = [
            # name, [(author email, committer email), ...], expected exit, text that must be in the output
            ("wrong identity on one commit fails", [(bad, bad)], 1, "1 of 1 commits"),
            ("noreply identity passes", [(good, good)], 0, "all 1 commits"),
            ("noreply form without the numeric id passes", [("thatguycleeb@users.noreply.github.com",) * 2], 0, "all 1 commits"),
            ("good author, wrong committer fails", [(good, bad)], 1, "1 of 1 commits"),
            ("wrong author, good committer fails", [(bad, good)], 1, "1 of 1 commits"),
            ("one wrong commit among good ones fails", [(good, good), (bad, bad), (good, good)], 1, "1 of 3 commits"),
            ("look-alike address (suffix) fails", [(good + ".example.test",) * 2], 1, "1 of 1 commits"),
            ("look-alike address (prefix) fails", [("x" + good,) * 2], 1, "1 of 1 commits"),
        ]
        for n, (name, commits, want_rc, want_text) in enumerate(cases, 1):
            tree = tmp / f"h{n}"
            shutil.copytree(base, tree)
            git(tree, "init", "-q", "-b", "main")
            git(tree, "add", "-A")
            for i, (a, c) in enumerate(commits):
                env = {"GIT_AUTHOR_NAME": "x", "GIT_AUTHOR_EMAIL": a, "GIT_COMMITTER_NAME": "x", "GIT_COMMITTER_EMAIL": c}
                git(tree, "-c", "commit.gpgsign=false", "commit", "-q", "--allow-empty", "-m", f"c{i}", env=env)
            rc, out = run_checker(tree, "--history")
            leak = any(a in out or c in out for a, c in commits if a != good and c != good) or bad in out
            if rc == want_rc and want_text in out and not leak:
                print(f"ok    history: {name}")
            else:
                failures.append("history: " + name)
                print(f"FAIL  history: {name} (exit {rc}, want {want_rc}; text {want_text!r} present: {want_text in out}; address leaked: {leak})")
            if want_rc == 1:
                # The default run (no --history) must not look at the history at all.
                rc0, out0 = run_checker(tree)
                if rc0 != 0:
                    failures.append("history off by default: " + name)
                    print(f"FAIL  history is not off by default ({name}): exit {rc0}")
            shutil.rmtree(tree)
        print(f"      {len(cases)} history cases run")
    if failures:
        print(f"\n{len(failures)} selftest failure(s): " + "; ".join(failures))
        return 1
    print("\nall selftest checks passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
