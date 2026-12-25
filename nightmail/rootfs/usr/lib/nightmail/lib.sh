# shellcheck shell=bash disable=SC2034
# Shared helpers for the Nightmail app's init and service scripts (sourced, not run).
# Options come straight from /data/options.json (no Supervisor API), so the
# container can be tested with a hand-written options file.

NM_OPTIONS=${NM_OPTIONS:-/data/options.json}
NM_LIB=/usr/lib/nightmail
NM_SECRETS=/data/secrets
NM_OIDC_KEY=/data/secrets/oidc_client_key.json
NM_GARAGE_DIR=/data/garage
NM_GARAGE_CONF=/data/garage/garage.toml
NM_PG_DATA=/data/postgres
NM_PG_SCRATCH=/data/postgres.initdb
NM_RUN=/run/nightmail
NM_READY=/run/nightmail/ready
NM_DEFAULT_PUBLIC_URL=http://127.0.0.1:8787

nm_log()  { printf '[nightmail] %s\n' "$*"; }
nm_warn() { printf '[nightmail] WARNING: %s\n' "$*"; }
nm_err()  { printf '[nightmail] ERROR: %s\n' "$*" >&2; }

# nm_positive_int <NAME> <default>: NAME (from the environment) must be a whole number from 1 to
# 999999 (at most 6 digits, so 0000001 and 1000000 are both rejected), else it becomes the default,
# with a warning. A 0 or garbage would otherwise hot-loop a poller.
nm_positive_int() {
    local name=$1 value=${!1-}
    if [[ -z $value ]]; then printf -v "$name" '%s' "$2"; return 0; fi
    if [[ $value =~ ^[0-9]{1,6}$ ]] && (( 10#$value >= 1 )); then printf -v "$name" '%s' "$((10#$value))"; return 0; fi
    value=${value:0:30}
    nm_warn "$name='${value//[^[:print:]]/?}' is not a whole number from 1 to 999999 (at most 6 digits); using $2"
    printf -v "$name" '%s' "$2"
}

# ---------------------------------------------------------------------------
# Options
# ---------------------------------------------------------------------------

# nm_opt <key>: scalar option as a trimmed string ("" when unset or null).
nm_opt() {
    local json='{}'
    [[ -r $NM_OPTIONS ]] && json=$(<"$NM_OPTIONS")
    jq -r --arg k "$1" '
        (.[$k] // "") | if type == "string" then gsub("^\\s+|\\s+$"; "") else tostring end
    ' <<<"$json"
}

# nm_opt_list <key>: list option, items trimmed, empties dropped, comma-joined.
nm_opt_list() {
    local json='{}'
    [[ -r $NM_OPTIONS ]] && json=$(<"$NM_OPTIONS")
    jq -r --arg k "$1" '
        (.[$k] // []) | map(select(type == "string") | gsub("^\\s+|\\s+$"; ""))
        | map(select(length > 0)) | join(",")
    ' <<<"$json"
}

# nm_opt_raw <key>: like nm_opt but exact (no trimming, no trailing newline), for values that must match
# exactly. "" when unset or null; a value that is not a string prints as its JSON text, so it can never
# match anything valid. A NUL byte inside a string cannot live in a bash variable (command substitution
# would silently drop it and let "ES\u0000256" pass as "ES256"), so it is printed as the text <NUL>.
# Capture it as v=$(nm_opt_raw k; printf x); v=${v%x} to keep trailing newlines.
nm_opt_raw() {
    local json='{}'
    [[ -r $NM_OPTIONS ]] && json=$(<"$NM_OPTIONS")
    jq -j --arg k "$1" '.[$k] as $v | if $v == null then "" elif ($v | type) == "string" then ($v | split("\u0000") | join("<NUL>")) else ($v | tojson) end' <<<"$json"
}

# nm_resolve_id_token_alg: sets NM_ID_TOKEN_ALG to the algorithm the app expects the issuer to sign ID
# tokens with (option account_id_token_alg; unset, null or empty means ES256). Only the exact values
# ES256 and RS256 are accepted (no trimming, no case folding), so a typo stops the app here instead of
# failing at the first sign-in with upstream's "unexpected JWT alg". Returns 1 with NM_ID_TOKEN_ALG_ERROR
# set (naming the option and the allowed values) otherwise. It does not affect how the app authenticates
# to the issuer (private_key_jwt with the ES256 key).
nm_resolve_id_token_alg() {
    local value
    NM_ID_TOKEN_ALG=ES256
    NM_ID_TOKEN_ALG_ERROR=
    value=$(nm_opt_raw account_id_token_alg; printf x)
    value=${value%x}
    case $value in
        '' | ES256) return 0 ;;
        RS256) NM_ID_TOKEN_ALG=RS256; return 0 ;;
    esac
    NM_ID_TOKEN_ALG=
    value=${value:0:30}
    NM_ID_TOKEN_ALG_ERROR="account_id_token_alg '${value//[^[:print:]]/?}' is not valid. It must be exactly ES256 or RS256 (upper case, nothing else): the signing algorithm your OIDC issuer uses for this client's ID tokens. Choose ES256 (the default) or RS256 on the app's Configuration tab."
    return 1
}

# nm_safe_echo <value> [max-length]: a value made safe to print in a log line: control characters become ?,
# the userinfo of a URL (user:password@) becomes ***, long values are cut with "...".
nm_safe_echo() {
    local value=$1 max=${2:-60}
    if [[ $value =~ ^([A-Za-z][A-Za-z0-9+.-]*://)[^/?#]*@(.*)$ ]]; then value="${BASH_REMATCH[1]}***@${BASH_REMATCH[2]}"; fi
    if (( ${#value} > max )); then value="${value:0:max}..."; fi
    printf '%s' "${value//[^[:print:]]/?}"
}

# nm_check_upstream_options: account_issuer, default_ses_region and account_required_acr are validated by
# Nightmail itself when the API and the runner start, with rules the Supervisor's schema (url / str) does
# not have (for example the schema's url accepts http://, Nightmail needs https://). A bad value would pass
# init and then crash-loop both processes with a CONFIG_INVALID line that names no option. opt-check.mjs
# runs Nightmail's own loadConfig on the values the app would get, so the rules are exactly upstream's.
# Returns 1 with NM_UPSTREAM_OPTS_ERROR set (naming the first bad option and the rule); returns 0 when all
# are accepted, or when the check itself could not run (NM_UPSTREAM_OPTS_WARNING says so; it never blocks a
# valid configuration). Values reach node through the environment, never argv.
nm_check_upstream_options() {
    local out rc=0 issuer region acr shown
    NM_UPSTREAM_OPTS_ERROR=
    NM_UPSTREAM_OPTS_WARNING=
    issuer=$(nm_opt account_issuer)
    region=$(nm_opt default_ses_region)
    acr=$(nm_opt account_required_acr)
    out=$(export NM_CHK_ISSUER="$issuer" NM_CHK_REGION="$region" NM_CHK_ACR="$acr"; cd /opt/nightmail && s6-setuidgid nightmail node "$NM_LIB/opt-check.mjs" 2>/dev/null) || rc=$?
    if (( rc == 0 )); then return 0; fi
    if (( rc != 1 )); then
        NM_UPSTREAM_OPTS_WARNING="could not run the startup check of account_issuer, default_ses_region and account_required_acr (exit $rc); continuing without it"
        return 0
    fi
    case $(head -n 1 <<<"$out") in
        ACCOUNT_ISSUER)
            shown=$(nm_safe_echo "$issuer" 80)
            NM_UPSTREAM_OPTS_ERROR="account_issuer '$shown' is not valid. It must be an https:// URL, for example https://account.anoma.ly or https://issuer.example/realms/main (a path is fine; http:// and any other scheme are refused by Nightmail). Set it to the address of your OIDC issuer." ;;
        DEFAULT_SES_REGION)
            shown=$(nm_safe_echo "$region")
            NM_UPSTREAM_OPTS_ERROR="default_ses_region '$shown' is not valid. It must be an AWS region name in lower case, for example us-east-1, eu-west-2 or us-gov-west-1, and must not be empty." ;;
        ACCOUNT_REQUIRED_ACR)
            shown=$(nm_safe_echo "$acr")
            NM_UPSTREAM_OPTS_ERROR="account_required_acr '$shown' is not valid. It must be one or more values separated by single spaces (no tabs, no double spaces, no leading or trailing space) and at most 512 characters. Leave it empty if you do not need to require a sign-in method." ;;
        *)
            NM_UPSTREAM_OPTS_WARNING="the startup check of the Nightmail options gave an unexpected answer; continuing without it"
            return 0 ;;
    esac
    return 1
}

# nm_check_allowed_subjects: every item must be a non-empty string without a
# comma, because upstream splits AUTH_ALLOWED_SUBJECTS on commas. Returns 1 with
# NM_SUBJECTS_ERROR set (naming the item, never its value).
nm_check_allowed_subjects() {
    local json='{}'
    [[ -r $NM_OPTIONS ]] && json=$(<"$NM_OPTIONS")
    NM_SUBJECTS_ERROR=$(jq -r '
        (.allowed_subjects // []) as $a
        | if ($a | type) != "array" then "must be a list"
          else [$a | to_entries[] | .key as $i | .value as $v
            | if ($v | type) != "string" then "item \($i + 1) is not a string"
              elif ($v | gsub("^\\s+|\\s+$"; "") | length) == 0 then "item \($i + 1) is empty"
              elif ($v | contains(",")) then "item \($i + 1) contains a comma"
              else empty end] | first // empty
          end' <<<"$json")
    if [[ -z $NM_SUBJECTS_ERROR ]]; then return 0; fi
    NM_SUBJECTS_ERROR="allowed_subjects $NM_SUBJECTS_ERROR. Subjects are joined with commas upstream, so list each subject as its own non-empty item without a comma."
    return 1
}

# nm_opt_bool <key>: prints "true" or "false".
nm_opt_bool() {
    local json='{}'
    [[ -r $NM_OPTIONS ]] && json=$(<"$NM_OPTIONS")
    jq -r --arg k "$1" '(.[$k] == true) | tostring' <<<"$json"
}

# ---------------------------------------------------------------------------
# Secrets: generated once, never regenerated, never logged.
# ---------------------------------------------------------------------------

nm_rand_hex() { # <bytes>
    head -c "$1" /dev/urandom | od -An -tx1 | tr -d ' \n'
}

# nm_ensure_secret <name> <bytes> [prefix]
nm_ensure_secret() {
    local file="$NM_SECRETS/$1" tmp
    [[ -s $file ]] && return 0
    tmp=$(umask 077 && mktemp "$NM_SECRETS/.new.XXXXXX")
    printf '%s%s' "${3-}" "$(nm_rand_hex "$2")" >"$tmp"
    chmod 0600 "$tmp"
    sync # reach the disk before the rename, so power loss cannot leave an empty secret
    mv "$tmp" "$file"
    sync
}

nm_ensure_all_secrets() {
    nm_ensure_secret root_secret 32
    nm_ensure_secret pg_password 24
    nm_ensure_secret garage_rpc_secret 32
    nm_ensure_secret garage_admin_token 24
    nm_ensure_secret s3_key_id 12 GK # Garage requires GK + 24 hex
    nm_ensure_secret s3_secret 32
}

nm_secret() { cat "$NM_SECRETS/$1"; }

# ---------------------------------------------------------------------------
# OIDC client key (P-256 private JWK). Keys move on stdin/stdout only, and the
# helper's error text never contains any part of the key.
# ---------------------------------------------------------------------------

nm_oidc_key() { node "$NM_LIB/oidc-key.mjs" "$@"; }

# Generated once, never replaced: ANY existing file (even an empty or broken one) is left
# alone, because the issuer holds the matching public key. Written like the other secrets:
# temp file in the same directory, mode 0600, flushed, renamed.
nm_oidc_ensure_key() {
    local tmp
    [[ -e $NM_OIDC_KEY ]] && return 0
    [[ -d $NM_SECRETS ]] || { nm_err "$NM_SECRETS does not exist"; return 1; }
    tmp=$(umask 077 && mktemp "$NM_SECRETS/.new.XXXXXX")
    if ! { nm_oidc_key generate >"$tmp" && nm_oidc_key validate <"$tmp"; } 2>/dev/null; then
        rm -f "$tmp"
        nm_err "could not generate the OIDC client key"
        return 1
    fi
    chmod 0600 "$tmp"
    sync
    mv "$tmp" "$NM_OIDC_KEY"
    sync
}

# The key the app uses: the option wins over the generated file.
nm_oidc_key_json() {
    local opt
    opt=$(nm_opt account_client_private_key)
    if [[ -n $opt ]]; then printf '%s\n' "$opt"; return 0; fi
    [[ -s $NM_OIDC_KEY ]] && cat "$NM_OIDC_KEY"
}

# nm_oidc_check_key: prints the reason (never the value) and returns 1 when the
# effective key is unusable.
nm_oidc_check_key() {
    local err
    err=$(nm_oidc_key_json | nm_oidc_key validate 2>&1) || { printf '%s' "${err:-there is no key}"; return 1; }
}

# nm_oidc_file_problem: prints why the stored key file cannot be used (never any of its
# content) and returns 1; returns 0 when it is a usable key or does not exist.
nm_oidc_file_problem() {
    local why
    [[ -e $NM_OIDC_KEY ]] || return 0
    if [[ ! -s $NM_OIDC_KEY ]]; then why='the file is empty'
    elif why=$(nm_oidc_key validate <"$NM_OIDC_KEY" 2>&1); then return 0
    fi
    printf 'the stored sign-in key %s is not a valid P-256 private JWK (%s). To fix it from the Home Assistant UI: paste the previous key into the app option account_client_private_key (the option wins, and this file then only causes a warning), or restore a Home Assistant backup of this app. Deleting the file needs access to the app data folder (for example with the SSH add-on) and generates a NEW key, which you must then register with your issuer. The file was not touched.' "$NM_OIDC_KEY" "$why"
    return 1
}

nm_oidc_public_jwk() { nm_oidc_key_json | nm_oidc_key public; }

# nm_cli_keygen: nightmail-keygen. Same public_url and key as the services use.
nm_cli_keygen() {
    local problem
    nm_resolve_public_url || { nm_err "$NM_PUBLIC_URL_ERROR"; return 1; }
    nm_resolve_id_token_alg || { nm_err "$NM_ID_TOKEN_ALG_ERROR"; return 1; }
    if [[ -z $(nm_opt account_client_private_key) ]]; then
        nm_oidc_ensure_key || return 1
        problem=$(nm_oidc_file_problem) || { nm_err "$problem"; return 1; }
    else
        problem=$(nm_oidc_check_key) || { nm_err "the option account_client_private_key is not usable: $problem"; return 1; }
    fi
    nm_print_registration
}

# nm_print_registration: everything the issuer needs, PUBLIC material only.
# Needs NM_PUBLIC_URL (nm_resolve_public_url).
nm_print_registration() {
    local pub
    nm_resolve_id_token_alg || { nm_err "$NM_ID_TOKEN_ALG_ERROR"; return 1; }
    pub=$(nm_oidc_public_jwk) || { nm_err "could not read the OIDC client key"; return 1; }
    nm_log "=================== SIGN-IN SETUP: register this client with your OIDC issuer ==================="
    if (( NM_PUBLIC_URL_FALLBACK )); then
        nm_log "NOTE: public_url is not set, so the URLs below are the local fallback $NM_PUBLIC_URL and will not work"
        nm_log "for a real issuer. Set the option public_url to the https address you serve Nightmail on and restart first."
    fi
    nm_log "Issuer ............... $(nm_opt account_issuer)"
    nm_log "Client type .......... confidential"
    nm_log "Redirect URL ........ $NM_PUBLIC_URL/api/auth/callback/account"
    nm_log "Post-logout URL ..... $NM_PUBLIC_URL/ (optional: this app version does not use it, register it only if your issuer insists on one)"
    nm_log "Token endpoint auth .. private_key_jwt, signing algorithm ES256"
    nm_log "PKCE ................. S256"
    nm_log "Scopes ............... openid profile email"
    nm_log "Response / grant ..... code / authorization_code"
    nm_log "ID token signing alg . $NM_ID_TOKEN_ALG"
    if [[ $NM_ID_TOKEN_ALG == RS256 ]]; then
        nm_log "(this app expects ID tokens signed with RS256: make sure your issuer signs this client's ID tokens with RS256; most Keycloak/Authentik setups do by default)"
    else
        nm_log "(if your issuer signs ID tokens with RS256 by default, set this client's ID token signing algorithm to ES256 in the issuer, or set the app option account_id_token_alg to RS256)"
    fi
    nm_log "(pushed authorization requests, and DPoP with ES256, are used automatically when the issuer advertises them; nothing to set)"
    nm_log "Public key (JWK), one line:"
    nm_log "$pub"
    nm_log "Public key as a JWKS (if the issuer asks for a key set):"
    nm_log "{\"keys\":[$pub]}"
    nm_log "Register this client with your OIDC issuer, put the client id it gives you into the app option"
    nm_log "account_client_id and restart the app; then try to sign in once and read this log for the refused"
    nm_log "sign-in, and copy its subject into the app option allowed_subjects."
    nm_log "=================================================================================================="
}

# ---------------------------------------------------------------------------
# public_url: origin only; https, or http on localhost / 127.0.0.1.
# Sets NM_PUBLIC_URL, and NM_PUBLIC_URL_FALLBACK=1 when it was empty.
# Returns 1 with NM_PUBLIC_URL_ERROR set when invalid. Prints nothing.
# ---------------------------------------------------------------------------
nm_resolve_public_url() {
    local url re_https re_local
    re_https='^https://[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?(:[0-9]{1,5})?$'
    re_local='^http://(localhost|127\.0\.0\.1)(:[0-9]{1,5})?$'
    NM_PUBLIC_URL_FALLBACK=0
    NM_PUBLIC_URL_ERROR=
    url=$(nm_opt public_url)
    if [[ -z $url ]]; then
        NM_PUBLIC_URL_FALLBACK=1
        NM_PUBLIC_URL=$NM_DEFAULT_PUBLIC_URL
        return 0
    fi
    url=${url%/}
    if [[ $url =~ $re_https || $url =~ $re_local ]]; then
        if [[ $url =~ :([0-9]+)$ ]] && (( 10#${BASH_REMATCH[1]} < 1 || 10#${BASH_REMATCH[1]} > 65535 )); then
            NM_PUBLIC_URL_ERROR="public_url '$url' has an invalid port (must be 1-65535)."
            return 1
        fi
        NM_PUBLIC_URL=$url
        return 0
    fi
    NM_PUBLIC_URL_ERROR="public_url '$url' is invalid. It must be an origin only (no path, query, fragment or credentials) and either https://host[:port], or http://localhost[:port] / http://127.0.0.1[:port]. Put an HTTPS reverse proxy in front of port 8787 and use its https:// origin."
    return 1
}

# ---------------------------------------------------------------------------
# Environment for the Nightmail processes (api, worker, migrate).
# Exports only non-empty values: upstream takes the first DEFINED name even
# when it is empty, and S3_REGION / DEFAULT_SES_REGION must never be empty.
# ---------------------------------------------------------------------------

nm_export_if() { # <name> <value>
    if [[ -n ${2-} ]]; then export "$1=$2"; fi
    return 0
}

nm_export_app_env() {
    local live client_id client_key pw root s3_id s3_key
    nm_resolve_public_url || { nm_err "$NM_PUBLIC_URL_ERROR"; return 1; }
    nm_resolve_id_token_alg || { nm_err "$NM_ID_TOKEN_ALG_ERROR"; return 1; }
    pw=$(nm_secret pg_password)

    root=$(nm_secret root_secret)
    s3_id=$(nm_secret s3_key_id)
    s3_key=$(nm_secret s3_secret)

    export NODE_ENV=production PORT=8787 HOST=0.0.0.0 HOME=/nonexistent
    export NIGHTMAIL_ROOT_SECRET="$root"
    export DATABASE_URL="postgres://nightmail:${pw}@127.0.0.1:5432/nightmail"
    export PUBLIC_URL="$NM_PUBLIC_URL"
    export S3_BUCKET=nightmail S3_REGION=us-east-1 S3_ENDPOINT=http://127.0.0.1:3900
    export S3_ACCESS_KEY_ID="$s3_id" S3_SECRET_ACCESS_KEY="$s3_key"
    export AWS_EC2_METADATA_DISABLED=true

    nm_export_if ACCOUNT_ISSUER "$(nm_opt account_issuer)"
    nm_export_if ACCOUNT_REQUIRED_ACR "$(nm_opt account_required_acr)"
    nm_export_if AUTH_ALLOWED_SUBJECTS "$(nm_opt_list allowed_subjects)"
    nm_export_if DEFAULT_SES_REGION "$(nm_opt default_ses_region)"

    # Sign-in client: all of these or none. The key goes into the environment as one JSON
    # string (never argv): the option if set, else the generated file. The ID token algorithm
    # (never empty: ES256 or RS256) only means something together with the client.
    client_id=$(nm_opt account_client_id)
    if [[ -n $client_id ]]; then
        client_key=$(nm_oidc_key_json || true)
        if [[ -n $client_key ]]; then
            export ACCOUNT_CLIENT_ID="$client_id" ACCOUNT_CLIENT_PRIVATE_KEY="$client_key"
            export ACCOUNT_ID_TOKEN_ALG="$NM_ID_TOKEN_ALG"
        fi
    fi

    # AWS credentials only reach the process when live SES is switched on, so
    # simulated mode can never send even if keys were typed into the options.
    live=$(nm_opt_bool enable_live_ses)
    export ENABLE_LIVE_SES="$live"
    unset AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN AWS_PROFILE
    if [[ $live == true ]]; then
        nm_export_if AWS_ACCESS_KEY_ID "$(nm_opt aws_access_key_id)"
        nm_export_if AWS_SECRET_ACCESS_KEY "$(nm_opt aws_secret_access_key)"
    fi
}

# nm_wait_for <label> <timeout-seconds> <command...>
nm_wait_for() {
    local label=$1 limit=$2 waited=0
    shift 2
    until "$@" >/dev/null 2>&1; do
        if (( waited >= limit )); then
            nm_err "timed out after ${limit}s waiting for $label"
            return 1
        fi
        if (( waited % 10 == 0 )); then nm_log "waiting for $label (${waited}s)"; fi
        sleep 1
        waited=$((waited + 1))
    done
    nm_log "$label is ready"
}

# ---------------------------------------------------------------------------
# Ordered shutdown. s6 stops every legacy service at the same moment, which
# would take Postgres and Garage away while the runner is still draining.
# These daemons therefore run as a child of the service script, and on the
# stop signal wait (bounded) until every database client has exited first.
# ---------------------------------------------------------------------------

nm_positive_int NM_APP_STOP_WAIT 25 # seconds; must stay below S6_SERVICES_GRACETIME (tests override it)
NM_DB_CLIENTS=(api worker signin-watch)  # everything that talks to Postgres

# Services record their pid (the script execs, so the pid is unchanged).
nm_record_pid() { printf '%s' "$$" >"$NM_RUN/$1.pid"; }

# nm_running_clients: names of the database clients that are still alive.
nm_running_clients() {
    local name pid
    for name in "${NM_DB_CLIENTS[@]}"; do
        pid=$(cat "$NM_RUN/$name.pid" 2>/dev/null || true)
        if [[ -n $pid ]] && kill -0 "$pid" 2>/dev/null; then printf '%s ' "$name"; fi
    done
}

nm_apps_running() { [[ -n $(nm_running_clients) ]]; }

nm_stop_daemon() { # <received signal name>
    local ticks=$((NM_APP_STOP_WAIT * 5))
    NM_STOPPING=1
    NM_STOP_REQUEST=$1
    # Signal before the daemon exists: nm_run_daemon notices NM_STOPPING.
    if [[ -z $NM_DAEMON_PID ]]; then return 0; fi
    nm_log "stop requested (SIG$1): waiting for the API, worker and sign-in watcher to exit first, then sending SIG$NM_DAEMON_SIGNAL"
    while (( ticks > 0 )) && nm_apps_running; do
        sleep 0.2
        ticks=$((ticks - 1))
    done
    if nm_apps_running; then nm_warn "still running after ${NM_APP_STOP_WAIT}s: $(nm_running_clients); sending SIG$NM_DAEMON_SIGNAL anyway"; fi
    kill -s "$NM_DAEMON_SIGNAL" "$NM_DAEMON_PID" 2>/dev/null || true
}

# nm_run_daemon <signal-to-forward> <command...>: never returns; exits with the
# daemon's status. s6 sends TERM to the service script; the daemon is sent
# <signal-to-forward> once the database clients are gone.
nm_run_daemon() {
    local rc=0
    NM_DAEMON_SIGNAL=$1
    NM_DAEMON_PID=
    NM_STOPPING=0
    NM_STOP_REQUEST=
    shift
    trap 'nm_stop_daemon TERM' TERM
    trap 'nm_stop_daemon INT' INT
    if (( NM_STOPPING )); then exit 0; fi
    "$@" &
    NM_DAEMON_PID=$!
    # A stop that arrived while the daemon was starting.
    if (( NM_STOPPING )); then nm_stop_daemon "$NM_STOP_REQUEST"; fi
    wait "$NM_DAEMON_PID" || rc=$?
    # A trapped signal interrupts the first wait; the daemon is still ours to reap.
    if kill -0 "$NM_DAEMON_PID" 2>/dev/null; then wait "$NM_DAEMON_PID" || rc=$?; fi
    exit "$rc"
}

# shellcheck source=signin.sh
source "$NM_LIB/signin.sh"
