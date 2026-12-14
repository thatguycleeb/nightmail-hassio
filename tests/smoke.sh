#!/usr/bin/env bash
# Phase 2 smoke tests for the nightmail-hassio image (amd64, local Docker).
#
#   tests/smoke.sh [WORKDIR]          WORKDIR gets one subdirectory per container
#   BUILD=1 tests/smoke.sh            build nightmail-hassio:phase2 first
#   IMAGE=... KEEP=1 tests/smoke.sh   other image tag / keep containers + data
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
NAMES=(nm-phase2-a nm-phase2-b nm-phase2-c nm-phase2-e nm-phase2-probe)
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
    for n in a b c e; do
        if [[ -d $WORK/$n ]]; then
            docker run --rm --entrypoint sh -v "$WORK/$n:/d" "$IMAGE" -c 'rm -rf /d/* /d/.[!.]*' >/dev/null 2>&1
            rmdir "$WORK/$n" 2>/dev/null
        fi
    done
    if (( OWN_WORK )); then rmdir "$WORK" 2>/dev/null; fi
    return 0
}
trap cleanup EXIT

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

dx() { docker exec "$@"; }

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

# ---------------------------------------------------------------------------

if [[ ${BUILD-} == 1 ]]; then
    section "build"
    docker buildx build --platform linux/amd64 --load -t "$IMAGE" "$ROOT/nightmail" >/dev/null 2>&1 || { fail "build"; exit 1; }
    pass "built $IMAGE"
fi
docker image inspect "$IMAGE" >/dev/null 2>&1 || { echo "image $IMAGE not found (BUILD=1 builds it)"; exit 2; }
for n in "${NAMES[@]}"; do
    if docker container inspect "$n" >/dev/null 2>&1; then echo "container $n already exists; remove it first"; exit 2; fi
done

# ---------------------------------------------------------------------------
section "1. cold start (empty /data)"
A=nm-phase2-a
APORT=18787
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
check "no *_FAILED in the last 50 log lines" test -z "$(grep '_FAILED' <<<"$TAIL")"
check "runner is draining jobs" has 'JOB_DRAIN\|RUNNER_READY' "$(docker logs $A 2>&1)"

# ---------------------------------------------------------------------------
section "8. secrets hygiene"
dx $A bash -c 'umask 077; for f in /data/secrets/*; do cat "$f"; echo; done > /dev/shm/pat'
SECRET_FILES=$(dx $A sh -c 'ls /data/secrets | wc -l')
info "secret files: $SECRET_FILES; modes: $(dx $A sh -c 'stat -c "%a" /data/secrets /data/secrets/* | sort | uniq -c | tr "\n" ";"')"
check "6 secret files, dir 700, files 600" test "$SECRET_FILES" = 6 -a "$(dx $A sh -c 'stat -c %a /data/secrets; stat -c %a /data/secrets/* | sort -u')" = $'700\n600'
LOGHITS=$(docker logs $A 2>&1 | docker exec -i $A grep -c -F -f /dev/shm/pat -)
INSPECTHITS=$(docker inspect $A | docker exec -i $A grep -c -F -f /dev/shm/pat -)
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
check "s6 honoured down-signal: the postgres service received SIGINT" has 'stop requested (SIGINT)' "$LOGS_AFTER_STOP"
check "garage service (no down-signal file) received SIGTERM" has 'stop requested (SIGTERM)' "$LOGS_AFTER_STOP"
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
BPORT=18788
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
in_data() { docker run --rm --entrypoint sh -v "$WORK/a:/d" "$IMAGE" -c "$1"; }
in_data 'echo 16 >/d/postgres/PG_VERSION'
CONF_SUM=$(in_data 'sha256sum /d/postgres/postgresql.conf')
C=nm-phase2-c
run_container $C "$WORK/a"
CCODE=$(timeout 60 docker wait $C 2>/dev/null)
CLOGS=$(docker logs $C 2>&1)
info "Postgres-16 data dir: container exit code ${CCODE:-still running}"
check "wrong Postgres major: container refuses to start" test -n "$CCODE" -a "${CCODE:-0}" != 0
check "wrong Postgres major: clear error logged" has 'holds a PostgreSQL 16 cluster but this app ships PostgreSQL 17' "$CLOGS"
check "wrong Postgres major: no Postgres was started" test -z "$(grep 'starting PostgreSQL' <<<"$CLOGS")"
check "wrong Postgres major: data untouched (PG_VERSION still 16, postgresql.conf unchanged)" test "$(in_data 'cat /d/postgres/PG_VERSION; sha256sum /d/postgres/postgresql.conf')" = "16"$'\n'"$CONF_SUM"
docker rm -f $C >/dev/null

# ---------------------------------------------------------------------------
section "summary"
printf '%d passed, %d failed\n' "$PASSES" "$FAILS"
(( FAILS == 0 ))
