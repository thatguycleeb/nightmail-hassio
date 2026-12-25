#!/usr/bin/with-contenv bash
# Runs before any service. Prepares /data, secrets, config and the Postgres
# cluster. Needs no running service. Idempotent: a second run changes nothing.
set -euo pipefail
# shellcheck source=../../usr/lib/nightmail/lib.sh
source /usr/lib/nightmail/lib.sh

die() { nm_err "$*"; exit 1; }

# write_if_changed <path> <mode> <owner:group>; content on stdin.
write_if_changed() {
    local path=$1 mode=$2 owner=$3 tmp
    tmp=$(umask 077 && mktemp "$path.new.XXXXXX")
    cat >"$tmp"
    if [[ -f $path ]] && cmp -s "$tmp" "$path"; then
        rm -f "$tmp"
    else
        mv "$tmp" "$path"
    fi
    chmod "$mode" "$path"
    chown "$owner" "$path"
}

# chown_tree <user> <group> <dir>: touches only entries that are wrong, so an
# unchanged tree is not rewritten (uids are not stable across image changes).
chown_tree() {
    find "$3" \( ! -user "$1" -o ! -group "$2" \) -exec chown -h "$1:$2" {} +
}

check_options() {
    if [[ -e $NM_OPTIONS ]] && ! jq -e 'type == "object"' "$NM_OPTIONS" >/dev/null 2>&1; then
        die "$NM_OPTIONS is not a valid JSON object"
    fi
}

make_dirs() {
    install -d -m 0700 -o root -g root "$NM_SECRETS"
    install -d -m 0755 /data/garage
    install -d -m 0700 "$NM_GARAGE_DIR/meta" "$NM_GARAGE_DIR/data"
    install -d -o postgres -g postgres -m 0775 /run/postgresql
    rm -rf "$NM_RUN"
    install -d -m 0755 "$NM_RUN"
}

# The root secret signs links and encrypts stored webhook secrets. If a database
# already exists, a missing or empty one means /data/secrets was lost: never
# invent a new one over existing data.
check_root_secret() {
    [[ -f $NM_PG_DATA/PG_VERSION ]] || return 0
    [[ -s $NM_SECRETS/root_secret ]] && return 0
    die "$NM_SECRETS/root_secret is missing or empty, but a database already exists in $NM_PG_DATA. Restore $NM_SECRETS/root_secret from your backup (Home Assistant backups include /data). A newly generated secret would invalidate stored webhook secrets, sessions and signed links, so none was created. The data was not touched."
}

check_options_values() {
    nm_resolve_public_url || die "$NM_PUBLIC_URL_ERROR"
    nm_check_allowed_subjects || die "$NM_SUBJECTS_ERROR"
    nm_resolve_id_token_alg || die "$NM_ID_TOKEN_ALG_ERROR"
    nm_check_upstream_options || die "$NM_UPSTREAM_OPTS_ERROR"
    if [[ -n $NM_UPSTREAM_OPTS_WARNING ]]; then nm_warn "$NM_UPSTREAM_OPTS_WARNING"; fi
}

check_public_url() {
    if (( NM_PUBLIC_URL_FALLBACK )); then
        nm_warn "public_url is not set; set it to the https origin you serve Nightmail on. Using $NM_PUBLIC_URL (sign-in only works from this container)."
    else
        nm_log "public_url: $NM_PUBLIC_URL"
    fi
    if [[ $(nm_opt_bool enable_live_ses) == true ]]; then
        nm_warn "enable_live_ses is ON: Nightmail will send REAL email through Amazon SES with the configured AWS credentials."
    fi
}

# The sign-in client key. Validated BEFORE anything else is created: a supplied option wins and
# must be usable (upstream reads it only at the first sign-in, so a bad one would otherwise surface
# much later); with no option, an existing key file must be usable and is never touched, replaced
# or regenerated (the issuer holds its public half). A missing file is generated later.
check_signin_key() {
    local why
    if [[ -n $(nm_opt account_client_private_key) ]]; then
        why=$(nm_oidc_check_key) || die "the option account_client_private_key is not usable: $why. It must be one JSON object holding a P-256 private JWK: kty \"EC\", crv \"P-256\", x, y, d and a non-empty kid. Fix the option, or clear it to use the key the app generated."
        why=$(nm_oidc_file_problem) || nm_warn "$why The option account_client_private_key is set and wins, so this does not stop the app."
    else
        why=$(nm_oidc_file_problem) || die "$why"
    fi
}

