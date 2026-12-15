# shellcheck shell=bash disable=SC2034
# Sign-in attempts: the log watcher and the `nightmail-signins` table share the
# query and, above all, the sanitizer here (sourced by lib.sh, not run).
#
# Every text column of nightmail_signin_attempts comes from the OIDC issuer, so
# it is untrusted. It is sanitized once, in SQL, before it ever reaches a shell
# variable, a log line or a terminal.

NM_SIGNIN_INTERVAL=${NM_SIGNIN_INTERVAL:-10}   # seconds between polls
NM_SIGNIN_WINDOW_HOURS=24
NM_SIGNIN_STARTUP_MAX=20
NM_SIGNIN_FIELD_MAX=120
NM_US=$'\x1f'                                   # field separator: a control character, so it cannot occur in sanitized data

# Replaced by '?': C0 controls (incl. TAB, LF, CR, ESC), DEL, C1 controls, the Unicode line and
# paragraph separators, and the bidirectional marks, overrides, embeddings and isolates.
NM_SIGNIN_BAD_CHARS='[\u0001-\u001f\u007f-\u009f؜‎‏  ‪-‮⁦-⁩]'

# nm_sql_clean <column>: SQL for one sanitized text column: NULL or empty -> '-',
# bad characters -> '?', longer than the cap -> first N characters plus '...'.
# Only NM_SIGNIN_FIELD_MAX+1 characters are ever looked at.
nm_sql_clean() {
    local max=$NM_SIGNIN_FIELD_MAX
    printf "regexp_replace(regexp_replace(left(coalesce(nullif(%s, ''), '-'), %d), '%s', '?', 'g'), '^(.{%d}).+\$', '\\\\1...')" \
        "$1" "$((max + 1))" "$NM_SIGNIN_BAD_CHARS" "$max"
}

