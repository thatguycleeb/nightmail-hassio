#!/usr/bin/env bash
# Phase 2 smoke tests for the nightmail-hassio image (amd64, local Docker).
#
#   tests/smoke.sh [WORKDIR]          WORKDIR gets one subdirectory per container
#   BUILD=1 tests/smoke.sh            build nightmail-hassio:phase2 first
#   IMAGE=... KEEP=1 tests/smoke.sh   other image tag / keep containers + data
#   NM_SMOKE_PORT_A / NM_SMOKE_PORT_B host ports (defaults 18787 / 18788)
#
# Fake values only. Live SES is never enabled except in one container that has
# NO network (`--network none`) to check the env mapping and the warning.
# Generated secrets stay inside the containers' /data volumes; values are never
# printed or copied out (checks compare hashes or grep inside the container).
# Cleans up only the nm-phase2-* containers and directories it created.
set -uo pipefail

IMAGE=${IMAGE:-nightmail-hassio:phase2}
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
NAMES=(nm-phase2-a nm-phase2-b nm-phase2-c nm-phase2-e nm-phase2-f nm-phase2-g nm-phase2-probe)
DIRS=(a b c e f g)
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
    printf '{"public_url":"%s","account_issuer":"https://account.anoma.ly","account_client_id":"","account_client_private_key":"","account_required_acr":"","allowed_subjects":[],"enable_live_ses":false,"default_ses_region":"us-east-1","aws_access_key_id":"","aws_secret_access_key":""}' "$1"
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
wait_for_log() {
    local i
    for ((i = 0; i < $4 * 2; i++)); do
        docker logs "$1" 2>&1 | tail -n +"$(($2 + 1))" | grep -qF -- "$3" && return 0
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
        tail -n +"$((from + 1))" "$log" >/dev/shm/seg
        # A record starts with a traced binary name; arguments that contain newlines (jq programs) continue it.
        re=$RE
        echo "binaries $(awk -F"$(printf "\037")" -v re="$re" "\$1 ~ re {print \$1}" /dev/shm/seg | sort -u | tr "\n" " ")"
        echo "control $(grep -c -F -e "$SENT" /dev/shm/seg)"
        grep -n -F -f /dev/shm/pat /dev/shm/seg | cut -d: -f1 >/dev/shm/hits
        awk -F"$(printf "\037")" -v re="$re" "NR == FNR {h[\$1] = 1; next} \$1 ~ re {rec = \$1} h[FNR] {print \"leaks \" rec}" /dev/shm/hits /dev/shm/seg | sort -u
        rm -f /dev/shm/pat /dev/shm/seg /dev/shm/hits' _ "$2"
}

