# Changelog

All notable changes to this app are listed here, newest first. The version is the version of this app, not of Nightmail.

## 0.1.0

Initial release.

- Packages [Nightmail](https://github.com/anomalyco/nightmail) (MIT) pinned to upstream commit `22c84481eca6351ff7ad7ae56e3fcac5a8528683`.
- One app runs the Nightmail API and dashboard, its worker, PostgreSQL 17 and Garage (S3-compatible storage) under s6-overlay on the Home Assistant Alpine base image. Architectures: `amd64` and `aarch64` (`aarch64` untested).
- Port 8787 (plain HTTP) for the dashboard and API. No ingress: put your own HTTPS address in front of it and set the option `public_url`.
- Sign-in through OIDC only. A client key is generated on the first start and kept; the log prints the public key and everything to register with your issuer (`SIGN-IN SETUP` block). Options: `account_issuer`, `account_client_id`, `account_client_private_key`, `account_required_acr`, `account_id_token_alg` (`ES256` or `RS256`) and `allowed_subjects`.
- A watcher logs every refused sign-in as one cleaned-up line with the subject to copy into `allowed_subjects`.
- Helper commands for host access: `nightmail-keygen` (prints the registration details again) and `nightmail-signins` (recent sign-in attempts).
- Simulated sending by default. Real Amazon SES sending is switched on with `enable_live_ses`, `aws_access_key_id`, `aws_secret_access_key` and `default_ses_region`; it has not been tested.
- All state under `/data`. Secrets are generated on the first start and never regenerated; the app refuses to start if the database exists but the root secret is missing.
- `backup: cold`: the app is stopped while Home Assistant takes a backup. Stopping waits for the worker before PostgreSQL shuts down (stop timeout 60 seconds).
- Health endpoints `/health` and `/health/ready`, and a Docker health check on `/health/ready` (interval 30 s, 5 s until the first success, start period 300 s, 3 failures). The `config.yaml` has no `watchdog` URL (obsolete) and no `boot` key (its default is `auto`): the Home Assistant app linter rejects both. Home Assistant's optional Watchdog switch can restart an unhealthy app; not verified on a real Supervisor.
- Startup validation: an invalid `public_url`, `allowed_subjects`, `account_id_token_alg`, `account_issuer` (must be https), `default_ses_region` (lower-case region name, not empty) or `account_required_acr` (single spaces, at most 512 characters) stops the app with one `ERROR:` line instead of crash-looping.
- Verified on a local Docker host and on GitHub's build runner (amd64) only: not yet tested on a real Home Assistant Supervisor, with a real OIDC issuer, on `aarch64` or with real Amazon SES.
