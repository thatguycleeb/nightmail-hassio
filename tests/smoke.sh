#!/usr/bin/env bash
# Smoke tests for the nightmail-hassio image (amd64, local Docker): runtime (phase 2) and sign-in setup (phase 3).
#
#   tests/smoke.sh [WORKDIR]          WORKDIR gets one subdirectory per container
#   BUILD=1 tests/smoke.sh            build nightmail-hassio:phase3 first
#   IMAGE=... KEEP=1 tests/smoke.sh   other image tag / keep containers + data
#   NM_SMOKE_PORT_A / NM_SMOKE_PORT_B host ports (defaults 18787 / 18788); NM_SMOKE_PREFIX container name prefix
#
# Needs python3 with PyYAML on the host for the tests/check-config.py and tests/check-docs.py checks (section 9b).
# Fake values only. Live SES is never enabled except in one container that has
# NO network (`--network none`) to check the env mapping and the warning.
# Generated secrets stay inside the containers' /data volumes; values are never
# printed or copied out (checks compare hashes or grep inside the container).
# Cleans up only the nm-phase3-* containers and directories it created.
set -uo pipefail

IMAGE=${IMAGE:-nightmail-hassio:phase3}
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(dirname "$HERE")
OWN_WORK=0
if [[ -n ${1-} ]]; then
    WORK=$1
    mkdir -p "$WORK"
else
    WORK=$(mktemp -d "${TMPDIR:-/tmp}/nm-smoke.XXXXXX")
    OWN_WORK=1
fi
WORK=$(cd "$WORK" && pwd)
PFX=${NM_SMOKE_PREFIX:-nm-phase3} # container name prefix (parallel runs need different ones)
NAMES=("$PFX-a" "$PFX-b" "$PFX-c" "$PFX-e" "$PFX-f" "$PFX-g" "$PFX-h" "$PFX-i" "$PFX-j" "$PFX-probe")
DIRS=(a b c e f g h i j)
APORT=${NM_SMOKE_PORT_A:-18787}
BPORT=${NM_SMOKE_PORT_B:-18788}
PASSES=0
FAILS=0
EXPECTED_MIGRATIONS=453
# Pinned in the Dockerfile. The API process env is readable by its own uid
# (root has no CAP_SYS_PTRACE in a default container, so `docker exec` as root cannot read it).
APP_UID=10001

pass() { PASSES=$((PASSES + 1)); printf 'PASS  %s\n' "$*"; }
fail() { FAILS=$((FAILS + 1)); printf 'FAIL  %s\n' "$*"; }
info() { printf 'INFO  %s\n' "$*"; }
section() { printf '\n== %s\n' "$*"; }
# check <description> <command...>: PASS when the command succeeds.
check() { local d=$1; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }

now() { date +%s.%N; }
since() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }'; }

cleanup() {
    [[ ${KEEP-} == 1 ]] && { info "KEEP=1: leaving containers and $WORK"; return; }
    local n
    for n in "${NAMES[@]}"; do docker rm -f "$n" >/dev/null 2>&1; done
    # Data is owned by container uids, so remove it from inside a container.
    for n in "${DIRS[@]}"; do
        if [[ -d $WORK/$n ]]; then
            docker run --rm --entrypoint sh -v "$WORK/$n:/d" "$IMAGE" -c 'rm -rf /d/* /d/.[!.]*' >/dev/null 2>&1
            rmdir "$WORK/$n" 2>/dev/null
        fi
    done
    rm -rf "$WORK/shims-trace" "$WORK/shims-initdb"
    if (( OWN_WORK )); then rmdir "$WORK" 2>/dev/null; fi
    return 0
}

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

# write_options <dir> <json>
write_options() { mkdir -p "$1"; printf '%s' "$2" >"$1/options.json"; }

default_options() { # <public_url>
    printf '{"public_url":"%s","account_issuer":"https://account.anoma.ly","account_client_id":"","account_client_private_key":"","account_required_acr":"","account_id_token_alg":"ES256","allowed_subjects":[],"enable_live_ses":false,"default_ses_region":"us-east-1","aws_access_key_id":"","aws_secret_access_key":""}' "$1"
}

# run_container <name> <dir> [docker run args...]
run_container() {
    local name=$1 dir=$2
    shift 2
    docker run -d --name "$name" -v "$dir:/data" "$@" "$IMAGE" >/dev/null
}

# wait_ready <port> <limit-seconds>: seconds until /health/ready is 200, or "".
wait_ready() {
    local port=$1 limit=$2 start code
    start=$(now)
    while (( $(awk -v s="$start" -v n="$(now)" -v l="$limit" 'BEGIN { print (n - s > l) }') == 0 )); do
        code=$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$port/health/ready")
        if [[ $code == 200 ]]; then since "$start"; return 0; fi
        sleep 0.25
    done
    return 1
}

# Every harness command runs with the image's own PATH. The exec-trace shims (section 13) sit first on the
# PATH the CONTAINER was started with, and `docker exec` inherits that, so a plain `docker exec ... curl` or
# `... psql` would write to the trace itself and make "the services called X" checks pass on their own.
# Only trace_control deliberately goes through the shims.
dx() { docker exec -e "PATH=$IMAGE_PATH" "$@"; }

# api_pid <container>
api_pid() {
    dx "$1" sh -c "ps -o pid,args | awk '/dist\/server\.js/ && !/awk/ {print \$1; exit}'"
}

# env_names <container>: sorted variable NAMES of the API process.
env_names() {
    local pid
    pid=$(api_pid "$1")
    dx -u "$APP_UID" "$1" sh -c "tr '\0' '\n' </proc/$pid/environ | cut -d= -f1 | sort"
}

# env_sanity <container>: fail loudly if the env could not be read at all.
env_sanity() { grep -qx PUBLIC_URL <<<"$(env_names "$1")"; }

# env_value <container> <NAME>: value of one variable of the API process.
env_value() {
    local pid
    pid=$(api_pid "$1")
    dx -u "$APP_UID" "$1" sh -c "tr '\0' '\n' </proc/$pid/environ | sed -n 's/^$2=//p'"
}

# Runs a node script inside the container as `nightmail` with the app env.
run_in_app_env() { # <container> <script-in-container> [args] ; extra env via docker exec -e before
    local c=$1
    shift
    dx "${DX_ENV[@]}" "$c" bash -c 'source /usr/lib/nightmail/lib.sh; nm_export_app_env; cd /opt/nightmail; exec s6-setuidgid nightmail node "$@"' _ "$@"
}

has() { grep -q -- "$1" <<<"$2"; }
hasf() { grep -qF -- "$1" <<<"$2"; } # fixed string

ready_ok() { wait_ready "$@" >/dev/null; }

# in_data <dir-name> <sh command>: run a command as root against a work volume mounted at /d.
in_data() { docker run --rm --entrypoint sh -v "$WORK/$1:/d" "$IMAGE" -c "$2"; }

# ready_inside <container> <seconds>: /health/ready via docker exec (no published port needed).
ready_inside() {
    local i
    for ((i = 0; i < $2 * 2; i++)); do
        [[ $(dx "$1" curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8787/health/ready 2>/dev/null) == 200 ]] && return 0
        sleep 0.5
    done
    return 1
}

