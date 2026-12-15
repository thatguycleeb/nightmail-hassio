# Nightmail

Nightmail is a self-hosted email platform for Amazon SES: transactional email, campaigns and inbound mail, with a web dashboard and an API. This app runs it on your Home Assistant system. It is an unofficial package of the open source project [Nightmail](https://github.com/anomalyco/nightmail), pinned to one upstream commit.

## What is inside

- the Nightmail API and dashboard, and its background worker
- PostgreSQL 17 and Garage (S3-compatible storage), so nothing else needs to be installed
- a sign-in setup helper that prints what to register with your OIDC provider, and a watcher that logs refused sign-ins

Your data lives under the app's `/data` folder and is part of Home Assistant backups (the app is stopped while a backup runs).

## What you need

1. A public HTTPS address that you route to port 8787 of this Home Assistant host (reverse proxy or tunnel). There is no Home Assistant sidebar panel.
2. An OIDC client at an issuer you control or trust. Sign-in is OIDC only; there are no local passwords. The app's Log tab prints what to register.
3. Optional: an Amazon SES account with a verified identity and production access, for real sending. Sending is simulated until you switch it on.

## Read more

Open the Documentation tab for the step-by-step first run, all options, backups and recovery, and what has and has not been tested.

## Status

Not yet tested on a real Home Assistant Supervisor or with a real OIDC issuer: see the Documentation tab.

## Credit

Nightmail is the work of its upstream authors and is MIT licensed.