# Generated once on the first start; public material is shown while no client id is
# configured, so the key can be registered first.
setup_signin_client() {
    local client_id generated=0
    [[ -e $NM_OIDC_KEY ]] || generated=1
    nm_oidc_ensure_key || die "could not create $NM_OIDC_KEY"
    client_id=$(nm_opt account_client_id)
    if [[ -n $client_id ]]; then
        nm_log "sign-in client configured: issuer=$(nm_opt account_issuer) client_id=$client_id id_token_alg=$NM_ID_TOKEN_ALG"
        # A key that was just generated while a client is already registered (the file was lost or
        # deleted): that client still holds the OLD public key, and the only place the user can see
        # the new one is this log. Not needed when the option key is in use (it wins over the file).
        if (( generated )) && [[ -z $(nm_opt account_client_private_key) ]]; then
            nm_warn "a NEW sign-in key was generated; the client $client_id registered with your issuer still holds the OLD public key. Register this new public key with it, or restore the old key (backup of /data/secrets, or paste it into the option account_client_private_key)."
            nm_print_registration || die "could not print the sign-in registration details"
        fi
    else
        nm_print_registration || die "could not print the sign-in registration details"
    fi
}

write_garage_config() {
    local rpc admin
    rpc=$(nm_secret garage_rpc_secret)
    admin=$(nm_secret garage_admin_token)
    write_if_changed "$NM_GARAGE_CONF" 0640 root:garage <<TOML
metadata_dir = "$NM_GARAGE_DIR/meta"
data_dir = "$NM_GARAGE_DIR/data"
db_engine = "lmdb"
replication_factor = 1

rpc_bind_addr = "127.0.0.1:3901"
rpc_public_addr = "127.0.0.1:3901"
rpc_secret = "$rpc"

[s3_api]
s3_region = "us-east-1"
api_bind_addr = "127.0.0.1:3900"

[admin]
api_bind_addr = "127.0.0.1:3903"
admin_token = "$admin"
TOML
}

check_pg_version() {
    local want have
    [[ -f $NM_PG_DATA/PG_VERSION ]] || return 0
    want=$(postgres --version | sed -E 's/.* ([0-9]+)(\.[0-9]+)*$/\1/')
    have=$(<"$NM_PG_DATA/PG_VERSION")
    [[ $have == "$want" ]] ||
        die "$NM_PG_DATA holds a PostgreSQL $have cluster but this app ships PostgreSQL $want. Refusing to start; the data was not touched. Restore a backup taken with a matching app version or migrate the data (pg_upgrade / dump and restore) first."
}

# Only the postgres OS user (peer, unix socket) and the app role (TCP, loopback).
# Rewritten on every start so an existing cluster heals to exactly these rules.
write_pg_hba() { # <cluster dir>
    write_if_changed "$1/pg_hba.conf" 0600 postgres:postgres <<'HBA'
local   all         postgres                    peer
host    nightmail   nightmail   127.0.0.1/32    scram-sha-256
HBA
}

# The cluster is built (initdb + configuration) in a scratch directory and moved
# into place with one rename, so an interrupted first start never leaves a
# half-initialised cluster that looks complete.
init_postgres() {
    local scratch=$NM_PG_SCRATCH
    [[ -f $NM_PG_DATA/PG_VERSION ]] && return 0
    if [[ -d $NM_PG_DATA ]] && [[ -n $(ls -A "$NM_PG_DATA") ]]; then
        die "$NM_PG_DATA is not empty but has no PG_VERSION, so it is not a PostgreSQL cluster this app can use. Refusing to touch it; move it away or restore a backup."
    fi
    nm_log "initialising a new PostgreSQL cluster in $NM_PG_DATA"
    install -d -o postgres -g postgres -m 0700 "$scratch"
    s6-setuidgid postgres initdb -D "$scratch" -U postgres -E UTF8 --locale=C.UTF-8 \
        --auth-host=scram-sha-256 --auth-local=peer >/dev/null
    write_pg_hba "$scratch"
    sync
    rmdir "$NM_PG_DATA" 2>/dev/null || true # an empty directory would make mv move into it
    mv "$scratch" "$NM_PG_DATA"
    sync
}

fix_ownership() {
    chown postgres:postgres "$NM_PG_DATA"
    chmod 0700 "$NM_PG_DATA"
    chown root:garage "$NM_GARAGE_DIR"
    chmod 0750 "$NM_GARAGE_DIR"
    chown garage:garage "$NM_GARAGE_DIR/meta" "$NM_GARAGE_DIR/data"
    chown_tree postgres postgres "$NM_PG_DATA"
    chown_tree garage garage "$NM_GARAGE_DIR/meta"
    chown_tree garage garage "$NM_GARAGE_DIR/data"
    chown root:root "$NM_SECRETS"
    chmod 0700 "$NM_SECRETS"
    chown_tree root root "$NM_SECRETS"
    find "$NM_SECRETS" -type f ! -perm 0600 -exec chmod 0600 {} +
}

main() {
    check_options
    rm -rf "$NM_PG_SCRATCH" # leftover of an interrupted first start
    make_dirs
    check_root_secret
    check_signin_key
    nm_ensure_all_secrets
    check_options_values
    check_public_url
    setup_signin_client
    write_garage_config
    check_pg_version
    init_postgres
    write_pg_hba "$NM_PG_DATA"
    fix_ownership
    nm_log "init complete"
}

main