# health_state <container>: Docker's own health status (starting, healthy or unhealthy), or "none" without a HEALTHCHECK.
health_state() { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$1" 2>/dev/null; }

# wait_health <container> <status> <limit-seconds>: polls every 0.5 s (no fixed sleeps); prints the seconds it took, or returns 1.
wait_health() {
    local start
    start=$(now)
    while (( $(awk -v s="$start" -v n="$(now)" -v l="$3" 'BEGIN { print (n - s > l) }') == 0 )); do
        if [[ $(health_state "$1") == "$2" ]]; then since "$start"; return 0; fi
        sleep 0.5
    done
    return 1
}

# pg_hba probes: every one must be REFUSED by Postgres (exit != 0 and an auth/hba message).
# "label|uid inside the container|command"; the secret never leaves the container.
HBA_PROBES=(
    "nightmail role, TCP, wrong password|0|PGPASSWORD=wrong psql -w -h 127.0.0.1 -U nightmail -d nightmail"
    "postgres role, TCP, no password|0|psql -w -h 127.0.0.1 -U postgres -d postgres"
    "postgres role, TCP, with a password|0|PGPASSWORD=wrong psql -h 127.0.0.1 -U postgres -d postgres"
    "nightmail role, TCP, right password, database postgres|0|PGPASSWORD=\$(cat /data/secrets/pg_password) psql -h 127.0.0.1 -U nightmail -d postgres"
    "nightmail role, TCP, right password, database template1|0|PGPASSWORD=\$(cat /data/secrets/pg_password) psql -h 127.0.0.1 -U nightmail -d template1"
    "unix socket, OS user nightmail, role postgres|10001|psql -w -h /run/postgresql -U postgres -d postgres"
    "unix socket, OS user nightmail, role nightmail|10001|psql -w -h /run/postgresql -U nightmail -d nightmail"
    "unix socket, OS user garage, role postgres|100|psql -w -h /run/postgresql -U postgres -d postgres"
    "unix socket, OS user garage, role nightmail|100|psql -w -h /run/postgresql -U nightmail -d nightmail"
    "unix socket, OS user root, role postgres|0|psql -w -h /run/postgresql -U postgres -d postgres"
)

# hba_outcome <container> <uid> <command>: prints exactly one of
#   refused    exit != 0 with an authentication / pg_hba message
#   connected  the connection succeeded
#   error      anything else (timeout, missing binary, ...): never counts as a refusal
hba_outcome() {
    local out rc
    out=$(dx -u "$2" "$1" sh -c "PGCONNECT_TIMEOUT=5 $3 -Atc 'select 1' 2>&1"); rc=$?
    if (( rc == 0 )); then echo connected
    elif grep -Eq 'authentication failed|no pg_hba.conf entry' <<<"$out"; then echo refused
    else echo error
    fi
}

# hba_report <container>: one "label|outcome" line per probe.
hba_report() {
    local row label uid cmd
    for row in "${HBA_PROBES[@]}"; do
        IFS='|' read -r label uid cmd <<<"$row"
        printf '%s|%s\n' "$label" "$(hba_outcome "$1" "$uid" "$cmd")"
    done
}

# hba_all_refused <container>: every probe reported the explicit outcome "refused".
hba_all_refused() { [[ $(hba_report "$1" | grep -c '|refused$') == "${#HBA_PROBES[@]}" ]]; }

# wait_for_log <container> <from-line> <fixed string> <timeout-seconds>
# The log text goes into a variable first: "docker logs | tail | grep -q" under pipefail reports a failure (SIGPIPE, 141)
# whenever grep exits on its match while tail is still writing, so a line that WAS logged could be reported missing
# (it did, now and then, once the container log was large).
wait_for_log() {
    local i out
    for ((i = 0; i < $4 * 2; i++)); do
        out=$(docker logs "$1" 2>&1 | tail -n +"$(($2 + 1))")
        grep -qF -- "$3" <<<"$out" && return 0
        sleep 0.5
    done
    return 1
}

hba_reload() { dx "$1" s6-setuidgid postgres psql -h /run/postgresql -U postgres -Atc 'select pg_reload_conf()' >/dev/null && sleep 1; }

# ---------------------------------------------------------------------------
# Exec tracing. A test-only directory of PATH shims is bind-mounted read-only and put first on PATH
# (`docker run -e PATH=...`). Every shim appends its full argv to /dev/shm/argv-trace.log and then execs
# the real binary (same PID, same signals), so each process is recorded deterministically however
# short-lived it is (sampling /proc cannot promise that). The log is compared against the secrets inside
# the container only. The shims stay on PATH for the child of a wrapper too: `s6-setuidgid postgres psql`
# yields one record for the wrapper (whose argv carries the whole command line) and one for psql.
#
# LIMIT: s6-overlay's /init puts /command in front of PATH, so inside the s6 services and cont-init
# `s6-setuidgid` resolves to /command/s6-setuidgid and the wrapper itself is NOT recorded there (it is in
# `docker exec` with the shim PATH, which is what trace_control uses). Its CHILDREN are recorded, because
# they are resolved through the shim directory. So `s6-setuidgid postgres psql -v p=SECRET` is caught
# (the child psql's argv) but `s6-setuidgid postgres /usr/bin/psql -v p=SECRET` (absolute path, no shim)
# shows up only as the MISSING psql record that the service-specific checks require, plus the static
# check. Recording the wrapper would need the shim bind-mounted over the s6 binary itself.
#
# The suite's own `docker exec` calls run with the image PATH (see dx) and so leave no record; only the
# sentinel control processes (trace_control) go through the shims on purpose.
#
# Shimmed: everything that can be handed a connection string, a password, a key or a token as an argument,
# or that runs such a command on someone's behalf:
#   psql pg_isready initdb pg_ctl postgres garage curl jq node s6-setuidgid   (the services and their clients)
#   awk sed grep cat                                                          (text tools that read secrets)
#   cmp mktemp head od tr install                                             (touch the secret files and the generator)
# Deliberately NOT shimmed, because no argument of theirs is ever anything but a path, a mode, a count or a
# duration chosen by the scripts, never data derived from a secret: mv rm rmdir touch chmod chown find ls
# sync sleep kill wait. Interpreters (bash, sh) and shell builtins (printf, echo, test, kill, wait) cannot be
# intercepted through PATH; the static check below looks at those lines instead.
# ---------------------------------------------------------------------------
TRACE_LOG=/dev/shm/argv-trace.log
TRACED_BINARIES=(psql pg_isready initdb pg_ctl postgres garage curl jq node s6-setuidgid awk sed grep cat cmp mktemp head od tr install)
# sentinel records per trace_control: `psql -V` (1) + `s6-setuidgid postgres psql -V` (wrapper + psql = 2)
# + `s6-setuidgid garage garage --version` (wrapper + garage = 2)
CONTROL_RECORDS=5

make_trace_shims() { # <dir>
    local bin
    mkdir -p "$1"
    cat >"$1/trace-shim" <<'SHIM'
#!/bin/sh
# test-only: record argv (fields separated by \037), then run the real binary
name=${0##*/}
us=$(printf '\037')
line=$name
for a in "$@"; do line=$line$us$a; done
( umask 0; printf '%s\n' "$line" >>/dev/shm/argv-trace.log )
# Find the real binary: the first match outside this directory. It is run by absolute path and with PATH
# untouched, so a wrapper such as s6-setuidgid still resolves ITS child through the shims.
real=
oldifs=$IFS
IFS=:
for d in $PATH; do
    if [ -n "$d" ] && [ "$d" != /nm-shims ] && [ -x "$d/$name" ] && [ ! -d "$d/$name" ]; then
        real=$d/$name
        break
    fi
done
IFS=$oldifs
[ -n "$real" ] || { echo "trace-shim: no real $name on PATH" >&2; exit 127; }
exec "$real" "$@"
SHIM
    chmod 0755 "$1/trace-shim"
    for bin in "${TRACED_BINARIES[@]}"; do ln -sf trace-shim "$1/$bin"; done
}

# run_traced <name> <dir> [docker run args...]: run_container with the shims first on PATH.
run_traced() {
    local name=$1 dir=$2
    shift 2
    run_container "$name" "$dir" -v "$WORK/shims-trace:/nm-shims:ro" -e "PATH=/nm-shims:$IMAGE_PATH" "$@"
}

# trace_lines <container>: number of lines in the trace log so far.
trace_lines() { dx "$1" sh -c "wc -l <$TRACE_LOG 2>/dev/null || echo 0"; }

# trace_check <container> <from-line> <sentinel>: runs inside the container and prints
#   binaries <names of traced binaries seen since from-line>
#   control <number of traced lines carrying the sentinel>
#   leaks <binary name>   (one line per leaking binary; the values themselves are never printed)
#   error <text>          (the check itself could not run)
trace_check() {
    dx -e SENT="$3" -e "RE=^($(IFS='|'; echo "${TRACED_BINARIES[*]}"))\$" "$1" bash -c '
        log=/dev/shm/argv-trace.log; from=$1; umask 077
        for f in pg_password s3_secret root_secret garage_rpc_secret garage_admin_token; do
            [ -s /data/secrets/$f ] || { echo "error secret $f is missing or empty"; exit 0; }   # an empty pattern would match everything
            cat /data/secrets/$f; echo
        done >/dev/shm/pat
        # the OIDC client key: the whole JSON line and its private member d on its own
        [ -s /data/secrets/oidc_client_key.json ] || { echo "error secret oidc_client_key.json is missing or empty"; exit 0; }
        cat /data/secrets/oidc_client_key.json >>/dev/shm/pat
        node -e "process.stdout.write(JSON.parse(require(\"fs\").readFileSync(\"/data/secrets/oidc_client_key.json\", \"utf8\")).d + \"\n\")" >>/dev/shm/pat
        tail -n +"$((from + 1))" "$log" >/dev/shm/seg
        # A record starts with a traced binary name; arguments that contain newlines (jq programs) continue it.
        re=$RE
        echo "binaries $(awk -F"$(printf "\037")" -v re="$re" "\$1 ~ re {print \$1}" /dev/shm/seg | sort -u | tr "\n" " ")"
        echo "control $(grep -c -F -e "$SENT" /dev/shm/seg)"
        grep -n -F -f /dev/shm/pat /dev/shm/seg | cut -d: -f1 >/dev/shm/hits
        awk -F"$(printf "\037")" -v re="$re" "NR == FNR {h[\$1] = 1; next} \$1 ~ re {rec = \$1} h[FNR] {print \"leaks \" rec}" /dev/shm/hits /dev/shm/seg | sort -u
        rm -f /dev/shm/pat /dev/shm/seg /dev/shm/hits' _ "$2"
}

# trace_count <container> <from-line> <sentinel> <ERE> [<exclude ERE>]: how many traced records since
# from-line match the pattern. Records are matched as one line with the fields joined by single spaces
# ("psql -h /run/... -v ON_ERROR_STOP=1 ..."), so a pattern can pin a binary AND its characteristic arguments.
# Sentinel records (the suite's own control processes) are excluded, so a call counted here was made by the
# product. The optional fifth argument drops matching records first: the image's own HEALTHCHECK runs `curl`
# inside the container with the container's PATH, so the shims trace the probe as well (every 30 s once the
# app is healthy); a probe that lands in a time window is not a call made by a service. See HEALTH_PROBE.
trace_count() {
    dx -e SENT="$3" -e PAT="$4" -e EXC="${5:-}" "$1" bash -c '
        tail -n +"$(($1 + 1))" /dev/shm/argv-trace.log | grep -vF -e "$SENT" | tr "\037" " " |
            { if [ -n "$EXC" ]; then grep -vE -e "$EXC"; else cat; fi; } | grep -Ec -e "$PAT"
        exit 0' _ "$2"
}

# The HEALTHCHECK of nightmail/Dockerfile as the trace records it (fields joined by spaces).
HEALTH_PROBE='^curl -fsS -o /dev/null http://127\.0\.0\.1:8787/health/ready$'

# The short-lived positive control: a sentinel carried in argv of a few-millisecond process through the
# same shim path the services use (including the uid switch). A tracer that misses short processes, or
# a wrapper that hides its child, makes the CONTROL_RECORDS count come out short. This is the only place
# that deliberately puts the shims on the PATH of a `docker exec`.
trace_control() { # <container> <sentinel>
    local d=(docker exec -e "PATH=/nm-shims:$IMAGE_PATH" "$1")
    "${d[@]}" psql -V "$2" >/dev/null
    "${d[@]}" s6-setuidgid postgres psql -V "$2" >/dev/null
    "${d[@]}" s6-setuidgid garage garage --version "$2" >/dev/null
}

# Static companion check on the shipped scripts: no secret-bearing variable inside the argument list of
# psql / pg_isready / garage / curl / s6-setuidgid / node (stdin redirections are fine). The trace is the real
# test; this catches it earlier. It matches variable NAMES on a single line only (DATABASE_URL, PGPASSWORD,
# nm_secret, pw/pass/password/secret/token/cfg/root/s3_key/rpc/admin, and `-v name=` psql variables), so a
# renamed variable or a value split over lines gets past it. It is a cheap backup, not a proof.
static_argv_check() {
    local f hits=0
    for f in "$ROOT"/nightmail/rootfs/etc/services.d/*/run "$ROOT"/nightmail/rootfs/etc/cont-init.d/* "$ROOT"/nightmail/rootfs/usr/lib/nightmail/*.sh "$ROOT"/nightmail/rootfs/usr/local/bin/*; do
        if grep -vE '^[[:space:]]*#' "$f" | grep -nE '\b(psql|psql_admin|nm_signin_psql|pg_isready|garage|garage_cli|curl|s6-setuidgid|node|nm_oidc_key)\b[^<|#]*(\$\{?(pw|pass|password|secret|token|cfg|root|s3_key|rpc|admin|client_key|opt|pub|DATABASE_URL|PGPASSWORD)\b|nm_secret|nm_oidc_key_json|DATABASE_URL|PGPASSWORD|[[:space:]]-v[[:space:]]+"?[a-z_]+=)'; then
            echo "      ^ in $f"
            hits=$((hits + 1))
        fi
    done
    (( hits == 0 ))
}

# ---------------------------------------------------------------------------

if [[ ${BUILD-} == 1 ]]; then
    section "build"
    docker buildx build --platform linux/amd64 --load -t "$IMAGE" "$ROOT/nightmail" >/dev/null 2>&1 || { fail "build"; exit 1; }
    pass "built $IMAGE"
fi
# Preflight. Nothing here may touch what it did not create, so the cleanup trap
# is installed only after these checks pass.
preflight_fail() { echo "$*"; if (( OWN_WORK )); then rmdir "$WORK" 2>/dev/null; fi; exit 2; }
docker image inspect "$IMAGE" >/dev/null 2>&1 || preflight_fail "image $IMAGE not found (BUILD=1 builds it)"
# The image's own PATH (without any shim directory); read after BUILD=1 so it describes the image under test.
IMAGE_PATH=$(docker image inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$IMAGE" | sed -n 's/^PATH=//p')
[[ -n $IMAGE_PATH ]] || preflight_fail "image $IMAGE has no PATH in its config"
for n in "${NAMES[@]}"; do
    if docker container inspect "$n" >/dev/null 2>&1; then preflight_fail "container $n already exists; remove it first"; fi
done
for n in "${DIRS[@]}"; do
    if [[ -d $WORK/$n && -n $(ls -A "$WORK/$n") ]]; then
        preflight_fail "$WORK/$n already exists and is not empty (a leftover KEEP=1 run?). A warm volume would turn the cold-start tests into restarts; remove it or pass another WORKDIR."
    fi
done
for port in "$APORT:NM_SMOKE_PORT_A" "$BPORT:NM_SMOKE_PORT_B"; do
    if (exec 3<>"/dev/tcp/127.0.0.1/${port%%:*}") 2>/dev/null; then
        preflight_fail "host port ${port%%:*} is already in use; set ${port##*:} to a free port"
    fi
done
trap cleanup EXIT

# ---------------------------------------------------------------------------
section "1. cold start (empty /data)"
A="$PFX-a"
write_options "$WORK/a" "$(default_options "http://127.0.0.1:$APORT")"
START=$(now)
run_container $A "$WORK/a" -p "127.0.0.1:$APORT:8787"
if COLD=$(wait_ready $APORT 180); then
    pass "cold start to /health/ready=200 in ${COLD}s (initdb + migrations + Garage bootstrap)"
    awk -v s="$COLD" 'BEGIN { exit !(s < 100) }' && pass "cold start under 100s" || fail "cold start is not under 100s"
else
    fail "never became ready within 180s"
    docker logs $A 2>&1 | tail -40
    exit 1
fi
info "start-to-ready wall clock measured from just before 'docker run': ${COLD}s (total $(since "$START")s)"

# ---------------------------------------------------------------------------
section "2. processes and users"
# The worker polls once a second for the API's ready marker, so give it a moment to exec the runner.
for _ in $(seq 1 20); do dx $A sh -c 'ps -o args | grep -q "[d]ist/runner.js"' && break; sleep 0.5; done
PS=$(dx $A sh -c 'for p in /proc/[0-9]*; do u=$(awk "/^Uid:/ {print \$2}" $p/status 2>/dev/null); c=$(tr "\0" " " <$p/cmdline 2>/dev/null); [ -n "$c" ] && echo "$u $c"; done')
NM_UID=$(dx $A id -u nightmail); PG_UID=$(dx $A id -u postgres); GA_UID=$(dx $A id -u garage)
info "uids: nightmail=$NM_UID postgres=$PG_UID garage=$GA_UID"
check "postgres main process runs as postgres" has "^$PG_UID postgres -D /data/postgres" "$PS"
check "garage runs as garage" has "^$GA_UID garage -c /data/garage/garage.toml server" "$PS"
check "API node runs as nightmail" has "^$NM_UID .*node /opt/nightmail/dist/server.js" "$PS"
check "worker node runs as nightmail" has "^$NM_UID .*node /opt/nightmail/dist/runner.js" "$PS"
# The postgres and garage service scripts stay as root-owned bash wrappers (`bash ./run <name>`):
# they only wait and forward the stop signal, so Postgres/Garage can outlive the API and worker.
info "root wrapper scripts: $(grep -E '^0 bash \./run ' <<<"$PS" | sed -E 's/^0 bash \.\/run //' | sort | tr '\n' ' ')"
ROOT_APP=$(grep -E '^0 ' <<<"$PS" | grep -vE '^0 (/package/|s6-|/init|ps |sh |awk |tr |bash \./run )' | grep -E 'node|postgres|garage|psql' || true)
check "no node/postgres/garage process runs as root" test -z "$ROOT_APP"
dx $A ps -o user,pid,args | cut -c1-110 | grep -E 'USER|node|garage|postgres -D|s6-svscan' | sed 's/^/      /'

# ---------------------------------------------------------------------------
section "3. migrations"
PSQL=(s6-setuidgid postgres psql -h /run/postgresql -d nightmail -Atc)
info "migration bookkeeping tables: $(dx $A "${PSQL[@]}" "select string_agg(tablename, ',') from pg_tables where tablename like '%migrations'")"
APPLIED=$(dx $A "${PSQL[@]}" 'select count(*) from nightmail_migrations')
FILES=$(dx $A sh -c 'ls /opt/nightmail/migrations/*.sql | wc -l')
info "nightmail_migrations rows=$APPLIED, migration files=$FILES"
check "applied migrations == $EXPECTED_MIGRATIONS" test "$APPLIED" = "$EXPECTED_MIGRATIONS"
check "applied migrations == files shipped" test "$APPLIED" = "$FILES"
check "pg_trgm installed" test "$(dx $A "${PSQL[@]}" "select count(*) from pg_extension where extname='pg_trgm'")" = 1
check "app role is not a superuser" test "$(dx $A "${PSQL[@]}" "select rolsuper from pg_roles where rolname='nightmail'")" = f

# ---------------------------------------------------------------------------
section "4. Garage vs the AWS SDK (image's own @aws-sdk/client-s3)"
docker cp "$HERE/s3-smoke.mjs" $A:/tmp/s3-smoke.mjs
DX_ENV=()
S3OUT=$(run_in_app_env $A /tmp/s3-smoke.mjs 2>&1); S3RC=$?
sed 's/^/      /' <<<"$S3OUT"
if (( S3RC == 0 )); then
    pass "SDK defaults (no checksum variables) work against Garage: Put, IfNoneMatch, Get, List, Delete"
else
    fail "SDK defaults fail; retrying with WHEN_REQUIRED checksum variables"
    DX_ENV=(-e AWS_REQUEST_CHECKSUM_CALCULATION=WHEN_REQUIRED -e AWS_RESPONSE_CHECKSUM_VALIDATION=WHEN_REQUIRED)
    S3OUT=$(run_in_app_env $A /tmp/s3-smoke.mjs 2>&1); S3RC=$?
    sed 's/^/      /' <<<"$S3OUT"
    check "WHEN_REQUIRED variant works" test "$S3RC" = 0
    DX_ENV=()
fi

# ---------------------------------------------------------------------------
section "5. network exposure (probe from a second container)"
IP=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $A)
info "probing container IP $IP"
PROBE='const net=require("net");const [h,...ports]=process.argv.slice(1);
Promise.all(ports.map(p=>new Promise(r=>{const s=net.connect({host:h,port:+p,timeout:2000});
s.on("connect",()=>{s.destroy();r(p+" open")});s.on("timeout",()=>{s.destroy();r(p+" timeout")});
s.on("error",e=>r(p+" "+e.code))}))).then(x=>console.log(x.join("\n")))'
PROBE_OUT=$(docker run --rm --name "$PFX-probe" --entrypoint node "$IMAGE" -e "$PROBE" "$IP" 8787 5432 3900 3901 3903)
sed 's/^/      /' <<<"$PROBE_OUT"
check "8787 reachable from another container" has '^8787 open' "$PROBE_OUT"
for p in 5432 3900 3901 3903; do
    check "$p NOT reachable from another container" has "^$p \(ECONNREFUSED\|timeout\)" "$PROBE_OUT"
done
LISTEN=$(dx $A sh -c 'netstat -ltn' 2>&1)
info "listeners: $(awk '/^tcp/ {print $4}' <<<"$LISTEN" | sort | tr '\n' ' ')"
check "nothing listens on a non-loopback address except 8787" test -z "$(awk '/^tcp/ && $4 !~ /^127\.0\.0\.1:/ && $4 !~ /:8787$/' <<<"$LISTEN")"

# ---------------------------------------------------------------------------
section "10. API smoke"
check "GET /health = 200" test "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$APORT/health")" = 200
check "GET /health/ready = 200" test "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$APORT/health/ready")" = 200
ROOT_PAGE=$(curl -s "http://127.0.0.1:$APORT/")
check "GET / serves the dashboard HTML" has '<div id="root"\|<script' "$ROOT_PAGE"
SIGNIN=$(curl -s -w '\n%{http_code}' -X POST -H "Origin: http://127.0.0.1:$APORT" -H 'Content-Type: application/json' -d "{\"callbackURL\":\"http://127.0.0.1:$APORT/\"}" "http://127.0.0.1:$APORT/api/auth/sign-in/account")
info "POST /api/auth/sign-in/account -> $(tr '\n' ' ' <<<"$SIGNIN" | cut -c1-200)"
check "sign-in start without client config = 503 AUTH_NOT_CONFIGURED" has 'AUTH_NOT_CONFIGURED' "$SIGNIN"
check "sign-in start HTTP status is 503" test "$(tail -1 <<<"$SIGNIN")" = 503

# ---------------------------------------------------------------------------
section "11. worker log health (last 50 lines)"
TAIL=$(docker logs --tail 50 $A 2>&1)
# HYGIENE_SOURCE_FAILED is the expected hourly list fetch on a machine without internet.
check "no *_FAILED in the last 50 log lines (HYGIENE_SOURCE_FAILED tolerated)" test -z "$(grep '_FAILED' <<<"$TAIL" | grep -v HYGIENE_SOURCE_FAILED)"
check "runner is draining jobs" has 'JOB_DRAIN\|RUNNER_READY' "$(docker logs $A 2>&1)"

# ---------------------------------------------------------------------------
section "8. secrets hygiene"
# The JSON key file ends with a newline: blank lines are dropped, because an empty -F pattern matches every line.
dx $A bash -c 'umask 077; for f in /data/secrets/*; do cat "$f"; echo; done | grep -v "^\$" > /dev/shm/pat'
SECRET_FILES=$(dx $A sh -c 'ls /data/secrets | wc -l')
info "secret files: $SECRET_FILES; modes: $(dx $A sh -c 'stat -c "%a" /data/secrets /data/secrets/* | sort | uniq -c | tr "\n" ";"')"
check "7 secret files (6 secrets + the OIDC client key), dir 700, files 600" test "$SECRET_FILES" = 7 -a "$(dx $A sh -c 'stat -c %a /data/secrets; stat -c %a /data/secrets/* | sort -u')" = $'700\n600'
LOGHITS=$(docker logs $A 2>&1 | dx -i $A grep -c -F -f /dev/shm/pat -)
INSPECTHITS=$(docker inspect $A | dx -i $A grep -c -F -f /dev/shm/pat -)
check "no secret value in docker logs (hits=$LOGHITS)" test "$LOGHITS" = 0
check "no secret value in docker inspect (hits=$INSPECTHITS)" test "$INSPECTHITS" = 0
FSHITS=$(dx $A sh -c 'find / -xdev \( -path /proc -o -path /sys -o -path /dev -o -path /data \) -prune -o -type f ! -path /dev/shm/pat -print0 | xargs -0 grep -lF -f /dev/shm/pat 2>/dev/null')
check "no secret value in any file outside /data (hits: ${FSHITS:-none})" test -z "$FSHITS"
DATAHITS=$(dx $A sh -c 'find /data -type f -print0 | xargs -0 grep -lF -f /dev/shm/pat 2>/dev/null' | sed "s|^/data/||" | sort)
info "files under /data containing a secret value: $(tr '\n' ' ' <<<"$DATAHITS")"
UNEXPECTED=$(grep -vE '^(secrets/|garage/garage\.toml$|garage/meta/|postgres/)' <<<"$DATAHITS" || true)
check "under /data only secrets/, garage.toml, garage/meta (Garage stores its own key) and postgres/" test -z "$UNEXPECTED"
dx $A rm -f /dev/shm/pat

# ---------------------------------------------------------------------------
section "3b. pg_hba: only the two intended rules"
check "pg_hba: app role + right password over TCP works" test "$(dx $A sh -c 'PGPASSWORD=$(cat /data/secrets/pg_password) psql -h 127.0.0.1 -U nightmail -d nightmail -Atc "select current_user"')" = nightmail
check "pg_hba: postgres OS user over the unix socket works (peer)" test "$(dx $A "${PSQL[@]}" 'select current_user')" = postgres
while IFS='|' read -r label outcome; do
    check "pg_hba: $label -> $outcome (want refused)" test "$outcome" = refused
done < <(hba_report $A)
check "pg_hba.conf holds exactly the two intended rules" test "$(dx $A sh -c "grep -cvE '^[[:space:]]*(#|\$)' /data/postgres/pg_hba.conf")" = 2

# ---------------------------------------------------------------------------
section "8b. static: no secret-bearing variable in the argument list of psql / pg_isready / garage / curl / s6-setuidgid / node (names, single lines; a backup, not a proof)"
check "shipped scripts keep secrets out of command arguments (the exec trace in section 13 is the real test)" static_argv_check

# ---------------------------------------------------------------------------
section "6/7. persistence, graceful stop, restart"
dx $A "${PSQL[@]}" 'create table smoke_marker(v text); insert into smoke_marker values ($$survives-restart$$)' >/dev/null
DX_ENV=()
run_in_app_env $A /tmp/s3-smoke.mjs put-marker >/dev/null 2>&1
SUMS_BEFORE=$(dx $A sh -c 'cd /data/secrets && sha256sum *')
KEY_SUM_BEFORE=$(dx $A sha256sum /data/secrets/oidc_client_key.json)
check "marker row and S3 object created" test "$(dx $A "${PSQL[@]}" 'select count(*) from smoke_marker')" = 1

T0=$(now)
docker stop -t 60 $A >/dev/null
STOP_S=$(since "$T0")
EXIT_CODE=$(docker inspect -f '{{.State.ExitCode}}' $A)
info "docker stop -t 60 took ${STOP_S}s, exit code $EXIT_CODE"
check "stop well under the 60s config timeout (${STOP_S}s)" awk -v s="$STOP_S" 'BEGIN { exit !(s < 30) }'
check "stop exit code is 0 (or 143)" test "$EXIT_CODE" = 0 -o "$EXIT_CODE" = 143
LOGS_AFTER_STOP=$(docker logs $A 2>&1)
check "Postgres logged 'received fast shutdown request'" has 'received fast shutdown request' "$LOGS_AFTER_STOP"
check "normal stop: no database client was still running when Postgres was signalled (no 'still running after')" test -z "$(grep 'still running after' <<<"$LOGS_AFTER_STOP")"
check "API, worker and sign-in watcher went away before Postgres (no client was cut off)" test -z "$(grep -E 'terminating connection due to administrator command|POSTGRES_POOL_ERROR' <<<"$LOGS_AFTER_STOP")"
check "Postgres logged a clean 'database system is shut down'" has 'database system is shut down' "$LOGS_AFTER_STOP"

LINES_BEFORE=$(docker logs $A 2>&1 | wc -l)
T0=$(now)
docker start $A >/dev/null
if RESTART=$(wait_ready $APORT 120); then
    pass "restart (stop->start) ready in ${RESTART}s"
else
    fail "did not become ready after restart"
fi
NEW_LOGS=$(docker logs $A 2>&1 | tail -n +"$((LINES_BEFORE + 1))")
check "no crash recovery after the graceful stop" test -z "$(grep -E 'not properly shut down|automatic recovery|crash' <<<"$NEW_LOGS")"
check "OIDC client key file byte-identical after restart" test "$(dx $A sha256sum /data/secrets/oidc_client_key.json)" = "$KEY_SUM_BEFORE"
check "secrets byte-identical after restart" test "$(dx $A sh -c 'cd /data/secrets && sha256sum *')" = "$SUMS_BEFORE"
check "DB marker row survived" test "$(dx $A "${PSQL[@]}" 'select v from smoke_marker')" = survives-restart
docker cp "$HERE/s3-smoke.mjs" $A:/tmp/s3-smoke.mjs
check "S3 marker object survived" run_in_app_env $A /tmp/s3-smoke.mjs check-marker
for redo in 'assigning the Garage layout' 'creating bucket' 'importing the S3 access key' 'granting the S3 key' 'initialising a new PostgreSQL'; do
    check "restart did not redo: $redo" test -z "$(grep -F "$redo" <<<"$NEW_LOGS")"
done
check "no migration was re-applied" test -z "$(grep -c MIGRATION_APPLIED <<<"$NEW_LOGS" | grep -v '^0$')"
check "no [nightmail] ERROR after restart" test -z "$(grep 'ERROR' <<<"$NEW_LOGS")"
T0=$(now)
docker restart -t 60 $A >/dev/null
if RESTART2=$(wait_ready $APORT 120); then
    info "docker restart (stop + start) to ready: $(since "$T0")s total"
    pass "docker restart returns to ready"
else
    fail "not ready after docker restart"
fi

# ---------------------------------------------------------------------------
section "9. option edge cases"

# (a)(c)(d)(e)(f): empty public_url, client id with no key option (the generated key is used), subjects, typed AWS keys with live SES off
B="$PFX-b"
write_options "$WORK/b" '{"public_url":"","account_issuer":"https://account.anoma.ly","account_client_id":"fake-client-id","account_client_private_key":"","account_required_acr":"","allowed_subjects":["a","b"],"enable_live_ses":false,"default_ses_region":"us-east-1","aws_access_key_id":"AKIAFAKEFAKEFAKE0000","aws_secret_access_key":"fakefakefakefakefakefakefakefakefakefake"}'
run_container $B "$WORK/b" -p "127.0.0.1:$BPORT:8787"
if BREADY=$(wait_ready $BPORT 120); then pass "(a) empty public_url: container starts and is healthy (${BREADY}s)"; else fail "(a) empty public_url: not healthy"; fi
check "(a) WARNING about public_url logged" has 'WARNING: public_url is not set' "$(docker logs $B 2>&1)"
check "API process env is readable (sanity for the checks below)" env_sanity $B
BNAMES=$(env_names $B)
# Phase 3 changed this case: with a client id and an empty key option the app's own generated key is used,
# so both variables are exported (before, "client id without key" exported neither).
check "(c) client id set + generated key: ACCOUNT_CLIENT_ID and ACCOUNT_CLIENT_PRIVATE_KEY both exported" test "$(grep -cE '^ACCOUNT_CLIENT_(ID|PRIVATE_KEY)$' <<<"$BNAMES")" = 2
check "(c) ACCOUNT_CLIENT_ID is the configured id" test "$(env_value $B ACCOUNT_CLIENT_ID)" = fake-client-id
check "(c) ACCOUNT_CLIENT_PRIVATE_KEY equals the generated key file's JSON (sha256 of the one-line value)" test "$(dx -u "$APP_UID" $B sh -c "tr '\0' '\n' </proc/$(api_pid $B)/environ | sed -n 's/^ACCOUNT_CLIENT_PRIVATE_KEY=//p' | tr -d '\n' | sha256sum | cut -d' ' -f1")" = "$(dx $B sh -c "tr -d '\n' </data/secrets/oidc_client_key.json | sha256sum | cut -d' ' -f1")"
BLOGS=$(docker logs $B 2>&1)
check "(c) the log says the client is configured, with the default ID token algorithm (the option is absent from options.json): issuer, client_id and id_token_alg=ES256" test -n "$(grep -F 'sign-in client configured: issuer=https://account.anoma.ly client_id=fake-client-id id_token_alg=ES256' <<<"$BLOGS")"
check "(c) option account_id_token_alg absent + client id set: ACCOUNT_ID_TOKEN_ALG is exported once, with the value ES256 exactly" test "$(grep -cx ACCOUNT_ID_TOKEN_ALG <<<"$BNAMES")" = 1 -a "$(env_value $B ACCOUNT_ID_TOKEN_ALG)" = ES256
# A key generated while a client id is set (file lost, or first start with the id already typed in): the Home Assistant user can
# only see the new public key in this log, so the block is printed once, after a WARNING that says the issuer holds the old key.
check "(c) key generated + client id set: ONE WARNING 'a NEW sign-in key was generated; the client fake-client-id registered with your issuer still holds the OLD public key' with the ways out" test "$(grep -c 'WARNING: a NEW sign-in key was generated; the client fake-client-id registered with your issuer still holds the OLD public key. Register this new public key with it, or restore the old key (backup of /data/secrets, or paste it into the option account_client_private_key)\.' <<<"$BLOGS")" = 1
check "(c) ... and exactly ONE registration block, printed AFTER that WARNING, with the callback URL and a public key" test "$(grep -c 'SIGN-IN SETUP: register this client' <<<"$BLOGS")" = 1 -a "$(grep -n 'WARNING: a NEW sign-in key was generated' <<<"$BLOGS" | cut -d: -f1)" -lt "$(grep -n 'SIGN-IN SETUP: register this client' <<<"$BLOGS" | cut -d: -f1)" -a "$(grep -c 'Public key (JWK), one line:' <<<"$BLOGS")" = 1 -a "$(grep -c 'Redirect URL ........ http://127.0.0.1:8787/api/auth/callback/account' <<<"$BLOGS")" = 1
info "(d) AUTH_ALLOWED_SUBJECTS=$(env_value $B AUTH_ALLOWED_SUBJECTS)"
check "(d) allowed_subjects mapped to a,b" test "$(env_value $B AUTH_ALLOWED_SUBJECTS)" = a,b
check "(e) no AWS_ACCESS_KEY_ID/AWS_SECRET_ACCESS_KEY with live SES off" test -z "$(grep -E '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)$' <<<"$BNAMES")"
check "(e) ENABLE_LIVE_SES=false" test "$(env_value $B ENABLE_LIVE_SES)" = false
check "ACCOUNT_REQUIRED_ACR not exported when empty" test -z "$(grep -x ACCOUNT_REQUIRED_ACR <<<"$BNAMES")"
BPID=$(api_pid $B)
EMPTY=$(dx -u "$APP_UID" $B sh -c "tr '\0' '\n' </proc/$BPID/environ | grep -E '^[A-Z0-9_]+=\$' | cut -d= -f1")
check "(f) no empty variable at all in the API env (found: ${EMPTY:-none})" test -z "$EMPTY"
check "S3_REGION and DEFAULT_SES_REGION are non-empty" test -n "$(env_value $B S3_REGION)$(env_value $B DEFAULT_SES_REGION)" -a -n "$(env_value $B S3_REGION)" -a -n "$(env_value $B DEFAULT_SES_REGION)"
check "PUBLIC_URL fell back to http://127.0.0.1:8787" test "$(env_value $B PUBLIC_URL)" = http://127.0.0.1:8787
info "API env names (b): $(tr '\n' ' ' <<<"$BNAMES")"
# pg_hba self-test on a scratch container: after each loosening of pg_hba.conf EXACTLY the expected probes
# must report "connected" and every other probe an explicit "refused" (a probe that can never connect, or
# that errors, cannot hide). Then the next init must heal the file back to the two intended rules.
HBA=/data/postgres/pg_hba.conf
MUTATIONS=('host all all 127.0.0.1/32 trust' 'local all all trust')
EXPECTED=(
    "$(printf '%s\n' 'postgres role, TCP, no password' 'postgres role, TCP, with a password' 'nightmail role, TCP, right password, database postgres' 'nightmail role, TCP, right password, database template1' | sort)"
    "$(printf '%s\n' 'unix socket, OS user nightmail, role nightmail' 'unix socket, OS user garage, role nightmail' | sort)"
)
for i in "${!MUTATIONS[@]}"; do
    mutation=${MUTATIONS[$i]}
    dx $B sh -c "echo '$mutation' >>$HBA"
    hba_reload $B
    REPORT=$(hba_report $B)
    CONNECTED=$(awk -F'|' '$2 == "connected" {print $1}' <<<"$REPORT" | sort)
    info "pg_hba mutation '$mutation' let these probes connect: $(tr '\n' ';' <<<"$CONNECTED")"
    check "mutation '$mutation': exactly the expected probes connect" test "$CONNECTED" = "${EXPECTED[$i]}"
    check "mutation '$mutation': every other probe reports an explicit refusal (none errored)" test -z "$(awk -F'|' '$2 != "connected" && $2 != "refused"' <<<"$REPORT")" -a "$(wc -l <<<"$REPORT")" = "${#HBA_PROBES[@]}"
    dx $B /etc/cont-init.d/10-nightmail-init.sh >/dev/null
    hba_reload $B
    check "init healed pg_hba.conf back to the two intended rules" test "$(dx $B sh -c "grep -cvE '^[[:space:]]*(#|\$)' $HBA")" = 2
    check "all ${#HBA_PROBES[@]} pg_hba probes report refused again after the heal" hba_all_refused $B
done
# the second start of the same data (the key exists now): client id set -> no block, no warning, as before
BINIT=$(dx $B /etc/cont-init.d/10-nightmail-init.sh 2>&1)
check "(c) a later start with the key in place and a client id set: 'client configured', but NO registration block and NO new-key WARNING" test -n "$(grep -F 'sign-in client configured: issuer=https://account.anoma.ly client_id=fake-client-id' <<<"$BINIT")" -a -z "$(grep -e 'SIGN-IN SETUP' -e 'NEW sign-in key' <<<"$BINIT")"
docker rm -f $B >/dev/null

# (b) invalid public_url
C="$PFX-c"
write_options "$WORK/c" "$(default_options http://192.168.1.5:8787)"
run_container $C "$WORK/c"
CCODE=$(timeout 90 docker wait $C 2>/dev/null)
CLOGS=$(docker logs $C 2>&1)
info "(b) container exit code: ${CCODE:-still running}"
check "(b) container stopped on invalid public_url" test -n "$CCODE" -a "${CCODE:-0}" != 0
check "(b) clear error logged" has "ERROR: public_url 'http://192.168.1.5:8787' is invalid" "$CLOGS"
check "(b) nothing else started (no Postgres log)" test -z "$(grep 'starting PostgreSQL' <<<"$CLOGS")"
grep -F 'public_url' <<<"$CLOGS" | cut -c1-240 | sed 's/^/      /'
docker rm -f $C >/dev/null

# (g)(h)(i): values that would otherwise fail late or be silently misread must halt init.
expect_init_halt() { # <label> <options json> <message regex>
    local code logs
    write_options "$WORK/c" "$2"
    run_container $C "$WORK/c"
    code=$(timeout 90 docker wait $C 2>/dev/null)
    logs=$(docker logs $C 2>&1)
    check "$1: container halts (exit ${code:-none})" test -n "$code" -a "${code:-0}" != 0
    check "$1: clear error" has "$3" "$logs"
    check "$1: nothing else started" test -z "$(grep 'starting PostgreSQL' <<<"$logs")"
    docker rm -f $C >/dev/null
    in_data c 'rm -rf /d/* /d/.[!.]*'
}
expect_init_halt "(g) public_url port 99999" "$(default_options https://a.example:99999)" 'invalid port'
expect_init_halt "(g) public_url port 0" "$(default_options https://a.example:0)" 'invalid port'
expect_init_halt "(h) allowed_subjects item with a comma" "$(default_options https://a.example | jq -c '.allowed_subjects=["ok","a,b"]')" 'item 2 contains a comma'
expect_init_halt "(i) allowed_subjects empty item" "$(default_options https://a.example | jq -c '.allowed_subjects=["ok","   "]')" 'item 2 is empty'
# (j) a supplied key that the app could not use must halt init with a clear reason and without echoing any of it.
# Each bad key carries a unique marker in an extra member (or in the text itself); the logs must not contain it.
GOODKEY=$(docker run --rm --entrypoint node "$IMAGE" /usr/lib/nightmail/oidc-key.mjs generate)
KMARK=NMTESTMARKER7f3a91
expect_key_halt() { # <label> <key text> <reason fixed string>
    local code logs
    write_options "$WORK/c" "$(default_options https://a.example | jq -c --arg k "$2" '.account_client_private_key=$k | .account_client_id="fake-client"')"
    run_container $C "$WORK/c"
    code=$(timeout 90 docker wait $C 2>/dev/null)
    logs=$(docker logs $C 2>&1)
    check "$1: container halts (exit ${code:-none})" test -n "$code" -a "${code:-0}" != 0
    check "$1: clear error naming the option and the reason" test -n "$(grep -F 'the option account_client_private_key is not usable' <<<"$logs" | grep -F -- "$3")"
    check "$1: the error says how to fix it (P-256 JWK members; clear the option)" has 'clear it to use the key the app generated' "$logs"
    check "$1: nothing of the value is echoed (marker, d, x, y absent from the logs)" test -z "$(grep -F -e "$KMARK" -e "$(jq -r .d <<<"$GOODKEY")" -e "$(jq -r .x <<<"$GOODKEY")" <<<"$logs")"
    check "$1: nothing else started" test -z "$(grep 'starting PostgreSQL' <<<"$logs")"
    docker rm -f $C >/dev/null
    in_data c 'rm -rf /d/* /d/.[!.]*'
}
expect_key_halt "(j1) kty RSA" "$(jq -c --arg m "$KMARK" '.kty="RSA" | .note=$m' <<<"$GOODKEY")" '"kty" must be "EC"'
expect_key_halt "(j2) no kid" "$(jq -c --arg m "$KMARK" 'del(.kid) | .note=$m' <<<"$GOODKEY")" '"kid" is missing or empty'
expect_key_halt "(j3) no d (public key only)" "$(jq -c --arg m "$KMARK" 'del(.d) | .note=$m' <<<"$GOODKEY")" '"d" is missing'
expect_key_halt "(j4) not JSON" "this is not json $KMARK $(jq -r .d <<<"$GOODKEY")" 'it is not valid JSON'
expect_key_halt "(j5) curve P-384" "$(jq -c --arg m "$KMARK" '.crv="P-384" | .note=$m' <<<"$GOODKEY")" '"crv" must be "P-256"'
expect_key_halt "(j6) x is not a point on the curve" "$(jq -c --arg m "$KMARK" '.x="AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" | .note=$m' <<<"$GOODKEY")" 'cannot import it as a P-256 signing key'
expect_key_halt "(j7) a JSON array" "[\"$KMARK\"]" 'it is not a JSON object'
# (k) a STORED key file that is empty or broken: init halts before anything else is created, names the file and the
# restore-or-delete choice, never echoes any byte of it, and never touches, replaces or regenerates it (the issuer holds
# its public half) - with a client id set and without one.
expect_keyfile_halt() { # <label> <empty|corrupt> <client id or empty>
    local code logs before want
    write_options "$WORK/c" "$(default_options https://a.example | jq -c --arg id "$3" '.account_client_id=$id')"
    if [[ $2 == empty ]]; then
        in_data c 'mkdir -p /d/secrets && chmod 700 /d/secrets && : >/d/secrets/oidc_client_key.json && chmod 600 /d/secrets/oidc_client_key.json'
        want='the file is empty'
    else
        in_data c "mkdir -p /d/secrets && chmod 700 /d/secrets && printf '%s' '{garbage $KMARK' >/d/secrets/oidc_client_key.json && chmod 600 /d/secrets/oidc_client_key.json"
        want='it is not valid JSON'
    fi
    before=$(in_data c 'sha256sum /d/secrets/oidc_client_key.json; stat -c %s /d/secrets/oidc_client_key.json')
    run_container $C "$WORK/c"
    code=$(timeout 90 docker wait $C 2>/dev/null)
    logs=$(docker logs $C 2>&1)
    check "$1: container halts (exit ${code:-none})" test -n "$code" -a "${code:-0}" != 0
    check "$1: the error names the file and the reason ($want) and says how to fix it from the Home Assistant UI" test -n "$(grep -F 'the stored sign-in key /data/secrets/oidc_client_key.json is not a valid P-256 private JWK' <<<"$logs" | grep -F "($want)" | grep -F 'To fix it from the Home Assistant UI')"
    check "$1: the choices that work from the UI: paste the previous key into the option account_client_private_key (the option wins), or restore a Home Assistant backup; deleting needs the app data folder (SSH add-on) and makes a NEW key to register; file not touched" test -n "$(grep -F 'paste the previous key into the app option account_client_private_key (the option wins, and this file then only causes a warning), or restore a Home Assistant backup of this app. Deleting the file needs access to the app data folder (for example with the SSH add-on) and generates a NEW key, which you must then register with your issuer. The file was not touched.' <<<"$logs")"
    check "$1: the secrets directory holds ONLY the key file (init halted before it created any other secret: no root_secret, pg_password, garage or S3 secret; found: $(in_data c 'ls -A /d/secrets' | tr '\n' ' '))" test "$(in_data c 'ls -A /d/secrets')" = oidc_client_key.json
    check "$1: no byte of the file is echoed (marker absent from the logs)" test -z "$(grep -F "$KMARK" <<<"$logs")"
    check "$1: the file is byte-identical afterwards (sha256 and size): not touched, not regenerated" test "$(in_data c 'sha256sum /d/secrets/oidc_client_key.json; stat -c %s /d/secrets/oidc_client_key.json')" = "$before"
    check "$1: nothing else started or was created (no Postgres, API or worker; no /data/postgres, no garage.toml)" test -z "$(grep -E 'starting PostgreSQL|api: starting|worker: starting' <<<"$logs")" -a "$(in_data c 'ls -d /d/postgres /d/garage/garage.toml 2>/dev/null | wc -l')" = 0
    docker rm -f $C >/dev/null
    in_data c 'rm -rf /d/* /d/.[!.]*'
}
expect_keyfile_halt "(k1) corrupt key file, client id set" corrupt fake-client
expect_keyfile_halt "(k2) corrupt key file, client id empty" corrupt ""
expect_keyfile_halt "(k3) EMPTY key file, client id set" empty fake-client
expect_keyfile_halt "(k4) EMPTY key file, client id empty" empty ""
# (k5) the option key wins over a broken stored file: the app starts, with a warning, and the file stays as it is
write_options "$WORK/c" "$(default_options https://a.example | jq -c --arg k "$GOODKEY" '.account_client_private_key=$k | .account_client_id="fake-client"')"
in_data c "mkdir -p /d/secrets && chmod 700 /d/secrets && printf '%s' '{garbage $KMARK' >/d/secrets/oidc_client_key.json && chmod 600 /d/secrets/oidc_client_key.json"
KSUM=$(in_data c 'sha256sum /d/secrets/oidc_client_key.json')
run_container $C "$WORK/c"
check "(k5) option key valid + stored file broken: the app starts" ready_inside $C 120
K5LOGS=$(docker logs $C 2>&1)
check "(k5) a WARNING names the broken file and says the option wins" test -n "$(grep -F 'WARNING: the stored sign-in key /data/secrets/oidc_client_key.json is not a valid P-256 private JWK' <<<"$K5LOGS" | grep -F 'option account_client_private_key is set and wins')"
check "(k5) the API uses the option key (sha256 of its env value = the option) and the file is untouched" test "$(dx -u "$APP_UID" $C sh -c "tr '\0' '\n' </proc/$(api_pid $C)/environ | sed -n 's/^ACCOUNT_CLIENT_PRIVATE_KEY=//p' | tr -d '\n' | sha256sum | cut -d' ' -f1")" = "$(printf '%s' "$GOODKEY" | sha256sum | cut -d' ' -f1)" -a "$(in_data c 'sha256sum /d/secrets/oidc_client_key.json')" = "$KSUM"
check "(k5) no byte of the broken file or of the option key reached the logs" test -z "$(grep -F -e "$KMARK" -e "$(jq -r .d <<<"$GOODKEY")" <<<"$K5LOGS")"
docker rm -f $C >/dev/null
in_data c 'rm -rf /d/* /d/.[!.]*'
check "(g) port 65535 is still accepted" docker run --rm --entrypoint bash "$IMAGE" -c 'source /usr/lib/nightmail/lib.sh; echo "{\"public_url\":\"https://a.example:65535\"}" >/tmp/o.json; NM_OPTIONS=/tmp/o.json; nm_resolve_public_url'

# live SES env mapping: no network, fake keys, fake client key (JSON string, verbatim)
E="$PFX-e"
# A throwaway key generated here (the app now checks that a supplied key imports as P-256); the value stays in this
# shell and the option file, and is never printed. Mixed-in quotes/backslashes come from the kid, to test verbatim pass-through.
KEYJSON=$(docker run --rm --entrypoint node "$IMAGE" /usr/lib/nightmail/oidc-key.mjs generate | jq -c '.kid = "fake \"kid\" \\ 1"')
KEYSHA=$(printf '%s' "$KEYJSON" | sha256sum | cut -d' ' -f1)
write_options "$WORK/e" "$(jq -nc --arg k "$KEYJSON" '{public_url:"https://example.test/",account_issuer:"https://account.anoma.ly",account_client_id:"fake-client",account_client_private_key:$k,account_required_acr:"google",account_id_token_alg:"RS256",allowed_subjects:["s1"],enable_live_ses:true,default_ses_region:"eu-west-1",aws_access_key_id:"AKIAFAKEFAKEFAKE0000",aws_secret_access_key:"fakefakefakefakefakefakefakefakefakefake"}')"
run_container $E "$WORK/e" --network none
for _ in $(seq 1 120); do
    [[ $(dx $E curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8787/health/ready 2>/dev/null) == 200 ]] && break
    sleep 1
done
ELOGS=$(docker logs $E 2>&1)
check "live SES (no network): WARNING logged" has 'WARNING: enable_live_ses is ON' "$ELOGS"
check "option key + client id on a fresh data dir: no registration block and no new-key WARNING (the option wins; the file the app also made is not used)" test -z "$(grep -e 'SIGN-IN SETUP' -e 'NEW sign-in key' <<<"$ELOGS")"
check "API process env is readable (sanity)" env_sanity $E
ENAMES=$(env_names $E)
check "live SES: ENABLE_LIVE_SES=true" test "$(env_value $E ENABLE_LIVE_SES)" = true
check "live SES: AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY exported" test "$(grep -cE '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)$' <<<"$ENAMES")" = 2
check "live SES: ACCOUNT_CLIENT_ID and ACCOUNT_CLIENT_PRIVATE_KEY both exported" test "$(grep -cE '^ACCOUNT_CLIENT_(ID|PRIVATE_KEY)$' <<<"$ENAMES")" = 2
GOTSHA=$(dx -u "$APP_UID" $E sh -c "tr '\0' '\n' </proc/$(api_pid $E)/environ | sed -n 's/^ACCOUNT_CLIENT_PRIVATE_KEY=//p' | tr -d '\n' | sha256sum | cut -d' ' -f1")
check "ACCOUNT_CLIENT_PRIVATE_KEY passed through byte-for-byte (sha256 match)" test "$GOTSHA" = "$KEYSHA"
check "account_id_token_alg RS256 + client id: ACCOUNT_ID_TOKEN_ALG is exported once, with the value RS256 exactly (not ES256, no whitespace)" test "$(grep -cx ACCOUNT_ID_TOKEN_ALG <<<"$ENAMES")" = 1 -a "$(env_value $E ACCOUNT_ID_TOKEN_ALG)" = RS256
check "account_id_token_alg RS256: the log line says id_token_alg=RS256 next to the issuer and client id" test -n "$(grep -F 'sign-in client configured: issuer=https://account.anoma.ly client_id=fake-client id_token_alg=RS256' <<<"$ELOGS")"
check "ACCOUNT_REQUIRED_ACR=google, DEFAULT_SES_REGION=eu-west-1, PUBLIC_URL trailing slash stripped" test "$(env_value $E ACCOUNT_REQUIRED_ACR),$(env_value $E DEFAULT_SES_REGION),$(env_value $E PUBLIC_URL)" = google,eu-west-1,https://example.test
check "API is up with the sign-in client configured (health ready)" test "$(dx $E curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8787/health/ready)" = 200
docker rm -f $E >/dev/null

# ---------------------------------------------------------------------------
section "9b. account_id_token_alg: the ID token signing algorithm the app expects from the issuer (ES256 default, or RS256)"
# (a) tests/check-config.py knows the option, and rejects drift between options and schema (copies of config.yaml, never the real one)
CFG="$ROOT/nightmail/config.yaml"
CFGT="$WORK/cfgtest"
mkdir -p "$CFGT"
check "check-config.py accepts the shipped config.yaml (account_id_token_alg: list(ES256|RS256), default ES256)" python3 -I "$HERE/check-config.py" "$CFG"
# The documentation must agree with the code: options, defaults, quoted log/halt messages, helper commands, changelog version
# (tests/check-docs.py has its own failure proofs; this makes the whole suite fail when the docs drift from the sources).
check "check-docs.py passes on the shipped tree (DOCS.md, README.md, CHANGELOG.md, translations agree with the sources)" python3 -I "$HERE/check-docs.py"
# Licensing and repository metadata: upstream's license text ships inside the image (its MIT terms require the notice to accompany
# the code; nightmail/NOTICE.md documents the path), and the root files Home Assistant and GitHub read are present and carry no email address.
repo_meta_ok() { # <repo root>: LICENSE is MIT; repository.yaml parses, has a name and an https url, and has no "@" anywhere
    python3 -I -c '
import sys
from pathlib import Path
import yaml
root = Path(sys.argv[1])
lic = root / "LICENSE"
assert lic.is_file() and "MIT License" in lic.read_text(), "LICENSE missing or not MIT"
raw = (root / "repository.yaml").read_text()
assert "@" not in raw, "repository.yaml contains an @ (an email address?)"
repo = yaml.safe_load(raw)
assert isinstance(repo, dict) and repo.get("name") and str(repo.get("url", "")).startswith("https://"), "repository.yaml needs name and an https url"
' "$1"
}
check "image carries upstream's license at /opt/nightmail/LICENSE (non-empty, first line 'MIT License', has a 'Copyright (c)' line)" docker run --rm --network none --entrypoint sh "$IMAGE" -c 'test -s /opt/nightmail/LICENSE && head -n 1 /opt/nightmail/LICENSE | grep -qx "MIT License" && grep -q "^Copyright (c) " /opt/nightmail/LICENSE'
# Garage is AGPL-3.0: NOTICE.md (which names the exact source locations) and the license text must travel inside the image.
licence_files_ok() { # <image>: NOTICE.md and licenses/AGPL-3.0.txt exist, are non-empty, and say AGPL / the GNU AGPL title
    docker run --rm --network none --entrypoint sh "$1" -c 'test -s /opt/nightmail/NOTICE.md && grep -q "AGPL" /opt/nightmail/NOTICE.md && test -s /opt/nightmail/licenses/AGPL-3.0.txt && grep -q "AGPL" /opt/nightmail/licenses/AGPL-3.0.txt && grep -q "GNU AFFERO GENERAL PUBLIC LICENSE" /opt/nightmail/licenses/AGPL-3.0.txt'
}
check "image carries NOTICE.md and Garage's AGPL-3.0 license text (/opt/nightmail/NOTICE.md, /opt/nightmail/licenses/AGPL-3.0.txt: non-empty, both say AGPL)" licence_files_ok "$IMAGE"
check "image label org.opencontainers.image.licenses is the SPDX expression NOTICE.md documents (MIT AND AGPL-3.0-only AND PostgreSQL AND Apache-2.0)" test "$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.licenses"}}' "$IMAGE")" = "MIT AND AGPL-3.0-only AND PostgreSQL AND Apache-2.0"
# File modes under /opt/nightmail. The API and worker run as the unprivileged `nightmail` user (s6-setuidgid), so every directory
# there must be searchable and every file readable by "other", and only root may write. BuildKit 0.20 (Docker 28.0.4, the engine
# on GitHub's ubuntu-24.04 runner) mis-applied a symbolic `--chmod=u=rwX,go=rX` on COPY and built an image whose nested
# directories had no execute bit (the API then failed with "permission denied" on node_modules/pg/package.json), while
# Docker 29 built the same Dockerfile correctly: so this inspects the BUILT image, whichever engine built it.
# POSIX sh only inside the functions (they are also run by hand, with `sh -s`, in a Docker-in-Docker engine of another version).
opt_modes_ok() { # <image>: modes and owner of everything under /opt/nightmail (busybox find in the image)
    docker run --rm --network none --entrypoint sh "$1" -c '
        cd /opt/nightmail || exit 1
        nd=$(find . -type d ! -perm -005 | wc -l)
        nf=$(find . -type f ! -perm -004 | wc -l)
        nw=$(find . ! -type l -perm /022 | wc -l)
        no=$(find . \( ! -user root -o ! -group root \) | wc -l)
        total=$(find . | wc -l)
        pg=$(stat -c %a node_modules/pg)
        echo "image modes: $total entries; directories without o+rx: $nd; files without o+r: $nf; group/other-writable: $nw; not owned by root:root: $no; node_modules/pg is $pg"
        [ "$total" -gt 1000 ] && [ "$nd$nf$nw$no" = 0000 ] && [ "$pg" = 755 ]'
}
opt_as_app_user_ok() { # <image>: as `nightmail` every file is readable and the API's and migrate script's imports load
    docker run --rm --network none --entrypoint s6-setuidgid "$1" nightmail sh -c '
        cd /opt/nightmail || exit 1
        err=$(tar -cf /dev/null . 2>&1) || { echo "unreadable files (first lines): $(echo "$err" | head -n 3)"; exit 1; }
        err=$(node --input-type=module -e "
            for (const m of [\"pg\", \"drizzle-orm/node-postgres\", \"/opt/nightmail/dist/config.js\", \"/opt/nightmail/dist/webhooks/crypto.js\", \"/opt/nightmail/dist/ses/region-state.js\"]) await import(m);
            const { readdirSync } = await import(\"node:fs\");
            if (!readdirSync(\"/opt/nightmail/migrations\").length) throw new Error(\"no migrations\");
        " 2>&1) || { echo "import failed (first lines): $(echo "$err" | head -n 3)"; exit 1; }'
}
check "image: everything under /opt/nightmail is root-owned, directories are o+rx, files o+r, nothing is group/other-writable (the engine that built the image applied the COPY modes correctly)" opt_modes_ok "$IMAGE"
check "image: as the unprivileged user 'nightmail' every file under /opt/nightmail can be read and pg, drizzle-orm and the migrate script's modules load" opt_as_app_user_ok "$IMAGE"
check "repository root has an MIT LICENSE and a repository.yaml with name + https url and no email address" repo_meta_ok "$ROOT"
grep -v '^  account_id_token_alg: "list(' "$CFG" >"$CFGT/no-schema.yaml"
grep -v '^  account_id_token_alg: "ES256"' "$CFG" >"$CFGT/no-option.yaml"
sed 's/"list(ES256|RS256)"/"list(ES256|PS256)"/' "$CFG" >"$CFGT/other-choices.yaml"
sed 's/^  account_id_token_alg: "ES256"/  account_id_token_alg: "HS256"/' "$CFG" >"$CFGT/bad-default.yaml"
sed 's|^image: .*|image: "ghcr.io/thatguycleeb/app-nightmail:0.1.0"|' "$CFG" >"$CFGT/bad-image.yaml"
sed 's|^image: .*|image: "ghcr.io/someone-else/app-nightmail"|' "$CFG" >"$CFGT/other-owner.yaml"
# Keys the Home Assistant app linter rejects: `watchdog` (obsolete; a Dockerfile HEALTHCHECK replaces it) and `boot: auto` (the default).
sed 's|^backup: cold|backup: cold\nwatchdog: "http://[HOST]:[PORT:8787]/health/ready"|' "$CFG" >"$CFGT/with-watchdog.yaml"
sed 's|^init: false|init: false\nboot: auto|' "$CFG" >"$CFGT/boot-auto.yaml"
sed 's|^init: false|init: false\nboot: manual|' "$CFG" >"$CFGT/boot-manual.yaml"
cfg_rejects() { # <label> <config copy> <message fixed string>
    local out rc
    out=$(python3 -I "$HERE/check-config.py" "$2" 2>&1); rc=$?
    check "check-config.py rejects $1 (exit 1, and says: $3)" test "$rc" = 1 -a -n "$(grep -F -- "$3" <<<"$out")"
}
cfg_rejects "a config where the option is missing from schema" "$CFGT/no-schema.yaml" 'account_id_token_alg: missing from schema'
cfg_rejects "a config where the option is missing from options" "$CFGT/no-option.yaml" 'account_id_token_alg: missing from options'
cfg_rejects "a config with other choices (list(ES256|PS256))" "$CFGT/other-choices.yaml" "account_id_token_alg: schema is 'list(ES256|PS256)'"
cfg_rejects "a default that is not one of the choices (HS256)" "$CFGT/bad-default.yaml" "account_id_token_alg: default 'HS256' does not satisfy 'list(ES256|RS256)'"
cfg_rejects "an image name with a tag (ghcr.io/<owner>/<name>:0.1.0)" "$CFGT/bad-image.yaml" "is not ghcr.io/<owner>/<name>"
cfg_rejects "an image whose owner differs from the owner in url" "$CFGT/other-owner.yaml" "image: owner 'someone-else' differs from the owner in url ('thatguycleeb')"
cfg_rejects "a config with the obsolete watchdog key" "$CFGT/with-watchdog.yaml" "use a HEALTHCHECK in the Dockerfile"
cfg_rejects "a config with boot: auto (the default value)" "$CFGT/boot-auto.yaml" "'auto' is the default value, remove the line"
check "check-config.py still accepts boot: manual (a value that is not the default)" python3 -I "$HERE/check-config.py" "$CFGT/boot-manual.yaml"
check "shipped config.yaml has no watchdog key and no boot: auto" test -z "$(grep -E '^(watchdog:|boot: *\"?auto)' "$CFG")"
rm -f "$CFGT/no-schema.yaml" "$CFGT/no-option.yaml" "$CFGT/other-choices.yaml" "$CFGT/bad-default.yaml" "$CFGT/bad-image.yaml" "$CFGT/other-owner.yaml" "$CFGT/with-watchdog.yaml" "$CFGT/boot-auto.yaml" "$CFGT/boot-manual.yaml"
rmdir "$CFGT" 2>/dev/null

# (b) the resolver, case by case (scratch container, no start): one options document per line, "<rc> <value>" per case.
# Only exactly ES256 / RS256 pass; unset, null and "" mean ES256; nothing is trimmed or case-folded.
ALG_CASES=(
    '{}|0 ES256'
    '{"account_id_token_alg":null}|0 ES256'
    '{"account_id_token_alg":""}|0 ES256'
    '{"account_id_token_alg":"ES256"}|0 ES256'
    '{"account_id_token_alg":"RS256"}|0 RS256'
    '{"account_id_token_alg":"HS256"}|1 '
    '{"account_id_token_alg":"rs256"}|1 '
    '{"account_id_token_alg":"es256"}|1 '
    '{"account_id_token_alg":"ES384"}|1 '
    '{"account_id_token_alg":" ES256"}|1 '
    '{"account_id_token_alg":"RS256 "}|1 '
    '{"account_id_token_alg":"ES256\n"}|1 '
    '{"account_id_token_alg":"ES256 RS256"}|1 '
    '{"account_id_token_alg":"ES\u0000256"}|1 '
    '{"account_id_token_alg":"ES256,RS256"}|1 '
    '{"account_id_token_alg":"   "}|1 '
    '{"account_id_token_alg":256}|1 '
    '{"account_id_token_alg":false}|1 '
    '{"account_id_token_alg":["ES256"]}|1 '
)
ALG_GOT=$(for row in "${ALG_CASES[@]}"; do printf '%s\n' "${row%%|*}"; done | docker run --rm -i --network none --entrypoint bash "$IMAGE" -c 'while IFS= read -r line; do printf "%s" "$line" >/tmp/o.json; NM_OPTIONS=/tmp/o.json bash -c "source /usr/lib/nightmail/lib.sh; nm_resolve_id_token_alg; echo \"\$? \$NM_ID_TOKEN_ALG\""; done')
ALG_WANT=$(for row in "${ALG_CASES[@]}"; do printf '%s\n' "${row#*|}"; done)
check "resolver: ${#ALG_CASES[@]} options documents (missing/null/empty/ES256/RS256 accepted; HS256, rs256, es256, ES384, leading or trailing space, trailing newline, a NUL byte, two values, whitespace only, number, boolean, list rejected) give exactly the expected result" test "$ALG_GOT" = "$ALG_WANT"
info "resolver results: $(tr '\n' ';' <<<"$ALG_GOT")"

# (c) what the API/worker environment gets (scratch container, nm_export_app_env itself, fake secrets in the container's own filesystem).
# The throwaway key goes in on stdin and is never printed; only the names and the algorithm value are.
export_probe() { # <options json>: last line = "rc=.. id=.. key=set|unset alg=.."
    docker run --rm -i --network none --entrypoint bash "$IMAGE" -c '
        mkdir -p /data/secrets && for f in root_secret pg_password s3_key_id s3_secret; do echo "fake-$f" >/data/secrets/$f; done
        cat >/tmp/o.json
        NM_OPTIONS=/tmp/o.json
        source /usr/lib/nightmail/lib.sh
        nm_export_app_env 2>&1; rc=$?
        echo "rc=$rc id=${ACCOUNT_CLIENT_ID-unset} key=$([ -n "${ACCOUNT_CLIENT_PRIVATE_KEY+x}" ] && echo set || echo unset) alg=${ACCOUNT_ID_TOKEN_ALG-unset}"' <<<"$1"
}
EXPORT_BASE=$(default_options https://a.example)
expect_export() { # <label> <expected last line> <jq filter on the default options>
    local out
    out=$(export_probe "$(jq -c --arg k "$GOODKEY" "$3" <<<"$EXPORT_BASE")")
    check "$1 -> $2" test "$(tail -n 1 <<<"$out")" = "$2"
}
expect_export "client id set, NO usable key anywhere, RS256: neither the client nor the algorithm is exported" "rc=0 id=unset key=unset alg=unset" '.account_client_id="c1" | .account_id_token_alg="RS256"'
expect_export "client id EMPTY, a key in the option, RS256: nothing is exported" "rc=0 id=unset key=unset alg=unset" '.account_client_id="" | .account_client_private_key=$k | .account_id_token_alg="RS256"'
expect_export "client id EMPTY, a key in the option, ES256: nothing is exported" "rc=0 id=unset key=unset alg=unset" '.account_client_id="" | .account_client_private_key=$k | .account_id_token_alg="ES256"'
expect_export "client id set + key + RS256" "rc=0 id=c1 key=set alg=RS256" '.account_client_id="c1" | .account_client_private_key=$k | .account_id_token_alg="RS256"'
expect_export "client id set + key + ES256" "rc=0 id=c1 key=set alg=ES256" '.account_client_id="c1" | .account_client_private_key=$k | .account_id_token_alg="ES256"'
expect_export "client id set + key + option absent" "rc=0 id=c1 key=set alg=ES256" '.account_client_id="c1" | .account_client_private_key=$k | del(.account_id_token_alg)'
expect_export "client id set + key + option empty" "rc=0 id=c1 key=set alg=ES256" '.account_client_id="c1" | .account_client_private_key=$k | .account_id_token_alg=""'
expect_export "client id set + key + option null" "rc=0 id=c1 key=set alg=ES256" '.account_client_id="c1" | .account_client_private_key=$k | .account_id_token_alg=null'
EXPORT_BAD=$(export_probe "$(jq -c --arg k "$GOODKEY" '.account_client_id="c1" | .account_client_private_key=$k | .account_id_token_alg="HS256"' <<<"$EXPORT_BASE")")
check "client id set + key + HS256 (hand-edited options): nm_export_app_env fails (rc=1), exports no client variable and no algorithm, and names the option and the allowed values" test "$(tail -n 1 <<<"$EXPORT_BAD")" = "rc=1 id=unset key=unset alg=unset" -a -n "$(grep -F "ERROR: account_id_token_alg 'HS256' is not valid. It must be exactly ES256 or RS256" <<<"$EXPORT_BAD")"
check "the probe never printed the throwaway key (its d member is absent from the probe output)" test -z "$(grep -F "$(jq -r .d <<<"$GOODKEY")" <<<"$EXPORT_BAD")"

# (d) any other value halts init: exit 1, one clear line naming the option and the allowed values, no stack trace, nothing started
C="$PFX-c"
expect_alg_halt() { # <label> <jq filter that sets the option> <the value as the error shows it>
    local code logs
    write_options "$WORK/c" "$(default_options https://a.example | jq -c "$2")"
    run_container $C "$WORK/c"
    code=$(timeout 90 docker wait $C 2>/dev/null)
    logs=$(docker logs $C 2>&1)
    check "$1: init halts with exit code 1 (exit ${code:-none})" test "$code" = 1
    check "$1: the one error line names the option, the value and the allowed values, and tells the UI user to choose on the Configuration tab (the list has no empty choice): account_id_token_alg '$3' is not valid. It must be exactly ES256 or RS256 ... Choose ES256 (the default) or RS256 on the app's Configuration tab." test "$(grep -cF "[nightmail] ERROR: account_id_token_alg '$3' is not valid. It must be exactly ES256 or RS256 (upper case, nothing else): the signing algorithm your OIDC issuer uses for this client's ID tokens. Choose ES256 (the default) or RS256 on the app's Configuration tab." <<<"$logs")" = 1 -a -z "$(grep -F 'Leave it empty' <<<"$logs")"
    check "$1: no stack trace and no shell error text in the log" test -z "$(grep -E 'line [0-9]+:|Traceback|^[[:space:]]+at .*:[0-9]+:[0-9]+|unbound variable|command not found' <<<"$logs")"
    check "$1: nothing else started (no Postgres, API or worker; no /data/postgres)" test -z "$(grep -E 'starting PostgreSQL|api: starting|worker: starting' <<<"$logs")" -a "$(in_data c 'ls -d /d/postgres 2>/dev/null | wc -l')" = 0
    docker rm -f $C >/dev/null
    in_data c 'rm -rf /d/* /d/.[!.]*'
}
expect_alg_halt "(l1) HS256" '.account_id_token_alg="HS256"' HS256
expect_alg_halt "(l2) rs256 (lower case)" '.account_id_token_alg="rs256"' rs256
expect_alg_halt "(l3) ES384" '.account_id_token_alg="ES384"' ES384
expect_alg_halt "(l4) ' ES256' (leading space)" '.account_id_token_alg=" ES256"' ' ES256'
expect_alg_halt "(l5) 'ES256 RS256' (two values)" '.account_id_token_alg="ES256 RS256"' 'ES256 RS256'
expect_alg_halt "(l6) 'ES256' plus a newline" '.account_id_token_alg="ES256\n"' 'ES256?'
expect_alg_halt "(l7) the number 256" '.account_id_token_alg=256' 256
expect_alg_halt "(l8) 'ES' + a NUL byte + '256' (bash would drop the NUL and read ES256)" '.account_id_token_alg="ES\u0000256"' 'ES<NUL>256'

# (e) RS256 with the client id still EMPTY: a real start. The block (the same one init prints) states RS256 and the RS256 sentence,
# nothing is exported to the API, and nightmail-keygen agrees; an invalid value makes nightmail-keygen fail without printing a block.
write_options "$WORK/c" "$(default_options https://a.example | jq -c '.account_id_token_alg="RS256"')"
run_container $C "$WORK/c"
check "(m) RS256, client id empty: the app starts" ready_inside $C 120
MLOGS=$(docker logs $C 2>&1)
check "(m) the registration block is printed once, with the line 'ID token signing alg . RS256' (and no other ID token line)" test "$(grep -c 'SIGN-IN SETUP: register this client' <<<"$MLOGS")" = 1 -a "$(grep -cF 'ID token signing alg . RS256' <<<"$MLOGS")" = 1 -a "$(grep -c 'ID token signing alg \.' <<<"$MLOGS")" = 1
check "(m) the RS256 sentence: this app expects ID tokens signed with RS256: make sure your issuer signs this client's ID tokens with RS256; most Keycloak/Authentik setups do by default" hasf "(this app expects ID tokens signed with RS256: make sure your issuer signs this client's ID tokens with RS256; most Keycloak/Authentik setups do by default)" "$MLOGS"
check "(m) the ES256 sentence (offering RS256 as the option) is NOT printed" test -z "$(grep -F -e 'signs ID tokens with RS256 by default' -e 'set the app option account_id_token_alg to RS256' <<<"$MLOGS")"
check "(m) the client authentication line still says private_key_jwt, signing algorithm ES256 (the option changes only the expected ID token algorithm)" hasf 'Token endpoint auth .. private_key_jwt, signing algorithm ES256' "$MLOGS"
check "(m) the public JWK printed with the RS256 block is still the ES256 P-256 key (alg ES256)" test "$(awk '/Public key \(JWK\), one line:/ {getline; sub(/^.*\[nightmail\] /, ""); print}' <<<"$MLOGS" | jq -r '[.alg, .crv] | join(" ")')" = "ES256 P-256"
check "(m) API env is readable (sanity for the next check)" env_sanity $C
check "(m) client id empty + RS256: ACCOUNT_ID_TOKEN_ALG, ACCOUNT_CLIENT_ID and ACCOUNT_CLIENT_PRIVATE_KEY are all absent from the API env" test -z "$(env_names $C | grep -E '^ACCOUNT_(CLIENT_ID|CLIENT_PRIVATE_KEY|ID_TOKEN_ALG)$')"
MKG=$(dx -u root $C nightmail-keygen 2>&1); MKGRC=$?
check "(m) nightmail-keygen prints the RS256 line and the RS256 sentence, not the ES256 sentence (exit $MKGRC)" test "$MKGRC" = 0 -a "$(grep -cF 'ID token signing alg . RS256' <<<"$MKG")" = 1 -a "$(grep -cF 'this app expects ID tokens signed with RS256' <<<"$MKG")" = 1 -a -z "$(grep -F 'set the app option account_id_token_alg to RS256' <<<"$MKG")"
write_options "$WORK/c" "$(default_options https://a.example | jq -c '.account_id_token_alg="rs256"')"
MKGBAD=$(dx -u root $C nightmail-keygen 2>&1); MKGBADRC=$?
check "(m) nightmail-keygen with the invalid value 'rs256': exit 1, the clear error, and no registration block" test "$MKGBADRC" = 1 -a -n "$(grep -F "ERROR: account_id_token_alg 'rs256' is not valid. It must be exactly ES256 or RS256" <<<"$MKGBAD")" -a -z "$(grep -F 'SIGN-IN SETUP' <<<"$MKGBAD")"
docker rm -f $C >/dev/null
in_data c 'rm -rf /d/* /d/.[!.]*'

# ---------------------------------------------------------------------------
section "9c. account_issuer, default_ses_region, account_required_acr: refused at init when Nightmail itself would refuse them at startup"
# The Supervisor's schema accepts more than Nightmail does (url takes http://, str takes anything). A bad value used to pass init and
# then crash-loop the API and runner with a CONFIG_INVALID line that names no option. opt-check.mjs asks Nightmail's own loadConfig.
ISS_RULE="It must be an https:// URL, for example https://account.anoma.ly or https://issuer.example/realms/main (a path is fine; http:// and any other scheme are refused by Nightmail). Set it to the address of your OIDC issuer."
REG_RULE="It must be an AWS region name in lower case, for example us-east-1, eu-west-2 or us-gov-west-1, and must not be empty."
ACR_RULE="It must be one or more values separated by single spaces (no tabs, no double spaces, no leading or trailing space) and at most 512 characters. Leave it empty if you do not need to require a sign-in method."
A513=$(printf 'a%.0s' $(seq 1 513))
A512=$(printf 'a%.0s' $(seq 1 512))
# (a) the checker on its own, case by case (scratch container, one options document per line): "<rc> <first word of the error>"
OPT_CASES=()
opt_case() { # <issuer> <region> <acr> <expected "rc option">
    OPT_CASES+=("$(jq -nc --arg i "$1" --arg r "$2" --arg a "$3" '{account_issuer:$i,default_ses_region:$r,account_required_acr:$a}')|$4")
}
opt_case https://account.anoma.ly us-east-1 "" "0 "
opt_case https://issuer.example/realms/main eu-west-2 a "0 "
opt_case https://issuer.example/realms/main/ us-gov-west-1 "a b c" "0 "
opt_case https://account.anoma.ly ap-southeast-2 "urn:anomaly:acr:google urn:anomaly:acr:github" "0 "
opt_case "" us-east-1 "" "0 "
opt_case " https://x.example " us-east-1 " a b " "0 "
opt_case https://x.example us-east-1 "$A512" "0 "
opt_case http://x us-east-1 "" "1 account_issuer"
opt_case http://issuer.example.test us-east-1 "" "1 account_issuer"
opt_case issuer.example us-east-1 "" "1 account_issuer"
opt_case "https://has space.example" us-east-1 "" "1 account_issuer"
opt_case https:// us-east-1 "" "1 account_issuer"
opt_case ftp://x.example us-east-1 "" "1 account_issuer"
opt_case https://x.example US-EAST-1 "" "1 default_ses_region"
opt_case https://x.example useast1 "" "1 default_ses_region"
opt_case https://x.example us-east "" "1 default_ses_region"
opt_case https://x.example us-east-12 "" "1 default_ses_region"
opt_case https://x.example "" "" "1 default_ses_region"
opt_case https://x.example us-east-1 "a  b" "1 account_required_acr"
opt_case https://x.example us-east-1 "$A513" "1 account_required_acr"
opt_case https://x.example us-east-1 $'a\tb' "1 account_required_acr"
opt_case https://x.example us-east-1 $'a\nb' "1 account_required_acr"
opt_case https://x.example us-east-1 $'a\xc2\xa0b' "1 account_required_acr"
opt_case http://x US-EAST-1 "a  b" "1 account_issuer"
OPT_GOT=$(for row in "${OPT_CASES[@]}"; do printf '%s\n' "${row%%|*}"; done | docker run --rm -i --network none --entrypoint bash "$IMAGE" -c 'while IFS= read -r line; do printf "%s" "$line" >/tmp/o.json; NM_OPTIONS=/tmp/o.json bash -c "source /usr/lib/nightmail/lib.sh; nm_check_upstream_options; echo \"\$? \${NM_UPSTREAM_OPTS_ERROR%% *}\""; done')
OPT_WANT=$(for row in "${OPT_CASES[@]}"; do printf '%s\n' "${row##*|}"; done)
check "checker: ${#OPT_CASES[@]} option sets (accepted: https issuer with or without a path, empty issuer and ACR, regions eu-west-2/us-gov-west-1/ap-southeast-2, ACR 'a', 'a b c', 512 characters; refused: http, no scheme, a space, https://, ftp, upper-case/short/long/empty region, double space, 513 characters, tab, newline, no-break space; the first bad option is named) give exactly the expected result" test "$OPT_GOT" = "$OPT_WANT"
info "checker results: $(tr '\n' ';' <<<"$OPT_GOT")"
# the check must never block a valid configuration because the check itself is broken: a helper that exits 2 -> a warning, rc 0
printf 'process.exit(2)\n' >"$WORK/broken-opt-check.mjs"
chmod 0644 "$WORK/broken-opt-check.mjs"
OPT_BROKEN=$(docker run --rm --network none -v "$WORK/broken-opt-check.mjs:/usr/lib/nightmail/opt-check.mjs:ro" --entrypoint bash "$IMAGE" -c 'echo "{\"account_issuer\":\"http://x\"}" >/tmp/o.json; NM_OPTIONS=/tmp/o.json; source /usr/lib/nightmail/lib.sh; nm_check_upstream_options; echo "rc=$? warning=[$NM_UPSTREAM_OPTS_WARNING] error=[$NM_UPSTREAM_OPTS_ERROR]"')
rm -f "$WORK/broken-opt-check.mjs"
check "a startup check that cannot run (helper exits 2) never blocks the app: rc 0, a warning that says so, no error (got: $OPT_BROKEN)" test "$OPT_BROKEN" = 'rc=0 warning=[could not run the startup check of account_issuer, default_ses_region and account_required_acr (exit 2); continuing without it] error=[]'

# (b) real init halts: exit 1, ONE exact error line naming the option, the rule and the value; nothing else started; no crash loop
C="$PFX-c"
expect_opt_halt() { # <label> <jq filter on the default options> <exact message after "ERROR: "> [text that must NOT be in the log]
    local code logs
    write_options "$WORK/c" "$(default_options https://a.example | jq -c "$2")"
    run_container $C "$WORK/c"
    code=$(timeout 90 docker wait $C 2>/dev/null)
    logs=$(docker logs $C 2>&1)
    check "$1: init halts with exit code 1 (exit ${code:-none})" test "$code" = 1
    check "$1: the log carries exactly this error line: $3" test "$(grep -cF -- "[nightmail] ERROR: $3" <<<"$logs")" = 1
    check "$1: no stack trace and no shell error text, no CONFIG_INVALID line, init did not complete" test -z "$(grep -E 'line [0-9]+:|Traceback|^[[:space:]]+at .*:[0-9]+:[0-9]+|unbound variable|command not found|CONFIG_INVALID|init complete' <<<"$logs")"
    check "$1: nothing else started (no Postgres, API or worker; no /data/postgres)" test -z "$(grep -E 'starting PostgreSQL|api: starting|worker: starting|running database migrations' <<<"$logs")" -a "$(in_data c 'ls -d /d/postgres 2>/dev/null | wc -l')" = 0
    if [[ -n ${4-} ]]; then check "$1: '$4' is not in the log" test -z "$(grep -F -- "$4" <<<"$logs")"; fi
    docker rm -f $C >/dev/null
    in_data c 'rm -rf /d/* /d/.[!.]*'
}
expect_opt_halt "(n1) account_issuer http://issuer.example.test (the Supervisor's url type accepts it)" '.account_issuer="http://issuer.example.test"' "account_issuer 'http://issuer.example.test' is not valid. $ISS_RULE"
expect_opt_halt "(n2) account_issuer without a scheme" '.account_issuer="issuer.example"' "account_issuer 'issuer.example' is not valid. $ISS_RULE"
expect_opt_halt "(n3) account_issuer with a space in the host" '.account_issuer="https://has space.example"' "account_issuer 'https://has space.example' is not valid. $ISS_RULE"
expect_opt_halt "(n4) account_issuer https:// with no host" '.account_issuer="https://"' "account_issuer 'https://' is not valid. $ISS_RULE"
expect_opt_halt "(n5) account_issuer http:// with credentials: the password is not echoed" '.account_issuer="http://user:topsecretpw@x.example"' "account_issuer 'http://***@x.example' is not valid. $ISS_RULE" topsecretpw
expect_opt_halt "(n6) default_ses_region US-EAST-1" '.default_ses_region="US-EAST-1"' "default_ses_region 'US-EAST-1' is not valid. $REG_RULE"
expect_opt_halt "(n7) default_ses_region useast1" '.default_ses_region="useast1"' "default_ses_region 'useast1' is not valid. $REG_RULE"
expect_opt_halt "(n8) default_ses_region us-east" '.default_ses_region="us-east"' "default_ses_region 'us-east' is not valid. $REG_RULE"
expect_opt_halt "(n9) default_ses_region empty" '.default_ses_region=""' "default_ses_region '' is not valid. $REG_RULE"
expect_opt_halt "(n10) account_required_acr with a double space" '.account_required_acr="a  b"' "account_required_acr 'a  b' is not valid. $ACR_RULE"
expect_opt_halt "(n11) account_required_acr of 513 characters (echoed cut to 60)" ".account_required_acr=\"$A513\"" "account_required_acr '${A513:0:60}...' is not valid. $ACR_RULE"
expect_opt_halt "(n12) account_required_acr with a tab" '.account_required_acr="a\tb"' "account_required_acr 'a?b' is not valid. $ACR_RULE"

# (c) unusual but valid values start for real, and the app gets exactly them (no crash loop)
write_options "$WORK/c" "$(default_options https://a.example | jq -c '.account_issuer="https://issuer.example/realms/main" | .default_ses_region="us-gov-west-1" | .account_required_acr="a b c"')"
run_container $C "$WORK/c"
check "(o) issuer with a path, region us-gov-west-1, ACR 'a b c': the app starts" ready_inside $C 120
check "(o) API env is readable (sanity for the next checks)" env_sanity $C
check "(o) the API gets exactly those values: ACCOUNT_ISSUER, DEFAULT_SES_REGION, ACCOUNT_REQUIRED_ACR" test "$(env_value $C ACCOUNT_ISSUER),$(env_value $C DEFAULT_SES_REGION),$(env_value $C ACCOUNT_REQUIRED_ACR)" = "https://issuer.example/realms/main,us-gov-west-1,a b c"
OLOGS=$(docker logs $C 2>&1)
check "(o) no CONFIG_INVALID line, a single migration run (no crash loop), no startup-check warning" test -z "$(grep -E 'CONFIG_INVALID|could not run the startup check' <<<"$OLOGS")" -a "$(grep -c 'api: running database migrations' <<<"$OLOGS")" = 1
docker rm -f $C >/dev/null
in_data c 'rm -rf /d/* /d/.[!.]*'

# ---------------------------------------------------------------------------
section "9d. Docker HEALTHCHECK (replaces the obsolete config.yaml watchdog): declared in the image, turns healthy, turns unhealthy when the database is stuck, restarts nothing"
# The Supervisor reads the container's Docker health state. /health/ready runs SELECT 1 over a pooled connection, so stopping only the
# postmaster would NOT make it fail (the pool's backends keep running): the stuck database here is every Postgres process stopped.
# (a) what the image declares, exactly (durations as Docker reports them: nanoseconds)
hc() { docker image inspect -f "{{json .Config.Healthcheck.$1}}" "$IMAGE" 2>/dev/null; }
check "image healthcheck command: curl -fsS /health/ready on 127.0.0.1:8787, failing on anything but 2xx" test "$(hc Test)" = '["CMD-SHELL","curl -fsS -o /dev/null http://127.0.0.1:8787/health/ready || exit 1"]'
check "image healthcheck interval is 30 s (30000000000 ns)" test "$(hc Interval)" = 30000000000
check "image healthcheck timeout is 10 s (10000000000 ns)" test "$(hc Timeout)" = 10000000000
check "image healthcheck start period is 300 s (300000000000 ns)" test "$(hc StartPeriod)" = 300000000000
check "image healthcheck start interval is 5 s (5000000000 ns)" test "$(hc StartInterval)" = 5000000000
check "image healthcheck retries is 3" test "$(hc Retries)" = 3
check "container A (cold start of section 1) is healthy" test "$(health_state $A)" = healthy
# (b) a fresh container without any override turns healthy; J is the same image with faster test-only timings
I="$PFX-i"
J="$PFX-j"
write_options "$WORK/i" "$(default_options http://127.0.0.1:8787)"
write_options "$WORK/j" "$(default_options http://127.0.0.1:8787)"
HC_T0=$(now)
run_container $I "$WORK/i"
run_container $J "$WORK/j" --health-interval=3s --health-timeout=5s --health-retries=2
check "fresh container starts in health state 'starting' (Docker applies the image's HEALTHCHECK)" test "$(health_state $I)" = starting
if wait_health $I healthy 120 >/dev/null; then pass "fresh container, no overrides: healthy $(since "$HC_T0")s after docker run (limit 120 s)"; else fail "fresh container, no overrides: not healthy within 120 s (state: $(health_state $I))"; fi
if wait_health $J healthy 120 >/dev/null; then pass "container J (test timings 3 s / 5 s / 2 retries) is healthy $(since "$HC_T0")s after docker run"; else fail "container J is not healthy within 120 s (state: $(health_state $J))"; fi
# (c) the database stops answering: unhealthy, then healthy again, and the app is never restarted
J_STARTED=$(docker inspect -f '{{.State.StartedAt}}' $J)
J_RESTARTS=$(docker inspect -f '{{.RestartCount}}' $J)
J_API=$(api_pid $J)
J_MIGR=$(docker logs $J 2>&1 | grep -c 'api: running database migrations')
PGPIDS=$(dx $J sh -c "ps -o pid,user | awk '\$2 == \"postgres\" {print \$1}'" | tr '\n' ' ')
check "found the Postgres processes of J (postmaster and its children) to stop" test -n "$PGPIDS" -a -n "$J_API"
dx $J sh -c "kill -STOP $PGPIDS"
if HU=$(wait_health $J unhealthy 60); then pass "Postgres stopped: J becomes unhealthy after ${HU}s (limit 60 s)"; else fail "Postgres stopped: J is not unhealthy within 60 s (state: $(health_state $J))"; fi
check "J is still a running container while unhealthy (Docker only reports, it does not restart)" test "$(docker inspect -f '{{.State.Running}}' $J)" = true
dx $J sh -c "kill -CONT $PGPIDS"
if HH=$(wait_health $J healthy 60); then pass "Postgres resumed: J is healthy again after ${HH}s (limit 60 s)"; else fail "Postgres resumed: J is not healthy within 60 s (state: $(health_state $J))"; fi
check "the unhealthy phase restarted nothing: same container StartedAt, RestartCount, API pid, one migration run" test "$(docker inspect -f '{{.State.StartedAt}}' $J)" = "$J_STARTED" -a "$(docker inspect -f '{{.RestartCount}}' $J)" = "$J_RESTARTS" -a "$(api_pid $J)" = "$J_API" -a "$(docker logs $J 2>&1 | grep -c 'api: running database migrations')" = "$J_MIGR"
docker rm -f $I $J >/dev/null

# ---------------------------------------------------------------------------
section "17. sign-in client key, registration block, nightmail-keygen (container A: client id empty, public_url http://127.0.0.1:$APORT)"
KEYFILE=/data/secrets/oidc_client_key.json
docker cp "$HERE/oidc-check.mjs" $A:/tmp/oidc-check.mjs
check "key file: mode 600 root:root in a 700 root:root directory" test "$(dx $A sh -c "stat -c '%a %U:%G' $KEYFILE; stat -c '%a %U:%G' /data/secrets")" = $'600 root:root\n700 root:root'
check "key file: a single compact line of JSON" test "$(dx $A sh -c "wc -l <$KEYFILE")" = 1 -a "$(dx $A sh -c "grep -c '[[:space:]]' $KEYFILE || true")" = 0
check "key file: valid JSON, kty=EC crv=P-256 alg=ES256 use=sig, kid = RFC 7638 thumbprint (computed here), d present" test "$(dx $A node /tmp/oidc-check.mjs facts)" = "true true true true true true"
check "no leftover temp file next to the secrets" test -z "$(dx $A sh -c 'ls -A /data/secrets | grep "^\.new\." || true')"
ALOGS=$(docker logs $A 2>&1)
check "registration block printed on every start while the client id is empty (cold start, start, restart = 3)" test "$(grep -c 'SIGN-IN SETUP: register this client' <<<"$ALOGS")" = 3
hasf "Redirect URL ........ http://127.0.0.1:$APORT/api/auth/callback/account" "$ALOGS" && pass "block: redirect URL is the callback for the effective public_url" || fail "block: redirect URL"
hasf "Post-logout URL ..... http://127.0.0.1:$APORT/ (optional: this app version does not use it, register it only if your issuer insists on one)" "$ALOGS" && pass "block: post-logout URL is the effective public_url + /, labelled optional" || fail "block: post-logout URL"
check "block: only the post-logout line is labelled optional (1 line in the first block)" test "$(grep -a -m1 -A25 'SIGN-IN SETUP: register this client' <<<"$ALOGS" | grep -c '(optional')" = 1
check "client id empty: a generated key prints the block as before, and NO 'new key generated' WARNING (nothing is registered yet)" test -z "$(grep -F 'NEW sign-in key was generated' <<<"$ALOGS")"
for want in 'Client type .......... confidential' 'private_key_jwt, signing algorithm ES256' 'PKCE ................. S256' 'Scopes ............... openid profile email' 'code / authorization_code' 'put the client id it gives you into the app option' '"keys":[' 'ID token signing alg . ES256' "signs ID tokens with RS256 by default, set this client's ID token signing algorithm to ES256 in the issuer"; do
    check "block mentions: $want" hasf "$want" "$ALOGS"
done
check "block (alg ES256): the sentence offers the app option as the other way out: 'if your issuer signs ID tokens with RS256 by default, set this client's ID token signing algorithm to ES256 in the issuer, or set the app option account_id_token_alg to RS256', and the RS256 sentence is not printed" test "$(grep -cF "(if your issuer signs ID tokens with RS256 by default, set this client's ID token signing algorithm to ES256 in the issuer, or set the app option account_id_token_alg to RS256)" <<<"$ALOGS")" = 3 -a -z "$(grep -F 'this app expects ID tokens signed with RS256' <<<"$ALOGS")"
check "block: with a configured public_url there is no 'public_url is not set' fallback note" test -z "$(grep -F 'NOTE: public_url is not set' <<<"$ALOGS")"
check "block: the public JWK has kty crv x y kid alg use and no d" test "$(awk '/Public key \(JWK\), one line:/ {getline; sub(/^.*\[nightmail\] /, ""); print}' <<<"$ALOGS" | tail -1 | jq -c 'keys | sort')" = '["alg","crv","kid","kty","use","x","y"]'
RT=$(docker logs $A 2>&1 | dx -i $A node /tmp/oidc-check.mjs roundtrip)
info "signature round trip: $RT"
check "signature round trip: a message signed with the stored PRIVATE key verifies with the PUBLIC key printed in the log" test "$RT" = "blocks=3 distinct=1 verify=true tampered=false pub_has_d=false"
dx $A bash -c 'umask 077; node /tmp/oidc-check.mjs d >/dev/shm/dpat; node /tmp/oidc-check.mjs x >/dev/shm/xpat'
check "positive control: the PUBLIC x member is found in the logs by the same grep (hits>=1)" test "$(docker logs $A 2>&1 | dx -i $A grep -c -F -f /dev/shm/xpat - || true)" -ge 1
check "the private member d appears nowhere in docker logs (hits=$(docker logs $A 2>&1 | dx -i $A grep -c -F -f /dev/shm/dpat - || true))" test "$(docker logs $A 2>&1 | dx -i $A grep -c -F -f /dev/shm/dpat - || true)" = 0
KG=$(dx -u root $A nightmail-keygen); KGRC=$?
check "nightmail-keygen (docker exec as root): exit 0 and prints the registration block" test "$KGRC" = 0 -a "$(grep -c 'SIGN-IN SETUP: register this client' <<<"$KG")" = 1
check "nightmail-keygen prints the same public JWK as the log" test "$(awk '/Public key \(JWK\), one line:/ {getline; sub(/^.*\[nightmail\] /, ""); print}' <<<"$KG")" = "$(awk '/Public key \(JWK\), one line:/ {getline; sub(/^.*\[nightmail\] /, ""); print}' <<<"$ALOGS" | tail -1)"
check "nightmail-keygen prints the callback URL for the effective public_url" hasf "http://127.0.0.1:$APORT/api/auth/callback/account" "$KG"
check "nightmail-keygen output has no private member (no \"d\" member, no d value; hits=$(dx -i $A grep -c -F -f /dev/shm/dpat - <<<"$KG" || true))" test "$(dx -i $A grep -c -F -f /dev/shm/dpat - <<<"$KG" || true)" = 0 -a -z "$(grep -F '"d":' <<<"$KG")"
check "nightmail-keygen is read-only when the key exists (key file unchanged)" test "$(dx $A sha256sum $KEYFILE)" = "$KEY_SUM_BEFORE"
check "nightmail-keygen and nightmail-signins: mode 755, owned by root" test "$(dx $A stat -c '%a %U' /usr/local/bin/nightmail-keygen /usr/local/bin/nightmail-signins | sort -u)" = "755 root"
check "API env is readable (sanity for the next check)" env_sanity $A
check "client id empty (option ES256 given): ACCOUNT_ID_TOKEN_ALG is NOT in the API env either (the algorithm only travels with the client)" test -z "$(env_names $A | grep -x ACCOUNT_ID_TOKEN_ALG)"
check "client id empty: ACCOUNT_CLIENT_ID and ACCOUNT_CLIENT_PRIVATE_KEY are NOT in the API env" test -z "$(env_names $A | grep -E '^ACCOUNT_CLIENT_(ID|PRIVATE_KEY)$')"
dx $A rm -f /dev/shm/dpat /dev/shm/xpat
# keygen creates the key like init if it is missing (a scratch container without a start)
mkdir -p "$WORK/h"
K=$(docker run --rm --entrypoint bash -v "$WORK/h:/data" "$IMAGE" -c 'mkdir -p /data/secrets && chmod 700 /data/secrets && echo "{\"public_url\":\"https://k.example\"}" >/data/options.json && nightmail-keygen >/tmp/o.txt; echo "rc=$? $(stat -c %a /data/secrets/oidc_client_key.json) $(grep -c "k.example/api/auth/callback/account" /tmp/o.txt)"; node /usr/lib/nightmail/oidc-key.mjs validate </data/secrets/oidc_client_key.json && echo valid; rm -rf /data/secrets /data/options.json')
check "nightmail-keygen creates a missing key like init (0600, valid) and prints a block for the options' public_url (got: $(tr '\n' ' ' <<<"$K"))" test "$K" = $'rc=0 600 1\nvalid'
K2=$(docker run --rm --entrypoint bash -v "$WORK/h:/data" "$IMAGE" -c 'mkdir -p /data/secrets && chmod 700 /data/secrets && echo "{}" >/data/options.json
nightmail-keygen >/tmp/o.txt; echo "rc=$? fallback_note=$(grep -c "NOTE: public_url is not set, so the URLs below are the local fallback http://127.0.0.1:8787" /tmp/o.txt) callback=$(grep -c "Redirect URL ........ http://127.0.0.1:8787/api/auth/callback/account" /tmp/o.txt) idalg=$(grep -c "ID token signing alg . ES256" /tmp/o.txt)"
: >/data/secrets/oidc_client_key.json; sum=$(sha256sum /data/secrets/oidc_client_key.json)
nightmail-keygen >/tmp/o2.txt 2>&1; echo "empty_file rc=$? refused=$(grep -c "the stored sign-in key /data/secrets/oidc_client_key.json is not a valid P-256 private JWK (the file is empty)" /tmp/o2.txt) untouched=$([ "$(sha256sum /data/secrets/oidc_client_key.json)" = "$sum" ] && echo yes || echo no)"
printf "{garbage" >/data/secrets/oidc_client_key.json; sum=$(sha256sum /data/secrets/oidc_client_key.json)
nightmail-keygen >/tmp/o3.txt 2>&1; echo "corrupt_file rc=$? refused=$(grep -c "is not a valid P-256 private JWK (it is not valid JSON)" /tmp/o3.txt) untouched=$([ "$(sha256sum /data/secrets/oidc_client_key.json)" = "$sum" ] && echo yes || echo no) leaked=$(grep -c garbage /tmp/o3.txt)"
rm -rf /data/secrets /data/options.json')
check "nightmail-keygen with empty public_url: the fallback note, fallback URLs and the ID token line; an empty or corrupt stored key is refused (exit 1) and left untouched, without echoing it (got: $(tr '\n' ' ' <<<"$K2"))" test "$K2" = $'rc=0 fallback_note=1 callback=1 idalg=1\nempty_file rc=1 refused=1 untouched=yes\ncorrupt_file rc=1 refused=1 untouched=yes leaked=0'

# ---------------------------------------------------------------------------
section "18. signin-watch and nightmail-signins (container A, default 10 s polling)"
# busybox ps cuts the user column to 8 characters
check "the watcher runs as nightmail" has '^nightmai.* bash -c source /usr/lib/nightmail/lib.sh; nm_signin_watch' "$(dx $A ps -o user,args)"
KEY_SUM_18=$(dx $A sha256sum $KEYFILE)
psql_pg() { dx -i "$1" s6-setuidgid postgres psql -h /run/postgresql -d nightmail -X -q -v ON_ERROR_STOP=1 -f -; }
LOG_FROM=$(docker logs $A 2>&1 | wc -l)
T0=$(now)
psql_pg $A <<'SQL'
INSERT INTO nightmail_signin_attempts(issuer,subject,email,name,outcome) VALUES
 ('https://issuer.test','sub-refused-t1','refused-t1@example.test','Refused Person','not_approved'),
 ('https://issuer.test','sub-admitted-t1','ok1@example.test','Admitted One','signed_in:subject'),
 ('https://issuer.test','sub-admitted-t2','ok2@example.test','Admitted Two','signed_in'),
 ('https://issuer.test',E'sub-hostile-t1\n[nightmail] FORGED subject=x',E'evil\r\nmail@example.test',
   E'Eve\n[nightmail] FORGED LINE\r\x1b[31mRED\x1b]0;title\x07\u202eevil\u2066x\u2069\u2028y\u2029z\x7f\u0085\ttab' || repeat('A',500),'not_approved'),
 ('https://issuer.test','sub-long-t1-' || repeat('S',300),NULL,'','method_required'),
 ('https://issuer.test','sub-invis-t1','inv' || U&'\FEFF\00AD' || '@example.test','Alice' || U&'\+0E0049\+0E0047\+0E004E\+0E004F\+0E0052\+0E0045\+0E007F\200B\FE0F\3164\115F\034F' || 'X','not_approved'),
 ('https://issuer.test','sub-e200-' || repeat(U&'\+01F600', 191),'e@example.test','Emoji','not_approved'),
 ('https://issuer.test','sub-c255-' || repeat('y', 246),'c@example.test','C255','not_approved'),
 ('https://issuer.test','sub-tag-t1-' || U&'\+0E0049' || 'x','t@example.test','Tag','not_approved'),
 ('https://issuer.test','sub-xlong-' || repeat('L', 1100),repeat('m', 300) || '@example.test','XLong','not_approved'),
 ('https://issuer.test','sub-recreate-t1','rc@example.test','Recreate','not_approved'),
 ('https://issuer.test','sub-extra-t1','ok@example.test','Extra','signed_in_extra');
SQL
if wait_for_log $A "$LOG_FROM" 'subject=sub-refused-t1' 40; then
    pass "a refused row was logged $(since "$T0")s after insertion (limit 40 s; one poll is 10 s, the wide limit only absorbs a heavily loaded host)"
else
    fail "refused row not logged within 40 s"
fi
wait_for_log $A "$LOG_FROM" 'subject=sub-xlong-' 5
W=$(docker logs $A 2>&1 | tail -n +"$((LOG_FROM + 1))")
REFUSED=$(grep -a 'sign-in REFUSED' <<<"$W")
R1=$(grep -a 'subject=sub-refused-t1' <<<"$W")
check "refused row: exactly ONE line, with outcome, attempts, subject, issuer, email, name and the allowed_subjects instruction" test "$(grep -c . <<<"$R1")" = 1 -a -n "$(grep -F '[nightmail] sign-in REFUSED (not_approved, attempts=1, last=' <<<"$R1" | grep -F 'subject=sub-refused-t1 issuer=https://issuer.test email=refused-t1@example.test name=Refused Person. To allow this person, add the subject to the app option "allowed_subjects" and restart the app.')"
check "admitted rows (signed_in:subject, plain signed_in, and a signed_in_extra look-alike: upstream admits on startsWith signed_in) are NOT logged" test -z "$(grep -a -e 'sub-admitted-t1' -e 'sub-admitted-t2' -e 'sub-extra-t1' <<<"$W")"
HL=$(grep -a 'sub-hostile-t1' <<<"$W")
check "hostile row: exactly one line" test "$(grep -c . <<<"$HL")" = 1
check "hostile row: control characters, bidi and separators became '?' (exact expected text)" hasf 'subject=sub-hostile-t1?[nightmail] FORGED subject=x (subject altered for display: do NOT copy it; look up the exact value at your issuer) issuer=https://issuer.test email=evil??mail@example.test name=Eve?[nightmail] FORGED LINE??[31mRED?]0;title??evil?x??y?z???tabAAAA' "$HL"
check "no line of the log starts with a forged [nightmail] FORGED marker" test "$(grep -a -c '^\[nightmail\] FORGED' <<<"$W")" = 0
# UTF-8 byte patterns of everything the sanitizer must replace; plain ASCII and ordinary letters must not match.
BAD_BYTES='[\x01-\x1f\x7f]|\xc2[\x80-\x9f\xad]|\xcd\x8f|\xd8\x9c|\xe1\x85[\x9f\xa0]|\xe1\x9e[\xb4\xb5]|\xe1\xa0[\x8b-\x8f]|\xe2\x80[\x8b-\x8f\xa8-\xae]|\xe2\x81[\xa0-\xaf]|\xe3\x85\xa4|\xef\xb7[\x90-\xaf]|\xef\xb8[\x80-\x8f]|\xef\xbb\xbf|\xef\xbe\xa0|\xef\xbf[\xb9-\xbb\xbe\xbf]|\xf0\x93\x90[\xb0-\xbf]|\xf0\x9b\xb2[\xa0-\xa3]|\xf0\x9d\x85[\xb3-\xba]|[\xf0-\xf4][\x8f\x9f\xaf\xbf]\xbf[\xbe\xbf]|\xf3\xa0[\x80\x81][\x80-\xbf]|\xf3\xa0[\x84-\x86][\x80-\xbf]|\xf3\xa0\x87[\x80-\xaf]'
DETECT=$(for sample in 'a\033b' 'a\xe2\x80\xaeb' 'a\xf3\xa0\x81\x89b' 'a\xe2\x80\x8bb' 'a\xef\xbb\xbfb' 'a\xc2\xadb' 'a\xef\xb8\x8fb' 'a\xe3\x85\xa4b' 'a\xf3\xa0\x84\x80b' 'caf\xc3\xa9 \xf0\x9f\x98\x80'; do printf "$sample\n" | LC_ALL=C grep -c -P "$BAD_BYTES"; done | tr '\n' ' ')
check "detector control: the byte pattern flags ESC, bidi override, TAG, ZWSP, BOM, soft hyphen, variation selector, Hangul filler, VS supplement (9 hits) but not an accented letter or an emoji (0): $DETECT" test "$DETECT" = "1 1 1 1 1 1 1 1 1 0 "
check "no REFUSED line contains a control character, C1, separator, bidi, zero-width, format, variation-selector, filler or TAG character" test "$(LC_ALL=C grep -a -c -P "$BAD_BYTES" <<<"$REFUSED")" = 0
NAMEFIELD=$(sed -n 's/.* name=\(.*\)\. To allow this person.*/\1/p' <<<"$HL")
check "hostile name capped at 120 characters plus '...' (length ${#NAMEFIELD})" test "${#NAMEFIELD}" = 123 -a "${NAMEFIELD: -3}" = '...'
LONG=$(grep -a 'subject=sub-long-t1-' <<<"$W")
check "300-character subject printed in FULL (cap is 1024) with no 'altered' text; empty email/name shown as '-'; method_required advice differs" test -n "$(grep -F "subject=sub-long-t1-$(printf 'S%.0s' {1..300}) issuer=https://issuer.test email=- name=-. The sign-in did not use a method" <<<"$LONG")" -a -z "$(grep -F 'altered' <<<"$LONG")"
EMOJI200="sub-e200-$(printf '\xf0\x9f\x98\x80%.0s' {1..191})"
check "200-character subject (multi-byte, 773 bytes) printed in full, no 'altered' text" test -n "$(grep -aF "subject=$EMOJI200 issuer=https://issuer.test" <<<"$W")"
check "255-character ASCII subject printed in full, no 'altered' text" test -n "$(grep -aF "subject=sub-c255-$(printf 'y%.0s' {1..246}) issuer=https://issuer.test" <<<"$W")"
check "subject with a TAG character: shown with '?' and the explicit 'altered, do NOT copy' text" test -n "$(grep -aF 'subject=sub-tag-t1-?x (subject altered for display: do NOT copy it; look up the exact value at your issuer) issuer=https://issuer.test' <<<"$W")"
XL=$(grep -a 'subject=sub-xlong-' <<<"$W")
XLSUB=$(sed -n 's/.* subject=\(sub-xlong-[^ ]*\) (subject altered for display.*/\1/p' <<<"$XL")
check "1100-character subject cut to 1024 characters plus '...' (length ${#XLSUB}) and carries the 'altered' text" test "${#XLSUB}" = 1027 -a "${XLSUB: -3}" = '...'
XLMAIL=$(sed -n 's/.* email=\([^ ]*\) name=.*/\1/p' <<<"$XL")
check "other fields keep the 120-character cap: a 300-character email shows 123 characters (${#XLMAIL})" test "${#XLMAIL}" = 123 -a "${XLMAIL: -3}" = '...'
IV=$(grep -a 'subject=sub-invis-t1' <<<"$W")
check "invisible-character row: exactly one line; zero-width, soft hyphen, BOM, variation selector, fillers and TAG characters became '?' (exact text); clean subject, no 'altered'" test "$(grep -c . <<<"$IV")" = 1 -a -n "$(grep -F "subject=sub-invis-t1 issuer=https://issuer.test email=inv??@example.test name=Alice$(printf '?%.0s' {1..12})X. To allow" <<<"$IV")"
# an update logs again; an unchanged row does not repeat
LOG_FROM2=$(docker logs $A 2>&1 | wc -l)
psql_pg $A <<<"UPDATE nightmail_signin_attempts SET attempts = attempts + 1, last_at = now() WHERE subject = 'sub-refused-t1'"
check "attempts 1 -> 2 is logged again within 25 s" wait_for_log $A "$LOG_FROM2" 'attempts=2' 25
sleep 12
W=$(docker logs $A 2>&1 | tail -n +"$((LOG_FROM + 1))")
check "after two more polls nothing repeated: refused-t1 logged exactly twice (attempts=1, attempts=2), hostile once, long once, invisible once" test "$(grep -a -c 'subject=sub-refused-t1' <<<"$W")$(grep -a -c 'subject=sub-hostile-t1' <<<"$W")$(grep -a -c 'subject=sub-long-t1-' <<<"$W")$(grep -a -c 'subject=sub-invis-t1' <<<"$W")" = 2111
# a row pruned and recreated (new first_at) with the SAME attempts and outcome is a new event and logs again
LOG_FROM4=$(docker logs $A 2>&1 | wc -l)
psql_pg $A <<'SQL'
BEGIN;
DELETE FROM nightmail_signin_attempts WHERE subject = 'sub-recreate-t1';
INSERT INTO nightmail_signin_attempts(issuer,subject,email,name,outcome) VALUES ('https://issuer.test','sub-recreate-t1','rc@example.test','Recreate','not_approved');
COMMIT;
SQL
check "recreated row (identical attempts and outcome, new first_at) is logged again within 25 s" wait_for_log $A "$LOG_FROM4" 'subject=sub-recreate-t1' 25
check "no watcher warning during all that" test -z "$(grep -a 'signin-watch: cannot read\|signin-watch: the sign-in table' <<<"$W")"
# the table
SO=$(dx $A nightmail-signins); SORC=$?
check "nightmail-signins: exit 0, header lists last_at, outcome, attempts, subject, email, name, issuer" test "$SORC" = 0 -a -n "$(grep -E '^ +last_at +\| +outcome +\| +attempts +\| +subject +\| +email +\| +name +\| +issuer' <<<"$SO")"
check "nightmail-signins: lists refused AND admitted rows (outcomes not_approved, signed_in:subject, signed_in, signed_in_extra, method_required): 12" test "$(grep -c -E '\| (not_approved|signed_in:subject|signed_in|signed_in_extra|method_required) +\|' <<<"$SO")" = 12
HROW=$(grep -F 'sub-hostile-t1' <<<"$SO")
check "nightmail-signins: hostile row sanitized like the watcher (same expected texts; columns are padded)" test "$(grep -c . <<<"$HROW")" = 1 -a -n "$(grep -F 'sub-hostile-t1?[nightmail] FORGED subject=x ' <<<"$HROW" | grep -F '| evil??mail@example.test ' | grep -F '| Eve?[nightmail] FORGED LINE??[31mRED?]0;title??evil?x??y?z???tabAAAA')"
check "nightmail-signins: hostile name capped to 120 characters plus '...' (123)" test "$(grep -F 'sub-hostile-t1' <<<"$SO" | awk -F'|' '{gsub(/^ +| +$/, "", $6); print length($6)}')" = 123
check "nightmail-signins: no control, bidi, zero-width, format, variation-selector, filler or TAG character, no forged line" test "$(LC_ALL=C grep -a -c -P "$BAD_BYTES" <<<"$SO")" = 0 -a "$(grep -a -c '^\[nightmail\] FORGED' <<<"$SO")" = 0
check "nightmail-signins: invisible-character row sanitized like the watcher" test -n "$(grep -F 'sub-invis-t1 ' <<<"$SO" | grep -F '| inv??@example.test ' | grep -F "| Alice$(printf '?%.0s' {1..12})X ")"
check "nightmail-signins: long subjects in full (200 emoji, 255 ASCII) without 'altered'; TAG, hostile and 1100-character subjects marked [ALTERED: do not copy]; the explanatory footer is printed" test -n "$(grep -aF "$EMOJI200 " <<<"$SO" | grep -v ALTERED)" -a -n "$(grep -aF "sub-c255-$(printf 'y%.0s' {1..246}) " <<<"$SO" | grep -v ALTERED)" -a "$(grep -c 'ALTERED: do not copy\]' <<<"$SO")" = 4 -a -n "$(grep -F 'sub-tag-t1-?x [ALTERED: do not copy]' <<<"$SO")" -a -n "$(grep -F 'Subjects marked [ALTERED: do not copy] were changed for display' <<<"$SO")"
check "nightmail-signins 1 works; the first table also ends with the row count" test "$(dx $A nightmail-signins 1 | grep -c 'sub-refused-t1')" = 1 -a -n "$(grep -F '(12 rows)' <<<"$SO")"
dx $A nightmail-signins abc >/dev/null 2>&1; BADRC=$?
check "nightmail-signins abc: usage error, exit 2" test "$BADRC" = 2
dx $A nightmail-signins 1 2 >/dev/null 2>&1; BADRC2=$?
check "nightmail-signins 1 2: extra argument is a usage error, exit 2" test "$BADRC2" = 2
# restart: the recent refusals are listed once
LOG_FROM3=$(docker logs $A 2>&1 | wc -l)
docker restart -t 60 $A >/dev/null
wait_ready $APORT 120 >/dev/null
check "after a restart the watcher states the count of recent refusals" wait_for_log $A "$LOG_FROM3" 'signin-watch: 9 refused sign-in(s) in the last 24 h' 30
sleep 12
W3=$(docker logs $A 2>&1 | tail -n +"$((LOG_FROM3 + 1))")
check "after a restart the 9 refusals are each listed exactly once (and no admitted row, no signed_in_extra)" test "$(grep -a -c 'sign-in REFUSED' <<<"$W3")" = 9 -a -z "$(grep -a -e 'sub-admitted' -e 'sub-extra-t1' <<<"$W3")"
check "restart: registration block printed again (4 starts)" test "$(docker logs $A 2>&1 | grep -c 'SIGN-IN SETUP: register this client')" = 4
check "restart: OIDC key file byte-identical" test "$(dx $A sha256sum $KEYFILE)" = "$KEY_SUM_18"
RT2=$(docker logs $A 2>&1 | dx -i $A node /tmp/oidc-check.mjs roundtrip)
check "restart: all 4 printed public keys are the same key and verify against the private key ($RT2)" test "$RT2" = "blocks=4 distinct=1 verify=true tampered=false pub_has_d=false"

# ---------------------------------------------------------------------------
section "18b. sanitizer: the first and last code point of EVERY replaced range, and the code points just outside them (container A)"
# The ranges the sanitizer must replace, written here independently of the product (hex code points). psql silently
# DROPS the noncharacters U+nFFFE/U+nFFFF of planes 1-16 when it prints, so a subject holding one used to look clean
# while differing from the stored value: each plane's pair is a range of its own here.
REPL_RANGES="1-1f 7f-9f ad-ad 34f-34f 61c-61c 115f-1160 17b4-17b5 180b-180f 200b-200f 2028-202e 2060-206f 3164-3164 fdd0-fdef fe00-fe0f feff-feff ffa0-ffa0 fff9-fffb fffe-ffff 13430-1343f 1bca0-1bca3 1d173-1d17a e0000-e007f e0100-e01ef"
for p in $(seq 1 16); do REPL_RANGES+=" $(printf '%x' "$p")fffe-$(printf '%x' "$p")ffff"; done
in_repl() { local r; for r in $REPL_RANGES; do (( $1 >= 16#${r%-*} && $1 <= 16#${r#*-} )) && return 0; done; return 1; }
declare -A SANSEEN=()
REPL_LIST=() OUT_LIST=()
add_repl() { [[ -n ${SANSEEN[r$1]:-} ]] && return 0; SANSEEN[r$1]=1; REPL_LIST+=("$1"); }
add_out() { in_repl "$1" && return 0; (( $1 >= 32 && $1 <= 1114111 )) || return 0; [[ -n ${SANSEEN[o$1]:-} ]] && return 0; SANSEEN[o$1]=1; OUT_LIST+=("$1"); }
for r in $REPL_RANGES; do
    a=$((16#${r%-*})); b=$((16#${r#*-}))
    add_repl $a; add_repl $b
    if (( a > 65535 && (a & 65535) == 65534 )); then continue; fi # the plane pairs: only planes 1 and 16 get neighbours (explicit list)
    add_out $((a - 1)); add_out $((b + 1))
done
# explicit rows: just outside the new ranges, an accented letter, an emoji, the neighbours of planes 1 and 16
for cp in 0xfdcf 0xfdf0 0xfffd 0x10000 0xe01f0 0xe9 0x1f600 0x1fffd 0x20000 0x10fffd; do add_out $((cp)); done
SAN_N=$((${#REPL_LIST[@]} + ${#OUT_LIST[@]}))
SANSQL='INSERT INTO nightmail_signin_attempts(issuer,subject,email,name,outcome) VALUES'
sep=''
for cp in "${REPL_LIST[@]}"; do
    h=$(printf '%x' "$cp")
    SANSQL+="$sep ('https://issuer.test','zr-$h-' || chr($cp) || 'e','ze-$h-' || chr($cp) || '@example.test','N-$h-' || chr($cp) || 'n','not_approved')"
    sep=,
done
for cp in "${OUT_LIST[@]}"; do
    h=$(printf '%x' "$cp")
    SANSQL+="$sep ('https://issuer.test','zo-$h-' || chr($cp) || 'e','zq-$h-' || chr($cp) || '@example.test','N-$h-' || chr($cp) || 'n','not_approved')"
    sep=,
done
info "sanitizer rows: ${#REPL_LIST[@]} replaced code points (first and last of $(wc -w <<<"$REPL_RANGES") ranges, incl. all 16 plane noncharacter pairs), ${#OUT_LIST[@]} just outside"
check "the row set covers exactly 72 replaced code points, including U+FDD0, U+FFFF, U+1FFFF, U+10FFFE, U+13430, U+1D17A and U+E01EF, and 20 or more outside ones" test "${#REPL_LIST[@]}" = 72 -a "${#OUT_LIST[@]}" -ge 20 -a "$(printf '%s\n' "${REPL_LIST[@]}" | grep -c -x -e 64976 -e 65535 -e 131071 -e 1114110 -e 78896 -e 119162 -e 917999)" = 7
# UTF-8 patterns again, for the new ranges, with a positive control (first/last of each must hit, the neighbours must not)
DETECT2=$(for sample in 'a\xef\xb7\x90b' 'a\xef\xb7\xafb' 'a\xef\xbf\xbeb' 'a\xef\xbf\xbfb' 'a\xf0\x9f\xbf\xbeb' 'a\xf4\x8f\xbf\xbfb' 'a\xf0\x93\x90\xb0b' 'a\xf0\x9b\xb2\xa0b' 'a\xf0\x9d\x85\xb3b' 'a\xf0\x9d\x85\xbab' 'a\xf3\xa0\x87\xafb' 'a\xef\xbf\xbdb' 'a\xef\xb7\x8fb' 'a\xef\xb7\xb0b' 'a\xf0\x90\x80\x80b' 'a\xf3\xa0\x87\xb0b' 'a\xf0\x9f\xbf\xbdb' 'a\xf4\x8f\xbf\xbdb'; do printf "$sample\n" | LC_ALL=C grep -c -P "$BAD_BYTES"; done | tr '\n' ' ')
check "detector control 2: U+FDD0, U+FDEF, U+FFFE, U+FFFF, U+1FFFE, U+10FFFF, U+13430, U+1BCA0, U+1D173, U+1D17A, U+E01EF are flagged (11 hits), U+FFFD, U+FDCF, U+FDF0, U+10000, U+E01F0, U+1FFFD, U+10FFFD are not (0): $DETECT2" test "$DETECT2" = "1 1 1 1 1 1 1 1 1 1 1 0 0 0 0 0 0 0 "
LOG_FROM5=$(docker logs $A 2>&1 | wc -l)
psql_pg $A <<<"$SANSQL"
for ((i = 0; i < 100; i++)); do
    W5=$(docker logs $A 2>&1 | tail -n +"$((LOG_FROM5 + 1))")
    [[ $(grep -a -c 'sign-in REFUSED' <<<"$W5") -ge $SAN_N ]] && break
    sleep 0.5
done
check "the watcher logged all $SAN_N sanitizer rows, one line each (within 50 s)" test "$(grep -a -c 'sign-in REFUSED' <<<"$W5")" = "$SAN_N"
# what the database holds, as hex (ASCII), so the comparison never depends on what psql prints
declare -A DBS=() DBE=() DBN=()
while IFS='|' read -r tag hs he hn; do DBS[$tag]=$hs; DBE[$tag]=$he; DBN[$tag]=$hn; done < <(dx $A s6-setuidgid postgres psql -h /run/postgresql -d nightmail -X -q -A -t -F '|' -c "SELECT substr(subject, 1, 2) || split_part(subject, '-', 2), encode(convert_to(subject, 'UTF8'), 'hex'), encode(convert_to(email, 'UTF8'), 'hex'), encode(convert_to(name, 'UTF8'), 'hex') FROM nightmail_signin_attempts WHERE subject ~ '^z[ro]-'")
hexof() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }
fld() { LC_ALL=C sed -n "s/$1/\\1/p" <<<"$2"; } # <sed regex with one group> <text>
SO2=$(dx $A nightmail-signins)
W5BAD=0 W5ALT=0 SOBAD=0 SOALT=0 W5OUT=0 SOOUT=0
for cp in "${REPL_LIST[@]}"; do
    h=$(printf '%x' "$cp")
    # watcher: exact text, all three fields replaced, subject carries the altered note
    grep -aqF "subject=zr-$h-?e (subject altered for display: do NOT copy it; look up the exact value at your issuer) issuer=https://issuer.test email=ze-$h-?@example.test name=N-$h-?n. To allow" <<<"$W5" || { W5BAD=$((W5BAD + 1)); info "watcher: U+$h not replaced as expected"; }
    # table: subject marked, email and name replaced
    line=$(grep -aF "| zr-$h-" <<<"$SO2")
    [[ $line == *"| zr-$h-?e [ALTERED: do not copy] "*"| ze-$h-?@example.test "*"| N-$h-?n "* ]] || { SOBAD=$((SOBAD + 1)); info "table: U+$h not replaced as expected"; }
done
for cp in "${OUT_LIST[@]}"; do
    h=$(printf '%x' "$cp")
    # watcher: subject, email and name byte-identical to what the database holds, and no altered note
    line=$(grep -aF "subject=zo-$h-" <<<"$W5")
    s=$(fld "^.* subject=\\(zo-$h-.*\\) issuer=https:\\/\\/issuer\\.test email=.*\$" "$line")
    e=$(fld "^.* email=\\(zq-$h-.*\\) name=N-$h-.*\$" "$line")
    n=$(fld "^.* name=\\(N-$h-.*\\)\\. To allow.*\$" "$line")
    [[ $(hexof "$s") == "${DBS[zo$h]-x}" && $(hexof "$e") == "${DBE[zo$h]-x}" && $(hexof "$n") == "${DBN[zo$h]-x}" && $line != *"subject altered"* ]] || { W5OUT=$((W5OUT + 1)); info "watcher: outside U+$h was touched or flagged"; }
    # table: the cells are byte-identical too, and the subject is not marked
    line=$(grep -aF "| zo-$h-" <<<"$SO2")
    s=$(awk -F'|' '{gsub(/^ +| +$/, "", $4); printf "%s", $4}' <<<"$line")
    e=$(awk -F'|' '{gsub(/^ +| +$/, "", $5); printf "%s", $5}' <<<"$line")
    n=$(awk -F'|' '{gsub(/^ +| +$/, "", $6); printf "%s", $6}' <<<"$line")
    [[ $(hexof "$s") == "${DBS[zo$h]-x}" && $(hexof "$e") == "${DBE[zo$h]-x}" && $(hexof "$n") == "${DBN[zo$h]-x}" && $line != *ALTERED* ]] || { SOOUT=$((SOOUT + 1)); info "table: outside U+$h was touched or flagged"; }
done
check "database hex sanity: every row was read back (${#DBS[@]} subjects; U+10FFFF subject ends in f48fbfbf65, the U+FDD0 one in efb79065)" test "${#DBS[@]}" = "$SAN_N" -a "${DBS[zr10ffff]-}" != "" -a "${DBS[zr10ffff]: -10}" = f48fbfbf65 -a "${DBS[zrfdd0]: -8}" = efb79065
check "watcher: all ${#REPL_LIST[@]} replaced code points (first and last of every range, all 32 plane noncharacters, FDD0-FDEF, E0100-E01EF, ...) became '?' in subject, email and name, with the altered note (failures: $W5BAD)" test "$W5BAD" = 0
check "nightmail-signins: the same ${#REPL_LIST[@]} code points are replaced in subject, email and name, and the subject is marked [ALTERED: do not copy] (failures: $SOBAD)" test "$SOBAD" = 0
check "watcher: all ${#OUT_LIST[@]} code points just outside the ranges (U+FDCF, U+FDF0, U+FFFD, U+10000, U+E01F0, an accented letter, an emoji, ...) are printed byte-identical, with no altered note (failures: $W5OUT)" test "$W5OUT" = 0
check "nightmail-signins: the same ${#OUT_LIST[@]} outside code points are byte-identical and not marked (failures: $SOOUT)" test "$SOOUT" = 0
check "none of the sanitizer rows leaves any listed byte in the watcher lines or the table (BAD_BYTES, hits=$(LC_ALL=C grep -a -c -P "$BAD_BYTES" <<<"$(grep -a 'subject=zr-' <<<"$W5")") / $(LC_ALL=C grep -a -c -P "$BAD_BYTES" <<<"$(grep -a '| zr-' <<<"$SO2")"))" test "$(LC_ALL=C grep -a -c -P "$BAD_BYTES" <<<"$(grep -a 'subject=zr-' <<<"$W5")")" = 0 -a "$(LC_ALL=C grep -a -c -P "$BAD_BYTES" <<<"$(grep -a '| zr-' <<<"$SO2")")" = 0
check "the table holds all the rows (12 old + $SAN_N new, limit 200)" test "$(grep -a -c -E '\| (not_approved|signed_in|method_required|signed_in:subject|signed_in_extra) +\|' <<<"$SO2")" = "$((12 + SAN_N))"

# ---------------------------------------------------------------------------
section "12. init idempotence, ownership repair, Postgres major-version guard"
snap() { dx $A sh -c 'stat -c "%n %U:%G %a %Y %s" /data/secrets /data/secrets/* /data/garage/garage.toml /data/postgres/pg_hba.conf /data/postgres/postgresql.conf | sort'; }
BEFORE=$(snap)
check "re-running cont-init exits 0" dx $A /etc/cont-init.d/10-nightmail-init.sh
check "re-running cont-init changed no secret/config file (owner, mode, mtime, size)" test "$(snap)" = "$BEFORE"
dx $A sh -c 'chown -R 12345:12345 /data/postgres /data/garage/meta /data/garage/data'
dx $A /etc/cont-init.d/10-nightmail-init.sh >/dev/null
OWNERS=$(dx $A sh -c 'stat -c "%U" /data/postgres /data/postgres/PG_VERSION /data/garage/meta /data/garage/meta/db.lmdb | sort -u | tr "\n" " "; stat -c "%U:%G" /data/garage/garage.toml')
info "owners after simulated uid change + init: $OWNERS"
check "init repaired ownership (postgres, garage, garage.toml root:garage)" test "$OWNERS" = "garage postgres root:garage"
docker stop -t 60 $A >/dev/null
in_data a 'echo 16 >/d/postgres/PG_VERSION'
CONF_SUM=$(in_data a 'sha256sum /d/postgres/postgresql.conf')
C="$PFX-c"
run_container $C "$WORK/a"
CCODE=$(timeout 60 docker wait $C 2>/dev/null)
CLOGS=$(docker logs $C 2>&1)
info "Postgres-16 data dir: container exit code ${CCODE:-still running}"
check "wrong Postgres major: container refuses to start" test -n "$CCODE" -a "${CCODE:-0}" != 0
check "wrong Postgres major: clear error logged" has 'holds a PostgreSQL 16 cluster but this app ships PostgreSQL 17' "$CLOGS"
check "wrong Postgres major: no Postgres was started" test -z "$(grep 'starting PostgreSQL' <<<"$CLOGS")"
check "wrong Postgres major: data untouched (PG_VERSION still 16, postgresql.conf unchanged)" test "$(in_data a 'cat /d/postgres/PG_VERSION; sha256sum /d/postgres/postgresql.conf')" = "16"$'\n'"$CONF_SUM"
docker rm -f $C >/dev/null

# ---------------------------------------------------------------------------
section "13. first start from an interrupted state, traced: no secret in any argv"
# A junk scratch cluster that already has a PG_VERSION and an empty pre-created /data/postgres.
# The container runs with the exec-trace shims first on PATH (first start AND an api restart are traced).
F="$PFX-f"
make_trace_shims "$WORK/shims-trace"
mkdir -p "$WORK/f/postgres" "$WORK/f/postgres.initdb"
echo 17 >"$WORK/f/postgres.initdb/PG_VERSION"
echo junk >"$WORK/f/postgres.initdb/leftover.txt"
# A client id and RS256 are set, so this traced start exports the key and the algorithm to the API: neither may reach any argv.
write_options "$WORK/f" "$(default_options http://127.0.0.1:8787 | jq -c '.account_client_id="fake-trace-client" | .account_id_token_alg="RS256"')"
run_traced $F "$WORK/f"
check "app becomes ready from that state" ready_inside $F 120
SENT="nm-sentinel-$RANDOM$RANDOM"
trace_control $F "$SENT"
TRACE=$(trace_check $F 0 "$SENT")
SEEN=$(sed -n 's/^binaries //p' <<<"$TRACE")
info "first start, traced binaries: $SEEN"
check "the OIDC private key (whole JSON and its d member) is among the compared secrets and in no traced argv (key file present: $(dx $F sh -c 'test -s /data/secrets/oidc_client_key.json && echo yes || echo no'))" test "$(dx $F sh -c 'test -s /data/secrets/oidc_client_key.json && echo yes')" = yes -a -z "$(grep -E '^(leaks|error) ' <<<"$TRACE")"
# Service-specific records. Each pattern pins a binary AND the arguments the product passes to it, counted
# with trace_count, which skips the sentinel control records and (through dx) never sees the suite's own execs.
# A product call that dodges the shims (an absolute path, another binary) leaves its record missing here.
tcheck() { # <phase> <FROM> <sentinel> <label> <ERE> [min count, default 1]
    check "$1 traced $4" test "$(trace_count $F "$2" "$3" "$5")" -ge "${6:-1}"
}
tcheck "first start" 0 "$SENT" "initdb of the scratch cluster (cont-init)" '^initdb -D /data/postgres\.initdb '
tcheck "first start" 0 "$SENT" "the postgres daemon through s6-setuidgid" '^postgres -D /data/postgres '
tcheck "first start" 0 "$SENT" "the garage daemon through s6-setuidgid" '^garage -c /data/garage/garage\.toml server$'
tcheck "first start" 0 "$SENT" "pg_isready against 127.0.0.1:5432 as nightmail (no connection string)" '^pg_isready -q -h 127\.0\.0\.1 -p 5432 -U nightmail -d nightmail$'
tcheck "first start" 0 "$SENT" "psql with ON_ERROR_STOP (role and database bootstrap)" '^psql .*-v ON_ERROR_STOP=1'
tcheck "first start" 0 "$SENT" "garage CLI calls (layout, bucket, key)" '^garage -c /data/garage/garage\.toml (status|layout|bucket|key)( |\$)'
tcheck "first start" 0 "$SENT" "curl -K - (S3 key import, config on stdin)" '^curl .* -K -$'
tcheck "first start" 0 "$SENT" "node migrate.js" '^node /opt/nightmail/dist/migrate\.js$'
tcheck "first start" 0 "$SENT" "node server.js" '^node /opt/nightmail/dist/server\.js$'
tcheck "first start" 0 "$SENT" "node runner.js" '^node /opt/nightmail/dist/runner\.js$'
tcheck "first start" 0 "$SENT" "node oidc-key generate (first start creates the client key)" '^node /usr/lib/nightmail/oidc-key\.mjs generate$'
tcheck "first start" 0 "$SENT" "node oidc-key validate" '^node /usr/lib/nightmail/oidc-key\.mjs validate$'
tcheck "first start" 0 "$SENT" "node oidc-key public (registration block; the key goes in on stdin)" '^node /usr/lib/nightmail/oidc-key\.mjs public$'
# The watcher starts polling about a second after the ready marker; wait for its first psql record.
for _ in $(seq 1 30); do
    [[ $(trace_count $F 0 "$SENT" '^psql -X -q -h 127\.0\.0\.1 -p 5432 -U nightmail -d nightmail -A -t -F') -ge 1 ]] && break
    sleep 0.5
done
tcheck "first start" 0 "$SENT" "signin-watch polling as the app role over loopback TCP (no connection string, no password argument)" '^psql -X -q -h 127\.0\.0\.1 -p 5432 -U nightmail -d nightmail -A -t -F'
tcheck "first start" 0 "$SENT" "jq (options)" '^jq '
check "positive control: $CONTROL_RECORDS sentinel records (psql, wrapper+psql, wrapper+garage) were traced (control=$(sed -n 's/^control //p' <<<"$TRACE"))" test "$(sed -n 's/^control //p' <<<"$TRACE")" = "$CONTROL_RECORDS"
check "first start (initdb, role, key import, migrate): no secret value in any traced argv (leaks: $(sed -n 's/^leaks //p' <<<"$TRACE" | tr '\n' ' '))" test -z "$(grep -E '^(leaks|error) ' <<<"$TRACE")"

check "the traced start exports the sign-in client to the API (ACCOUNT_CLIENT_ID=fake-trace-client, ACCOUNT_ID_TOKEN_ALG=RS256), so the argv checks cover that path" test "$(env_value $F ACCOUNT_CLIENT_ID)" = fake-trace-client -a "$(env_value $F ACCOUNT_ID_TOKEN_ALG)" = RS256
check "no traced argv names ACCOUNT_ID_TOKEN_ALG or carries the value RS256: the algorithm moves through the process environment only" test "$(trace_count $F 0 "$SENT" 'ACCOUNT_ID_TOKEN_ALG|RS256')" = 0
docker exec -e "PATH=/nm-shims:$IMAGE_PATH" $F jq -n '"RS256 positive control"' >/dev/null
check "positive control: the same pattern counts a traced jq whose argv carries RS256 (1)" test "$(trace_count $F 0 "$SENT" 'ACCOUNT_ID_TOKEN_ALG|RS256')" = 1

FLOGS=$(docker logs $F 2>&1)
check "a new cluster was initialised" has 'initialising a new PostgreSQL cluster' "$FLOGS"
check "the leftover scratch directory is gone and its junk did not reach the cluster" test -z "$(dx $F sh -c 'ls -d /data/postgres.initdb /data/postgres/leftover.txt 2>/dev/null')"
check "migrations applied ($EXPECTED_MIGRATIONS)" test "$(dx $F "${PSQL[@]}" 'select count(*) from nightmail_migrations')" = "$EXPECTED_MIGRATIONS"
check "fresh cluster pg_hba.conf holds exactly the two intended rules" test "$(dx $F sh -c "grep -cvE '^[[:space:]]*(#|\$)' /data/postgres/pg_hba.conf")" = 2
check "fresh cluster: every pg_hba probe reports refused" hba_all_refused $F

# API restart, traced from the current end of the trace log.
SENT2="nm-sentinel-$RANDOM$RANDOM"
FROM=$(trace_lines $F)
LOG_FROM=$(docker logs $F 2>&1 | wc -l)
dx -d $F s6-svc -r /run/service/api
check "api restart ran the bootstrap again" wait_for_log $F "$LOG_FROM" 'api: running database migrations' 60
check "api is ready again" ready_inside $F 60
trace_control $F "$SENT2"
TRACE=$(trace_check $F "$FROM" "$SENT2")
SEEN=$(sed -n 's/^binaries //p' <<<"$TRACE")
info "api restart, traced binaries: $SEEN"
tcheck "api restart" "$FROM" "$SENT2" "pg_isready against 127.0.0.1:5432 as nightmail" '^pg_isready -q -h 127\.0\.0\.1 -p 5432 -U nightmail -d nightmail$'
tcheck "api restart" "$FROM" "$SENT2" "psql with ON_ERROR_STOP (role and database bootstrap runs on every start)" '^psql .*-v ON_ERROR_STOP=1'
tcheck "api restart" "$FROM" "$SENT2" "garage CLI calls" '^garage -c /data/garage/garage\.toml (status|layout|bucket|key)( |$)'
tcheck "api restart" "$FROM" "$SENT2" "node migrate.js" '^node /opt/nightmail/dist/migrate\.js$'
tcheck "api restart" "$FROM" "$SENT2" "node server.js" '^node /opt/nightmail/dist/server\.js$'
check "positive control: the HEALTH_PROBE pattern matches the image's own health probe in the trace (the exclusion on the next line is not vacuous)" test "$(trace_count $F 0 "$SENT2" "$HEALTH_PROBE")" -ge 1
check "api restart made no curl call other than the image's own health probe (the key exists, so no import)" test "$(trace_count $F "$FROM" "$SENT2" '^curl ' "$HEALTH_PROBE")" = 0
check "api restart did not run initdb" test "$(trace_count $F "$FROM" "$SENT2" '^initdb ')" = 0
check "positive control seen during the api restart window (control=$(sed -n 's/^control //p' <<<"$TRACE"))" test "$(sed -n 's/^control //p' <<<"$TRACE")" = "$CONTROL_RECORDS"
check "api restart: no secret value in any traced argv (leaks: $(sed -n 's/^leaks //p' <<<"$TRACE" | tr '\n' ' '))" test -z "$(grep -E '^(leaks|error) ' <<<"$TRACE")"

# ---------------------------------------------------------------------------
section "14. root secret is never regenerated over an existing database"
SUM_OTHERS=$(dx $F sh -c 'cd /data/secrets && sha256sum pg_password s3_secret')
docker stop -t 60 $F >/dev/null
for variant in missing empty; do
    if [[ $variant == missing ]]; then in_data f 'rm -f /d/secrets/root_secret'; else in_data f ': >/d/secrets/root_secret'; fi
    LINES_BEFORE=$(docker logs $F 2>&1 | wc -l)
    docker start $F >/dev/null
    CODE=$(timeout 60 docker wait $F 2>/dev/null)
    NEW=$(docker logs $F 2>&1 | tail -n +"$((LINES_BEFORE + 1))")
    check "root_secret $variant: container exits non-zero (exit ${CODE:-none})" test -n "$CODE" -a "${CODE:-0}" != 0
    check "root_secret $variant: clear error (restore from backup; why)" has 'missing or empty.*Restore .*root_secret from your backup.*invalidate stored webhook secrets' "$NEW"
    check "root_secret $variant: Postgres was not started" test -z "$(grep 'starting PostgreSQL' <<<"$NEW")"
    if [[ $variant == missing ]]; then
        check "root_secret missing: the file was NOT recreated" in_data f 'test ! -e /d/secrets/root_secret'
    else
        check "root_secret empty: the file is still empty (not regenerated)" in_data f 'test -e /d/secrets/root_secret && test ! -s /d/secrets/root_secret'
    fi
    check "other secrets untouched" test "$(in_data f 'cd /d/secrets && sha256sum pg_password s3_secret')" = "$SUM_OTHERS"
done
docker rm -f $F >/dev/null

# ---------------------------------------------------------------------------
section "15. initdb interrupted after it wrote PG_VERSION (test-only initdb shim), then the same volume restarts"
G="$PFX-g"
mkdir -p "$WORK/shims-initdb"
cat >"$WORK/shims-initdb/initdb" <<'SHIM'
#!/bin/sh
# test-only: behave like an initdb that dies after writing PG_VERSION into its -D directory
while [ $# -gt 0 ]; do
    if [ "$1" = -D ]; then dir=$2; fi
    shift
done
echo 17 >"$dir/PG_VERSION"
echo "shim: initdb interrupted after writing PG_VERSION" >&2
exit 1
SHIM
chmod 0755 "$WORK/shims-initdb/initdb"
write_options "$WORK/g" "$(default_options http://127.0.0.1:8787)"
run_container $G "$WORK/g" -v "$WORK/shims-initdb:/nm-shims:ro" -e "PATH=/nm-shims:$IMAGE_PATH"
GCODE=$(timeout 90 docker wait $G 2>/dev/null)
GLOGS=$(docker logs $G 2>&1)
check "interrupted initdb: init stops the container (exit ${GCODE:-none}) after the shim ran" test -n "$GCODE" -a "${GCODE:-0}" != 0 -a -n "$(grep -F 'shim: initdb interrupted' <<<"$GLOGS")"
check "interrupted initdb: /data/postgres does not look like a cluster (no PG_VERSION)" in_data g 'test ! -e /d/postgres/PG_VERSION'
check "interrupted initdb: the interrupted scratch cluster is on disk with its PG_VERSION (the state under test exists)" in_data g 'test -e /d/postgres.initdb/PG_VERSION'
docker rm -f $G >/dev/null
run_container $G "$WORK/g"
check "same volume, no shim: the app becomes ready" ready_inside $G 60
GLOGS=$(docker logs $G 2>&1)
check "same volume, no shim: a new cluster was initialised" has 'initialising a new PostgreSQL cluster' "$GLOGS"
check "same volume, no shim: migrations applied ($EXPECTED_MIGRATIONS)" test "$(dx $G "${PSQL[@]}" 'select count(*) from nightmail_migrations')" = "$EXPECTED_MIGRATIONS"
check "same volume, no shim: pg_hba.conf holds exactly the two intended rules" test "$(dx $G sh -c "grep -cvE '^[[:space:]]*(#|\$)' /data/postgres/pg_hba.conf")" = 2
check "same volume, no shim: the scratch directory is gone" in_data g 'test ! -e /d/postgres.initdb'

# ---------------------------------------------------------------------------
section "16. S3 key deleted inside Garage: one clear error, and the documented recovery works"
docker cp "$HERE/s3-smoke.mjs" $G:/tmp/s3-smoke.mjs
DX_ENV=()
run_in_app_env $G /tmp/s3-smoke.mjs put-marker >/dev/null 2>&1
dx $G bash -c 's6-setuidgid garage garage -c /data/garage/garage.toml key delete --yes "$(cat /data/secrets/s3_key_id)"' >/dev/null
LOG_FROM=$(docker logs $G 2>&1 | wc -l)
dx -d $G s6-svc -r /run/service/api
check "api logs the clear 409 paragraph" wait_for_log $G "$LOG_FROM" 'was deleted inside Garage' 60
KEYLOG=$(docker logs $G 2>&1 | tail -n +"$((LOG_FROM + 1))")
check "the error names the recovery (delete s3_key_id and s3_secret, start again)" has 'delete /data/secrets/s3_key_id and /data/secrets/s3_secret' "$KEYLOG"
check "no bare curl error line any more" test -z "$(grep 'curl: (22)' <<<"$KEYLOG")"
check "the logs carry no secret value" test "$(docker logs $G 2>&1 | dx -i $G bash -c 'for f in pg_password s3_secret root_secret garage_rpc_secret garage_admin_token; do cat /data/secrets/$f; echo; done >/dev/shm/pat; grep -c -F -f /dev/shm/pat -; rm -f /dev/shm/pat')" = 0
docker stop -t 60 $G >/dev/null
in_data g 'rm -f /d/secrets/s3_key_id /d/secrets/s3_secret'
docker start $G >/dev/null
check "recovery: the app becomes ready with a regenerated key pair" ready_inside $G 90
docker cp "$HERE/s3-smoke.mjs" $G:/tmp/s3-smoke.mjs
check "recovery: the SDK works with the new key (Put/Get/List/Delete)" run_in_app_env $G /tmp/s3-smoke.mjs
check "recovery: an object stored before the deletion is still readable" run_in_app_env $G /tmp/s3-smoke.mjs check-marker
docker rm -f $G >/dev/null

# ---------------------------------------------------------------------------
section "16b. NM_SIGNIN_INTERVAL / NM_APP_STOP_WAIT must be whole numbers >= 1 (0 or garbage would hot-loop the watcher)"
V=$(docker run --rm --entrypoint bash "$IMAGE" -c 'for v in 0 abc -5 "" 3 007 "1 2" 0000001 1000000 999999; do NM_SIGNIN_INTERVAL=$v NM_APP_STOP_WAIT=$v bash -c "source /usr/lib/nightmail/lib.sh; echo \$NM_SIGNIN_INTERVAL/\$NM_APP_STOP_WAIT"; done' 2>&1)
check "values 0, abc, -5, '1 2', 0000001 (7 digits) and 1000000 fall back to 10 / 25, empty is the default, 3, 007 and 999999 are accepted (got: $(grep -E '^[0-9]+/[0-9]+$' <<<"$V" | tr '\n' ' '))" test "$(grep -E '^[0-9]+/[0-9]+$' <<<"$V" | tr '\n' ' ')" = "10/25 10/25 10/25 10/25 3/3 7/7 10/25 10/25 10/25 999999/999999 "
check "each rejected value logged a WARNING for both variables (12 warnings) that states the real rule: a whole number from 1 to 999999, at most 6 digits" test "$(grep -c "WARNING: NM_[A-Z_]*='.*' is not a whole number from 1 to 999999 (at most 6 digits); using" <<<"$V")" = 12
run_container $G "$WORK/g" -e NM_SIGNIN_INTERVAL=0 -e NM_APP_STOP_WAIT=abc
check "app with NM_SIGNIN_INTERVAL=0 starts" ready_inside $G 90
sleep 3
SESS() { dx $G s6-setuidgid postgres psql -h /run/postgresql -d nightmail -Atc "select sessions from pg_stat_database where datname = 'nightmail'"; }
S1=$(SESS); sleep 12; S2=$(SESS)
check "NM_SIGNIN_INTERVAL=0 did not hot-loop: $((S2 - S1)) new database sessions in 12 s (a poll every 10 s adds at most 2; limit 8)" test "$((S2 - S1))" -le 8
check "the watcher said it fell back to the default" test -n "$(docker logs $G 2>&1 | grep -F "WARNING: NM_SIGNIN_INTERVAL='0' is not a whole number from 1 to 999999 (at most 6 digits); using 10")"
docker rm -f $G >/dev/null

# ---------------------------------------------------------------------------
section "19. signin-watch resilience, and the ordered shutdown now includes the watcher (container H, fast polling)"
H="$PFX-h"
write_options "$WORK/h" "$(default_options http://127.0.0.1:8787)"
# NM_SIGNIN_INTERVAL: 2 s polls. NM_APP_STOP_WAIT + S6_SERVICES_GRACETIME: a short stop wait so the stopped-watcher test is quick.
run_container $H "$WORK/h" -e NM_SIGNIN_INTERVAL=2 -e NM_APP_STOP_WAIT=6 -e S6_SERVICES_GRACETIME=12000
check "H becomes ready" ready_inside $H 120
# (a) the table is missing (renamed): wait once, no spam; the CLI says so clearly
LOG_FROM=$(docker logs $H 2>&1 | wc -l)
psql_pg $H <<<'ALTER TABLE nightmail_signin_attempts RENAME TO nm_tmp_signins'
check "missing table: the watcher logs 'does not exist yet; waiting' once it notices" wait_for_log $H "$LOG_FROM" 'signin-watch: the sign-in table does not exist yet; waiting' 15
sleep 7
check "missing table: logged exactly once over several polls (no spam)" test "$(docker logs $H 2>&1 | tail -n +"$((LOG_FROM + 1))" | grep -c 'the sign-in table does not exist yet')" = 1
NS=$(dx $H nightmail-signins 2>&1); NSRC=$?
check "missing table: nightmail-signins exits 1 with a clear message (exit $NSRC)" test "$NSRC" = 1 -a -n "$(grep -F 'the table nightmail_signin_attempts does not exist yet' <<<"$NS")"
psql_pg $H <<<'ALTER TABLE nm_tmp_signins RENAME TO nightmail_signin_attempts'
# (b) Postgres stops answering (SIGSTOP on the postmaster): one warning at most per minute, then it recovers
PM=$(dx $H sh -c 'head -1 /data/postgres/postmaster.pid')
LOG_FROM=$(docker logs $H 2>&1 | wc -l)
dx $H kill -STOP "$PM"
sleep 10
dx $H kill -CONT "$PM"
W=$(docker logs $H 2>&1 | tail -n +"$((LOG_FROM + 1))")
check "Postgres unreachable for ~10 s (3 s connect timeout, 2 s polls): exactly one watcher warning" test "$(grep -a -c 'WARNING: signin-watch: cannot read the sign-in table' <<<"$W")" = 1
check "the watcher is still alive afterwards" dx $H sh -c 'kill -0 "$(cat /run/nightmail/signin-watch.pid)"'
check "app healthy again after the pause" ready_inside $H 60
LOG_FROM=$(docker logs $H 2>&1 | wc -l)
psql_pg $H <<<"INSERT INTO nightmail_signin_attempts(issuer,subject,email,name,outcome) VALUES ('https://issuer.test','sub-after-outage','a@example.test','After Outage','not_approved')"
check "after the outage a new refused row is logged within 15 s" wait_for_log $H "$LOG_FROM" 'subject=sub-after-outage' 15
# (c) the watcher exits at once on TERM (s6 restarts it afterwards)
WPID=$(dx $H cat /run/nightmail/signin-watch.pid)
check "watcher pid file points at a live process" dx $H kill -0 "$WPID"
T0=$(now)
dx $H sh -c "kill -TERM $WPID; for i in \$(seq 1 50); do kill -0 $WPID 2>/dev/null || exit 0; sleep 0.1; done; exit 1"
TERM_RC=$?
check "TERM stops the watcher within 5 s (rc=$TERM_RC, $(since "$T0")s)" test "$TERM_RC" = 0
for _ in $(seq 1 30); do
    NEWPID=$(dx $H cat /run/nightmail/signin-watch.pid)
    [[ $NEWPID != "$WPID" ]] && dx $H kill -0 "$NEWPID" 2>/dev/null && break
    sleep 0.5
done
check "s6 restarted the watcher (new pid)" test "$NEWPID" != "$WPID"
# (d) shutdown order: Postgres and Garage wait for every database client. A stand-in client that ignores TERM
# (a long sleep recorded as the watcher's pid; s6 even sends SIGCONT after TERM, so a stopped process cannot stand in)
# must be waited for, up to NM_APP_STOP_WAIT, and named in the warning.
SLEEPER=$(dx $H sh -c 'sleep 120 >/dev/null 2>&1 & echo $!')
dx $H sh -c "printf %s $SLEEPER >/run/nightmail/signin-watch.pid"
T0=$(now)
docker stop -t 60 $H >/dev/null
info "docker stop with a stand-in database client that ignores TERM took $(since "$T0")s"
HLOGS=$(docker logs $H 2>&1)
check "Postgres wrapper waited for the signin-watch client: 'still running after 6s: signin-watch' (API and worker are not in the list)" has 'WARNING: still running after 6s: signin-watch ; sending SIGINT anyway' "$HLOGS"
check "Garage wrapper waited for it too" has 'WARNING: still running after 6s: signin-watch ; sending SIGTERM anyway' "$HLOGS"
check "Postgres still shut down cleanly" has 'database system is shut down' "$HLOGS"
check "the watcher was waited for before Postgres was signalled: no 'terminating connection' / pool error" test -z "$(grep -E 'terminating connection due to administrator command|POSTGRES_POOL_ERROR' <<<"$HLOGS")"
docker rm -f $H >/dev/null

# ---------------------------------------------------------------------------
section "summary"
printf '%d passed, %d failed\n' "$PASSES" "$FAILS"
(( FAILS == 0 ))