# nm_signin_sql <rows|table> <hours> <limit> <refused-only 0|1>
# "rows" prepends a key column (md5 of the raw issuer+subject) for change detection.
# Refused = every outcome except signed_in and signed_in:<how> (admitted sign-ins).
nm_signin_sql() {
    local kind=$1 hours=$2 limit=$3 refused=$4 key='' filter=''
    if [[ $kind == rows ]]; then key="md5(issuer || chr(31) || subject), "; fi
    if (( refused )); then filter="AND outcome !~ '^signed_in(:|\$)'"; fi
    cat <<SQL
SELECT ${key}to_char(last_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"') AS last_at,
  $(nm_sql_clean outcome) AS outcome, attempts,
  $(nm_sql_clean subject) AS subject, $(nm_sql_clean email) AS email,
  $(nm_sql_clean name) AS name, $(nm_sql_clean issuer) AS issuer
FROM nightmail_signin_attempts
WHERE last_at > now() - make_interval(hours => $hours) $filter
ORDER BY nightmail_signin_attempts.last_at DESC, nightmail_signin_attempts.subject
LIMIT $limit;
SQL
}

# nm_signin_psql <psql options...> -c <sql>: the app role over loopback TCP; the password
# comes from PGPASSWORD in the environment, never from argv. -c (one command) makes psql
# exit non-zero when the query fails; a script on stdin would exit 0 after an error.
nm_signin_psql() {
    PGCONNECT_TIMEOUT=3 PGCLIENTENCODING=UTF8 psql -X -q -h 127.0.0.1 -p 5432 -U nightmail -d nightmail "$@"
}

# ---------------------------------------------------------------------------
# nightmail-signins [HOURS]
# ---------------------------------------------------------------------------
nm_cli_signins() {
    local hours=${1:-24} sql out err errfile rc=0
    if [[ ! $hours =~ ^[0-9]{1,4}$ ]] || (( 10#$hours < 1 )); then
        nm_err "usage: nightmail-signins [HOURS]   (HOURS is a whole number from 1 to 9999, default 24)"
        return 2
    fi
    PGPASSWORD=$(nm_secret pg_password 2>/dev/null) || { nm_err "cannot read $NM_SECRETS/pg_password (run as root inside the app container)"; return 1; }
    export PGPASSWORD
    sql=$(nm_signin_sql table "$((10#$hours))" 200 0)
    errfile=$(mktemp)
    out=$(nm_signin_psql -P pager=off -c "$sql" 2>"$errfile") || rc=$?
    err=$(head -c 400 "$errfile")
    err=${err//[^[:print:]]/ }
    rm -f "$errfile"
    if (( rc != 0 )); then
        if [[ $err == *"nightmail_signin_attempts"*"does not exist"* ]]; then
            nm_err "the table nightmail_signin_attempts does not exist yet: the app has not finished its first start (database migrations)."
        else
            nm_err "could not read the sign-in attempts: PostgreSQL is not reachable or refused the query. ${err}"
        fi
        return 1
    fi
    printf 'Sign-in attempts in the last %d h (UTC, newest first, at most 200). Outcomes "signed_in..." were admitted; add the subject of a refused person to the option allowed_subjects.\n' "$((10#$hours))"
    printf '%s\n' "$out"
}

# ---------------------------------------------------------------------------
# signin-watch service
# ---------------------------------------------------------------------------

# Sleep that a TERM interrupts at once.
nm_nap() {
    sleep "$1" &
    NM_NAP_PID=$!
    wait "$NM_NAP_PID" || true
}

nm_watch_stop() {
    if [[ -n ${NM_NAP_PID-} ]]; then kill "$NM_NAP_PID" 2>/dev/null || true; fi
    [[ -n ${NM_SIGNIN_ERRFILE-} ]] && rm -f "$NM_SIGNIN_ERRFILE"
    exit 0
}

NM_SIGNIN_TABLE_MISSING=0

# nm_signin_fetch: refused rows of the window, newest first, into NM_SIGNIN_ROWS.
# On failure NM_SIGNIN_ERR holds a short single-line reason.
nm_signin_fetch() {
    local sql err
    sql=$(nm_signin_sql rows "$NM_SIGNIN_WINDOW_HOURS" 200 1)
    if NM_SIGNIN_ROWS=$(nm_signin_psql -A -t -F "$NM_US" -c "$sql" 2>"$NM_SIGNIN_ERRFILE"); then
        return 0
    fi
    err=$(head -c 300 "$NM_SIGNIN_ERRFILE" | head -n 1)
    NM_SIGNIN_ERR=${err//[^[:print:]]/?}
    NM_SIGNIN_TABLE_MISSING=0
    if [[ $NM_SIGNIN_ERR == *"nightmail_signin_attempts"*"does not exist"* ]]; then NM_SIGNIN_TABLE_MISSING=1; fi
    return 1
}

# nm_signin_log_row <fields...>: one log line for one refused sign-in.
nm_signin_log_row() { # key last_at outcome attempts subject email name issuer
    local outcome=$3 attempts=$4 advice
    advice='To allow this person, add the subject to the app option "allowed_subjects" and restart the app.'
    if [[ $outcome == method_required ]]; then
        advice='The sign-in did not use a method that the option "account_required_acr" accepts; adding the subject does not help.'
    fi
    nm_log "sign-in REFUSED ($outcome, attempts=$attempts, last=$2): subject=$5 email=$6 name=$7. $advice"
}

# nm_signin_handle <startup 0|1>: log the rows in NM_SIGNIN_ROWS that are new or changed.
# Rows arrive newest first. At startup the newest few are listed, the rest only remembered;
# afterwards changes are logged oldest first so the log reads in order.
nm_signin_handle() {
    local startup=$1 line key last outcome attempts subject email name issuer sig i shown=0 total=0
    local -a lines=() todo=()
    if [[ -n $NM_SIGNIN_ROWS ]]; then mapfile -t lines <<<"$NM_SIGNIN_ROWS"; fi
    for line in "${lines[@]}"; do
        IFS=$NM_US read -r key last outcome attempts subject email name issuer <<<"$line"
        [[ $key =~ ^[0-9a-f]{32}$ && $attempts =~ ^[0-9]+$ ]] || continue
        sig="$attempts|$outcome"
        total=$((total + 1))
        if [[ ${NM_SEEN[$key]-} != "$sig" ]]; then todo+=("$line"); fi
        NM_SEEN[$key]=$sig
    done
    if (( startup )); then
        nm_log "signin-watch: $total refused sign-in(s) in the last ${NM_SIGNIN_WINDOW_HOURS} h (newest first, at most $NM_SIGNIN_STARTUP_MAX listed); new ones are logged here within ${NM_SIGNIN_INTERVAL}s"
        for line in "${todo[@]}"; do
            (( shown >= NM_SIGNIN_STARTUP_MAX )) && break
            IFS=$NM_US read -r key last outcome attempts subject email name issuer <<<"$line"
            nm_signin_log_row "$key" "$last" "$outcome" "$attempts" "$subject" "$email" "$name" "$issuer"
            shown=$((shown + 1))
        done
        if (( total > shown )); then nm_log "signin-watch: $((total - shown)) older refusal(s) not listed; run nightmail-signins to see all"; fi
        return 0
    fi
    for ((i = ${#todo[@]} - 1; i >= 0; i--)); do
        IFS=$NM_US read -r key last outcome attempts subject email name issuer <<<"${todo[$i]}"
        nm_signin_log_row "$key" "$last" "$outcome" "$attempts" "$subject" "$email" "$name" "$issuer"
    done
}

# nm_signin_watch: never returns except on TERM. Runs as `nightmail`; PGPASSWORD is in its environment.
nm_signin_watch() {
    local waited=0 startup=1 now last_warn=0 table_noted=0
    declare -gA NM_SEEN=()
    NM_NAP_PID=
    NM_SIGNIN_ERRFILE=$(mktemp)
    trap nm_watch_stop TERM INT

    until [[ -e $NM_READY ]]; do
        if (( waited % 10 == 0 )); then nm_log "signin-watch: waiting for the API to finish migrations (${waited}s)"; fi
        nm_nap 1
        waited=$((waited + 1))
    done

    while true; do
        if nm_signin_fetch; then
            nm_signin_handle "$startup"
            startup=0
            table_noted=0
        elif (( NM_SIGNIN_TABLE_MISSING )); then
            if (( ! table_noted )); then nm_log "signin-watch: the sign-in table does not exist yet; waiting"; table_noted=1; fi
        else
            printf -v now '%(%s)T' -1
            if (( now - last_warn >= 60 )); then
                nm_warn "signin-watch: cannot read the sign-in table (${NM_SIGNIN_ERR}); will keep trying"
                last_warn=$now
            fi
        fi
        nm_nap "$NM_SIGNIN_INTERVAL"
    done
}