# trace_count <container> <from-line> <sentinel> <ERE>: how many traced records since from-line match the
# pattern. Records are matched as one line with the fields joined by single spaces ("psql -h /run/... -v
# ON_ERROR_STOP=1 ..."), so a pattern can pin a binary AND its characteristic arguments. Sentinel records
# (the suite's own control processes) are excluded, so a call counted here was made by the product.
trace_count() {
    dx -e SENT="$3" -e PAT="$4" "$1" bash -c '
        tail -n +"$(($1 + 1))" /dev/shm/argv-trace.log | grep -vF -e "$SENT" | tr "\037" " " | grep -Ec -e "$PAT"
        exit 0' _ "$2"
}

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
# psql / pg_isready / garage / curl / s6-setuidgid (stdin redirections are fine). The trace is the real
# test; this catches it earlier. It matches variable NAMES on a single line only (DATABASE_URL, PGPASSWORD,
# nm_secret, pw/pass/password/secret/token/cfg/root/s3_key/rpc/admin, and `-v name=` psql variables), so a
# renamed variable or a value split over lines gets past it. It is a cheap backup, not a proof.
static_argv_check() {
    local f hits=0
    for f in "$ROOT"/nightmail/rootfs/etc/services.d/*/run "$ROOT"/nightmail/rootfs/etc/cont-init.d/* "$ROOT"/nightmail/rootfs/usr/lib/nightmail/lib.sh; do
        if grep -vE '^[[:space:]]*#' "$f" | grep -nE '\b(psql|psql_admin|pg_isready|garage|garage_cli|curl|s6-setuidgid)\b[^<|#]*(\$\{?(pw|pass|password|secret|token|cfg|root|s3_key|rpc|admin|DATABASE_URL|PGPASSWORD)\b|nm_secret|DATABASE_URL|PGPASSWORD|[[:space:]]-v[[:space:]]+"?[a-z_]+=)'; then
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
A=nm-phase2-a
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
PROBE_OUT=$(docker run --rm --name nm-phase2-probe --entrypoint node "$IMAGE" -e "$PROBE" "$IP" 8787 5432 3900 3901 3903)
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
dx $A bash -c 'umask 077; for f in /data/secrets/*; do cat "$f"; echo; done > /dev/shm/pat'
SECRET_FILES=$(dx $A sh -c 'ls /data/secrets | wc -l')
info "secret files: $SECRET_FILES; modes: $(dx $A sh -c 'stat -c "%a" /data/secrets /data/secrets/* | sort | uniq -c | tr "\n" ";"')"
check "6 secret files, dir 700, files 600" test "$SECRET_FILES" = 6 -a "$(dx $A sh -c 'stat -c %a /data/secrets; stat -c %a /data/secrets/* | sort -u')" = $'700\n600'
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
section "8b. static: no secret-bearing variable in the argument list of psql / pg_isready / garage / curl / s6-setuidgid (names, single lines; a backup, not a proof)"
check "shipped scripts keep secrets out of command arguments (the exec trace in section 13 is the real test)" static_argv_check

# ---------------------------------------------------------------------------
section "6/7. persistence, graceful stop, restart"
dx $A "${PSQL[@]}" 'create table smoke_marker(v text); insert into smoke_marker values ($$survives-restart$$)' >/dev/null
DX_ENV=()
run_in_app_env $A /tmp/s3-smoke.mjs put-marker >/dev/null 2>&1
SUMS_BEFORE=$(dx $A sh -c 'cd /data/secrets && sha256sum *')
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
check "API and worker went away before Postgres (no client was cut off)" test -z "$(grep -E 'terminating connection due to administrator command|POSTGRES_POOL_ERROR' <<<"$LOGS_AFTER_STOP")"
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

# (a)(c)(d)(e)(f): empty public_url, client id without key, subjects, typed AWS keys with live SES off
B=nm-phase2-b
write_options "$WORK/b" '{"public_url":"","account_issuer":"https://account.anoma.ly","account_client_id":"fake-client-id","account_client_private_key":"","account_required_acr":"","allowed_subjects":["a","b"],"enable_live_ses":false,"default_ses_region":"us-east-1","aws_access_key_id":"AKIAFAKEFAKEFAKE0000","aws_secret_access_key":"fakefakefakefakefakefakefakefakefakefake"}'
run_container $B "$WORK/b" -p "127.0.0.1:$BPORT:8787"
if BREADY=$(wait_ready $BPORT 120); then pass "(a) empty public_url: container starts and is healthy (${BREADY}s)"; else fail "(a) empty public_url: not healthy"; fi
check "(a) WARNING about public_url logged" has 'WARNING: public_url is not set' "$(docker logs $B 2>&1)"
check "API process env is readable (sanity for the checks below)" env_sanity $B
BNAMES=$(env_names $B)
check "(c) ACCOUNT_CLIENT_ID not exported without a key" test -z "$(grep -x ACCOUNT_CLIENT_ID <<<"$BNAMES")"
check "(c) ACCOUNT_CLIENT_PRIVATE_KEY not exported" test -z "$(grep -x ACCOUNT_CLIENT_PRIVATE_KEY <<<"$BNAMES")"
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
docker rm -f $B >/dev/null

# (b) invalid public_url
C=nm-phase2-c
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
check "(g) port 65535 is still accepted" docker run --rm --entrypoint bash "$IMAGE" -c 'source /usr/lib/nightmail/lib.sh; echo "{\"public_url\":\"https://a.example:65535\"}" >/tmp/o.json; NM_OPTIONS=/tmp/o.json; nm_resolve_public_url'

# live SES env mapping: no network, fake keys, fake client key (JSON string, verbatim)
E=nm-phase2-e
KEYJSON='{"kty":"EC","crv":"P-256","x":"fakefake","y":"fakefake","d":"fakefake","kid":"fake \"kid\" \\ 1"}'
KEYSHA=$(printf '%s' "$KEYJSON" | sha256sum | cut -d' ' -f1)
write_options "$WORK/e" "$(jq -nc --arg k "$KEYJSON" '{public_url:"https://example.test/",account_issuer:"https://account.anoma.ly",account_client_id:"fake-client",account_client_private_key:$k,account_required_acr:"google",allowed_subjects:["s1"],enable_live_ses:true,default_ses_region:"eu-west-1",aws_access_key_id:"AKIAFAKEFAKEFAKE0000",aws_secret_access_key:"fakefakefakefakefakefakefakefakefakefake"}')"
run_container $E "$WORK/e" --network none
for _ in $(seq 1 120); do
    [[ $(dx $E curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8787/health/ready 2>/dev/null) == 200 ]] && break
    sleep 1
done
ELOGS=$(docker logs $E 2>&1)
check "live SES (no network): WARNING logged" has 'WARNING: enable_live_ses is ON' "$ELOGS"
check "API process env is readable (sanity)" env_sanity $E
ENAMES=$(env_names $E)
check "live SES: ENABLE_LIVE_SES=true" test "$(env_value $E ENABLE_LIVE_SES)" = true
check "live SES: AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY exported" test "$(grep -cE '^AWS_(ACCESS_KEY_ID|SECRET_ACCESS_KEY)$' <<<"$ENAMES")" = 2
check "live SES: ACCOUNT_CLIENT_ID and ACCOUNT_CLIENT_PRIVATE_KEY both exported" test "$(grep -cE '^ACCOUNT_CLIENT_(ID|PRIVATE_KEY)$' <<<"$ENAMES")" = 2
GOTSHA=$(dx -u "$APP_UID" $E sh -c "tr '\0' '\n' </proc/$(api_pid $E)/environ | sed -n 's/^ACCOUNT_CLIENT_PRIVATE_KEY=//p' | tr -d '\n' | sha256sum | cut -d' ' -f1")
check "ACCOUNT_CLIENT_PRIVATE_KEY passed through byte-for-byte (sha256 match)" test "$GOTSHA" = "$KEYSHA"
check "ACCOUNT_REQUIRED_ACR=google, DEFAULT_SES_REGION=eu-west-1, PUBLIC_URL trailing slash stripped" test "$(env_value $E ACCOUNT_REQUIRED_ACR),$(env_value $E DEFAULT_SES_REGION),$(env_value $E PUBLIC_URL)" = google,eu-west-1,https://example.test
check "API is up with the sign-in client configured (health ready)" test "$(dx $E curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8787/health/ready)" = 200
docker rm -f $E >/dev/null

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
C=nm-phase2-c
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
F=nm-phase2-f
make_trace_shims "$WORK/shims-trace"
mkdir -p "$WORK/f/postgres" "$WORK/f/postgres.initdb"
echo 17 >"$WORK/f/postgres.initdb/PG_VERSION"
echo junk >"$WORK/f/postgres.initdb/leftover.txt"
write_options "$WORK/f" "$(default_options http://127.0.0.1:8787)"
run_traced $F "$WORK/f"
check "app becomes ready from that state" ready_inside $F 120
SENT="nm-sentinel-$RANDOM$RANDOM"
trace_control $F "$SENT"
TRACE=$(trace_check $F 0 "$SENT")
SEEN=$(sed -n 's/^binaries //p' <<<"$TRACE")
info "first start, traced binaries: $SEEN"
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
tcheck "first start" 0 "$SENT" "jq (options)" '^jq '
check "positive control: $CONTROL_RECORDS sentinel records (psql, wrapper+psql, wrapper+garage) were traced (control=$(sed -n 's/^control //p' <<<"$TRACE"))" test "$(sed -n 's/^control //p' <<<"$TRACE")" = "$CONTROL_RECORDS"
check "first start (initdb, role, key import, migrate): no secret value in any traced argv (leaks: $(sed -n 's/^leaks //p' <<<"$TRACE" | tr '\n' ' '))" test -z "$(grep -E '^(leaks|error) ' <<<"$TRACE")"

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
check "api restart made no curl call (the key exists, so no import)" test "$(trace_count $F "$FROM" "$SENT2" '^curl ')" = 0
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
G=nm-phase2-g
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
section "summary"
printf '%d passed, %d failed\n' "$PASSES" "$FAILS"
(( FAILS == 0 ))
