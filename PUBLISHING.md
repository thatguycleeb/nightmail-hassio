# Publishing runbook (maintainer)

**Status on 2026-12-25, before the first push: nothing below had been run.** At that date the repository had no remote and nothing had been pushed, so no workflow had run on GitHub and no image existed in the registry. This is a dated record: it does not update itself, and step 8 of the first publish says what to refresh afterwards. Every step that creates, pushes or publishes needs the repository owner's go-ahead.

## What is and is not verified

As of 2026-12-25 it was checked on a developer machine only: all workflow YAML parses; `actionlint` 1.7.12 (Docker image pinned by digest) is clean; `tests/check-repo.py` passes, and `tests/check-repo-selftest.py` shows that it fails on every deliberate breakage in its table (workflow triggers, `if:` conditions, `needs`, `force`, `push`, untrusted expressions, secrets, allow-lists, concurrency, the smoke suite step, the Dependabot cooldown, the Dockerfile and notice rules); the metadata and version-guard shell steps were run against a fake `docker`/`yq` 4.54.3; the Home Assistant app linter (the same pinned source as `lint.yaml`) was run on `nightmail/` and passes.

**Not verified: everything that happens on GitHub.** Triggers and `paths` filters, whether the nested reusable-workflow permissions are accepted, the pinned builder actions (build, Cosign signing, multi-arch manifest), the version guard against a real, authenticated GHCR (an anonymous `docker buildx imagetools inspect` of the missing image prints `not found`, which the guard treats as "does not exist"), the PyYAML virtualenv step, the `ubuntu-24.04-arm` runner, Dependabot reading the Dockerfile (`ARG`-based `FROM`), the 10 minute smoke suite on a runner. Expect to fix small things on the first run.

The app linter is expected to pass: run locally (2026-12-25, the pinned v2.21.3 source) it exits 0 with no output on `nightmail/`. It failed on the earlier `config.yaml` (`boot: auto` is the default and "should be removed"; `watchdog` is "obsolete, use the native Docker HEALTHCHECK"), which is why `config.yaml` has neither and the Dockerfile has a `HEALTHCHECK`; `tests/check-config.py` fails if either comes back. The linter reads `config.yaml` only (and `build.yaml`, which does not exist), not the Dockerfile. To run it locally, build it from the same pinned commit as `lint.yaml` (read-only downloads into a new, empty directory) and mount `nightmail/` read-only:

```
mkdir linter-src && cd linter-src
for f in Dockerfile requirements.txt build.schema.json config.schema.json lint.py; do
  gh api "repos/frenck/action-app-linter/contents/src/$f?ref=479f4f053b96ed00a83ce2c7d8f858e22475aa98" -H "Accept: application/vnd.github.raw" > "$f"
done
docker build -t app-linter-local .
cd .. && docker run --rm --network none -e INPUT_PATH=/app -e INPUT_COMMUNITY=false -v "$PWD/nightmail:/app:ro" app-linter-local; echo "exit=$?"
```

Findings are printed as `::error file=...::message` lines and the exit code is 1; no output and exit 0 means it passed. Keep the commit in this command in step with `lint.yaml`.

## How the pipeline works

- `builder.yaml`: pull requests build both architectures and push nothing; a push to `main` (or a manual run on `main`) publishes. It runs only when `nightmail/config.yaml`, `nightmail/Dockerfile` or `nightmail/rootfs/**` change (a pull request also when the two builder workflows change). Docs, translations, the changelog and the workflows alone do not publish.
- The image name and the version are read from `nightmail/config.yaml` (`image`, `version`). Tags pushed: the version and `latest`. Per-architecture images `ghcr.io/thatguycleeb/amd64-app-nightmail` and `aarch64-app-nightmail`, then the multi-arch `ghcr.io/thatguycleeb/app-nightmail` (the one Home Assistant pulls).
- `build-app.yaml` (reusable, only called by the publish job): version guard, build and push, manifest. Write permissions (`packages`, `id-token` for keyless Cosign signing) exist only on these jobs, only for `thatguycleeb/nightmail-hassio`.
- Cache: the pinned `build-image` action reads build caches from GitHub's cache and from the registry's `latest` image, and passes `BUILD_VERSION` and `BUILD_ARCH` as build arguments (read from the action's `action.yml`, not observed on GitHub). The Dockerfile declares `ARG BUILD_VERSION` right before `apk add`, so every new app `version` re-installs the Alpine packages instead of reusing a cached layer (proved locally with two `docker build --build-arg BUILD_VERSION=...` runs: the `apk add` step ran again for a new value and was cached for the same value; `tests/check-repo.py` checks the ARG is there).
- Engine: a plain `docker build` on the runner uses Docker 28.0.4 (BuildKit 0.20.2). The Dockerfile therefore never relies on behaviour that only newer engines have; its final-stage `COPY` lines carry no `--chmod`, and the modes under `/opt/nightmail` come from `chmod -R u=rwX,go=rX` in the stages that produce the files. Checked by building it inside `docker:28.0.4-dind` and running the suite's image checks there.
- `ci.yaml`: static checkers (config, docs, repo, and the repo checker's selftest), then `BUILD=1 tests/smoke.sh`. `lint.yaml`: the app linter, weekly too. `dependabot.yml`: weekly pull requests for actions and the Dockerfile base images (14 day cooldown, no auto-merge). The pinned upstream commit `NIGHTMAIL_REF` is not tracked; see "Bump the upstream commit".

## First publish (in this order)

0. **Maintainer, local, before anything is pushed: the commit identity.** A pushed history is public and cannot be taken back. `python3 -I tests/check-repo.py --history` must pass (every author and committer email of every commit, `git log --all`, is the owner's GitHub noreply address; when it fails it prints only the number of offending commits and their short hashes, never an address). Cross-check with `git log --all --format='%ae %ce' | sort -u`: it must show only the noreply form. Push only the branch: `git push -u origin main`, never `--all`, `--mirror` or `--tags`, because a local backup of an older history may exist outside this repository (a bundle). GitHub's setting "Block command line pushes that expose my email" (Settings > Emails) is a safety net, not a substitute for this check.
1. **Maintainer, local.** Working tree clean; `python3 -I tests/check-config.py nightmail/config.yaml && python3 -I tests/check-docs.py && python3 -I tests/check-repo.py --history && python3 -I tests/check-repo-selftest.py`; `BUILD=1 tests/smoke.sh` (needs Docker, ports 18787 and 18788). Run the app linter locally (above).
2. **Owner, needs go-ahead: create the public repository** (public is required, or Home Assistant cannot pull the image): `gh repo create thatguycleeb/nightmail-hassio --public --description "Nightmail as a Home Assistant app"`.
3. **Owner, needs go-ahead: add the remote and push** `git remote add origin https://github.com/thatguycleeb/nightmail-hassio.git`, then `git push -u origin main` (this branch only, see step 0). Never push the image names from your own machine first: GitHub's docs say the workflow token loses the right to push a package that was pushed by hand and not linked to the repository.
4. **Maintainer: watch** Actions > Builder, CI, Lint. Builder should show `Read app metadata`, then `Publish <version>` with `Version guard`, `Build and push amd64/aarch64 image` and `Publish multi-arch manifest`. If Builder did not start on the first push (unverified how the `paths` filter treats a first push), start it: Actions > Builder > Run workflow on `main`. If the guard says `Could not tell whether ... exists`, nothing has been published: run it by hand with `force` ticked (safe now, no image exists).
5. **Owner, needs go-ahead: make the package public.** GHCR packages are created private. Open `https://github.com/thatguycleeb?tab=packages`, select `app-nightmail`, click **Package settings** (right-hand side of the package page), scroll to **Danger Zone**, **Change visibility**, choose **Public**, type the package name, confirm. This cannot be undone. (Wording from GitHub's docs, `configuring-a-packages-access-control-and-visibility`, read 2026-12-25.)
   - The package must be linked to the repository: a package published from the workflow's own token is linked automatically (the build also sets the `org.opencontainers.image.source` label). Check that the package page names `thatguycleeb/nightmail-hassio`. If it does not, or a later publish fails with `permission_denied: write_package`: Package settings > **Manage Actions access** > add the repository with the **Write** role.
   - `amd64-app-nightmail` and `aarch64-app-nightmail` are separate private packages. Home Assistant pulls only `app-nightmail`; whether the per-architecture ones must be public for that is unverified: if a pull says `denied`, make them public too.
6. **Anyone: verify** without logging in (proves it is public): `docker buildx imagetools inspect ghcr.io/thatguycleeb/app-nightmail:0.1.0` must list `linux/amd64` and `linux/arm64`; `:latest` must show the same digest. Optional (unverified command): `cosign verify ghcr.io/thatguycleeb/app-nightmail:0.1.0 --certificate-identity-regexp 'https://github.com/thatguycleeb/nightmail-hassio/.*' --certificate-oidc-issuer https://token.actions.githubusercontent.com`.
7. **Anyone: add the repository to Home Assistant:** see [README.md, "Add the repository to Home Assistant"](README.md#add-the-repository-to-home-assistant).
8. **Maintainer, after the first publish has succeeded and step 6 passed: update what the publish made false or stale.** To find them all: `grep -rnE "this repository's URL|before the first push|has not been published|Whether the container image has been published|Status on 2026|As of 2026-12-25" --include='*.md' .` and read each hit. The places known on 2026-12-25:
   - `README.md`, "Status": the sentence "Whether the container image has been published yet is not recorded in this file ..." (and "As of 2026-12-25 ..."): say that the image is published, with the version and the date; keep the "not tested on a real Supervisor / OIDC provider" statements until they are tested.
   - `PUBLISHING.md`, the status banner at the top ("Status on 2026-12-25, before the first push ...") and the first paragraph of "What is and is not verified" ("As of 2026-12-25 it was checked on a developer machine only ...", "Not verified: everything that happens on GitHub"): record what the first run actually showed (which items of that list are now verified, and the fixes it needed).
   - `nightmail/DOCS.md`, "First run, step by step", step 1: replace the placeholder `<this repository's URL>` with `https://github.com/thatguycleeb/nightmail-hassio`. Keep it in backticks, not as a markdown link: `tests/check-docs.py` only accepts external links from its `ALLOWED_URLS` list. Then run `python3 -I tests/check-docs.py`.
   - `nightmail/README.md` "Status" and `nightmail/CHANGELOG.md` ("Verified on a local Docker host only ...") stay true until the Supervisor, OIDC and `aarch64` are really tested: change them only for what you verified.
   - Commit these as an ordinary documentation change; they touch no image file, so they do not publish.

Optional repository settings: protect `main` and require the status checks by their JOB names (GitHub lists checks by job name, not by workflow name): `Static checks` and `Smoke suite (amd64)` (both from the `CI` workflow, `ci.yaml`) and `Lint nightmail/config.yaml` (the `Lint` workflow, `lint.yaml`). Do **not** require any `Builder` job (`Read app metadata`, `Build ... image (not published)`, `Publish ...`): they are skipped when a pull request touches no image file, and a skipped required check blocks the merge.

## Release an update

1. Bump `version` in `nightmail/config.yaml` and add a `## <version>` entry to `nightmail/CHANGELOG.md` (`check-repo.py` and `check-docs.py` fail without it).
2. Run the suites above, open a pull request (Builder builds both architectures without publishing; CI and Lint run), merge to `main`.
3. The merge publishes. Between the merge and the end of the build (minutes: the build time is unmeasured) a Supervisor that reloads the repository already offers the update but cannot pull it yet; keep that window short and do not merge a bump that failed its pull request build.

**Version guard.** The publish job fails (`already exists`) before building if `ghcr.io/thatguycleeb/app-nightmail:<version>` exists. A released version is immutable: Home Assistant users who have it would never see a changed image. The fix is a new version. **`force`** (Actions > Builder > Run workflow on `main` > `force`) skips the guard and replaces the tags of that version; use it only for the first publish or to finish a half-published version nobody has installed. A push that changes an image file without a version bump also fails here, on purpose.

If two release merges land while a publish is running, GitHub keeps only the newest waiting run; the one in between is cancelled, so bump again if that was a release.

## Bump the upstream commit

`ARG NIGHTMAIL_REF` in `nightmail/Dockerfile` pins one upstream commit (the `production` branch of `anomalyco/nightmail`); nothing bumps it automatically.

1. Read the upstream changes since the pin: `gh api repos/anomalyco/nightmail/compare/<old>...<new>` (read only) or the git history.
2. Set the new SHA; update the commit named in `nightmail/DOCS.md` and `nightmail/CHANGELOG.md` (`check-docs.py` compares the Dockerfile and DOCS.md).
3. Re-verify what the packaging copies from upstream: the build stages mirror upstream's `api/Dockerfile`; the environment variable names and the start-time rules in `nightmail/rootfs/usr/lib/nightmail/opt-check.mjs` (copied from upstream's `loadConfig`); `/health/ready`; the number of migrations (`EXPECTED_MIGRATIONS` in `tests/smoke.sh`), `pg_trgm`; the sign-in attempts table and columns read by `nightmail-signins`; the upstream `LICENSE` path copied into the image.
4. `BUILD=1 tests/smoke.sh` must pass; bump `version`, add the changelog entry, release as above.

## Roll back

Home Assistant cannot downgrade an app by itself: the Supervisor offers only the version in `config.yaml`. To roll back, `git revert` the change, bump `version` to a new higher number, release. Do not delete or overwrite tags people run: a restored backup pulls the image tag it was made with, so keep old tags. Data is under `/data` with `backup: cold`; the app refuses to start on a PostgreSQL major version mismatch rather than damage a database.

## If something fails

| Symptom | Likely cause | Do |
| --- | --- | --- |
| `Read app metadata` fails | `image` or `version` in `config.yaml` malformed | read the error; `check-config.py` shows the same rules |
| `Version guard`: `already exists` | version not bumped | bump `version` (or `force`, see above) |
| `Version guard`: `Could not tell` | registry or permission error, or first publish | re-run; first publish: `force` |
| Push fails `permission_denied: write_package` | package exists but is not linked to the repository | step 5, Manage Actions access, Write |
| Builder did not run on a push | no image file changed (paths filter) | run it by hand on `main` |
| aarch64 job never starts | no `ubuntu-24.04-arm` runner (free for public repositories only) | wait, or check repository visibility |
| Home Assistant: pull access denied | package still private | step 5 |
| Lint fails | `config.yaml` against the app linter | fix the line it names |
| Smoke suite on the runner: `never became ready`, the log shows `permission denied` on a file under `/opt/nightmail/node_modules` | a symbolic `--chmod` with `X` on a `COPY`: BuildKit 0.20 (Docker 28.0.4, the version on GitHub's `ubuntu-24.04` runner) does not apply the `X` below the copied directory, so every nested directory loses its execute bit (Docker 29 applies it, so the same build passes on a newer local engine) | use normalised modes in the producing stage (`RUN chmod -R u=rwX,go=rX <dir>`) and `COPY` without `--chmod`; `check-repo.py` rejects an `X` in any `--chmod`, and the suite's image checks (section 9b) inspect the modes of the built image |
| Dependabot base image pull request | new Alpine or Bun tag | run the smoke suite before merging; check `nodejs`, `postgresql17` and `garage` exist for that Alpine, and refresh the Garage source section of `nightmail/NOTICE.md` (branch `<alpine version>-stable`, the package version, the upstream tag and its commit; `check-repo.py` pins the tag commit and the checksum of the AGPL text) |
