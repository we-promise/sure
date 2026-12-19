#!/bin/sh
# End-to-end tests for `bin/sure-backup upgrade-postgres`, `restore`, `recover`
# and the PostgreSQL version check in compose.example.yml.
#
#   sh test/shell/sure_backup_e2e.sh
#
# Needs Docker with the Compose plugin; takes a few minutes. It uses the real
# compose.example.yml. No Sure image is built: a postgres:18 container stands
# in for `web` and `worker`, which is all sure-backup needs from them (the
# PostgreSQL client tools, the database settings and the storage volume).
# Everything it creates is named sbe2e<pid>-* and removed at the end.

set -u

REPO=$(cd "$(dirname "$0")/../.." && pwd)
SB="${REPO}/bin/sure-backup"
RUN="sbe2e$$"
WORK=$(mktemp -d)
SEED="${RUN}-seed"
SCHEMA=20260101000000
failures=0

cleanup() {
  for dir in "$WORK"/*/; do
    [ -f "${dir}compose.yml" ] && (cd "$dir" && docker compose down -v --remove-orphans >/dev/null 2>&1)
  done
  docker ps -aq --filter "name=${RUN}" | xargs -r docker rm -f >/dev/null 2>&1
  docker network ls -q --filter "name=${RUN}" | xargs -r docker network rm >/dev/null 2>&1
  docker volume rm "$SEED" >/dev/null 2>&1
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

section() { printf '\n== %s\n' "$*"; }
pass() { printf '  ok    %s\n' "$1"; }
fail() {
  printf '  FAIL  %s\n' "$1"
  failures=$((failures + 1))
}
# check DESCRIPTION COMMAND...: passes when COMMAND succeeds.
check() {
  desc=$1
  shift
  if "$@" >/dev/null 2>&1; then pass "$desc"; else fail "$desc"; fi
}
# check_eq DESCRIPTION EXPECTED ACTUAL
check_eq() {
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1 (expected '$2', got '$3')"; fi
}
# check_has DESCRIPTION NEEDLE HAYSTACK
check_has() {
  case "$3" in
    *"$2"*) pass "$1" ;;
    *)
      fail "$1 (no '$2' in the output below)"
      printf '%s\n' "$3" | sed 's/^/        | /'
      ;;
  esac
}

# --- helpers -----------------------------------------------------------------

vol() { docker run --rm -v "$1:/v" alpine sh -c "$2"; }
vol_ls() { vol "$1" 'ls -A /v | sort | tr "\n" " "'; }

# wait_tcp CONTAINER: a new server first runs a temporary one on a socket only.
wait_tcp() {
  i=0
  until docker exec "$1" pg_isready -q -h 127.0.0.1 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -lt 60 ] || return 1
    sleep 1
  done
}

# old_server VOLUME PGDATA_UNDER_VOLUME SQL [DATABASE]: runs SQL on the
# PostgreSQL 16 data.
old_server() {
  docker run -d --rm --name "${RUN}-tmp" -v "$1:/pg" -e "PGDATA=/pg$2" postgres:16 >/dev/null
  wait_tcp "${RUN}-tmp" && docker exec "${RUN}-tmp" psql -X -q -U sure_user -d "${4:-postgres}" -c "$3"
  docker stop "${RUN}-tmp" >/dev/null
}

# write_override DIR [broken-db]: the stand-in web and worker; optionally a db
# service that cannot start.
write_override() {
  cat > "$1/compose.override.yml" <<'EOF'
services:
  web:
    image: postgres:18
    entrypoint: ["sleep", "infinity"]
    ports: !reset []
  worker:
    image: postgres:18
    entrypoint: ["sleep", "infinity"]
EOF
  [ "${2:-}" = broken-db ] || return 0
  cat >> "$1/compose.override.yml" <<'EOF'
  db:
    command: ["postgres", "-c", "no_such_setting=1"]
EOF
}

# new_project NAME LAYOUT: a compose project on the current example file,
# whose volume holds PostgreSQL 16 data in LAYOUT (root, data or versioned).
new_project() {
  dir="${WORK}/$1"
  project="${RUN}-$1"
  volume="${project}_postgres-data"
  mkdir -p "$dir"
  cp "${REPO}/compose.example.yml" "${dir}/compose.yml"
  printf 'COMPOSE_PROJECT_NAME=%s\nSECRET_KEY_BASE=test\nOPENAI_ACCESS_TOKEN=\n' "$project" > "${dir}/.env"
  write_override "$dir"
  cd "$dir" || exit 1
  docker compose create web >/dev/null 2>&1 || { fail "create the $1 project"; return 1; }
  case "$2" in
    root) dest=/v ;;
    data) dest=/v/data ;;
    versioned) dest=/v/16/docker ;;
  esac
  docker run --rm -v "${SEED}:/s:ro" -v "${volume}:/v" alpine sh -c \
    "mkdir -p $dest && cp -a /s/. $dest/ && chown 999:999 $dest && chmod 700 $dest"
  # What the web container writes at boot, and an uploaded file.
  vol "${project}_app-storage" \
    "printf 'SURE_VERSION=0.0.0-test\nSURE_SCHEMA_VERSION=${SCHEMA}\n' > /v/.sure-runtime; echo uploaded > /v/upload.txt"
}

upgrade() { sh "$SB" upgrade-postgres --yes 2>&1; }
db_sql() { docker compose exec -T db psql -X -q -t -A -U sure_user -d "${2:-sure_production}" -c "$1" 2>&1; }
canary() { db_sql "SELECT string_agg(v, ',' ORDER BY v) FROM e2e_canary"; }
databases() { db_sql "SELECT string_agg(datname || ':' || datallowconn, ' ' ORDER BY datname) FROM pg_database WHERE NOT datistemplate" postgres; }

check_upgraded() {
  check_has "$1: the server is PostgreSQL 18" "18." "$(db_sql 'SHOW server_version')"
  check_eq "$1: the data came across" "from-16" "$(canary)"
  check_eq "$1: the volume holds 18/ and pg16-old/" "18 pg16-old " "$(vol_ls "$volume")"
  check_eq "$1: uploaded files are still there" "uploaded" "$(vol "${project}_app-storage" 'cat /v/upload.txt')"
}

# example_default NAME: the default compose.example.yml gives ${NAME:-default},
# so the seed has the credentials the example's services will use.
example_default() {
  sed -n "s/.*\${$1:-\([^}]*\)}.*/\1/p" "${REPO}/compose.example.yml" | head -n 1
}

# --- seed: a PostgreSQL 16 cluster as an older Sure would have left it ---------

section "Seed PostgreSQL 16 data"
docker volume create "$SEED" >/dev/null
docker run -d --rm --name "${RUN}-seed" -v "${SEED}:/var/lib/postgresql/data" \
  -e "POSTGRES_USER=$(example_default POSTGRES_USER)" \
  -e "POSTGRES_PASSWORD=$(example_default POSTGRES_PASSWORD)" \
  -e "POSTGRES_DB=$(example_default POSTGRES_DB)" \
  postgres:16 >/dev/null
if wait_tcp "${RUN}-seed" && docker exec "${RUN}-seed" psql -X -q -U sure_user -d sure_production -c "
    CREATE TABLE schema_migrations (version varchar PRIMARY KEY);
    INSERT INTO schema_migrations VALUES ('${SCHEMA}');
    CREATE TABLE e2e_canary (v text);
    INSERT INTO e2e_canary VALUES ('from-16');"; then
  pass "seed created"
else
  fail "seed created"
fi
docker stop "${RUN}-seed" >/dev/null
[ "$failures" -eq 0 ] || exit 1

# --- 1. data at the volume root (the layout older compose files produce) ------

section "1. Root layout: version check, upgrade, rerun"
new_project root root
check "starting PostgreSQL 18 on 16 data is refused" sh -c '! docker compose up -d db'
check_has "the version check names the upgrade command" "sure-backup upgrade-postgres" "$(docker compose logs db-version-check 2>&1)"
check_eq "the refused start changed nothing" "from-16" "$(old_server "$volume" "" "COPY e2e_canary TO STDOUT" sure_production)"

out=$(upgrade)
check_has "upgrade succeeds" "Sure now runs on PostgreSQL 18" "$out"
check_upgraded root
check_eq "no upgrade marker is left" "" "$(vol "$volume" 'ls -A /v | grep sure-upgrade || true')"
check_eq "the temporary server and network are gone" "" \
  "$(docker ps -aq --filter "name=${project}-pg-upgrade"; docker network ls -q --filter "name=${project}_pg-upgrade")"
check_has "a second run does nothing" "already on PostgreSQL 18" "$(upgrade)"

section "2. Restore (on the upgraded project)"
db_sql "INSERT INTO e2e_canary VALUES ('later')" >/dev/null
check_has "restore refuses while the app runs" "the app is running" "$(sh "$SB" restore latest --yes 2>&1)"
docker compose stop web worker >/dev/null 2>&1

docker compose exec -d db psql -U sure_user -d sure_production -c "SELECT pg_sleep(120)" >/dev/null 2>&1
sleep 2
check_has "restore refuses while a session is open" "other connection(s)" "$(sh "$SB" restore latest --yes 2>&1)"
check_eq "the refused restore changed nothing" "from-16,later" "$(canary)"

# A bundle whose dump is cut short, with matching checksums, so the load fails.
bundle=$(find backups -mindepth 2 -maxdepth 2 -name '*-pre-upgrade' | head -n 1)
docker run --rm -v "${dir}/backups:/b" alpine sh -c "
  cp -a /b/${bundle#backups/} /b/0.0.0-test/2000-01-01_000000-broken && cd /b/0.0.0-test/2000-01-01_000000-broken &&
  head -c \$(( \$(wc -c < db.dump) / 2 )) db.dump > db.cut && mv db.cut db.dump &&
  find . -type f ! -name SHA256SUMS | sort | xargs sha256sum > SHA256SUMS"
out=$(sh "$SB" restore 0.0.0-test/2000-01-01_000000-broken --yes --force 2>&1)
check_has "a dump that fails to load is reported" "was left as it was" "$out"
check_eq "the failed restore changed nothing" "from-16,later" "$(canary)"
check_eq "the failed restore left no extra database" "postgres:true sure_production:true" "$(databases)"

docker compose exec -d db psql -U sure_user -d sure_production -c "SELECT pg_sleep(120)" >/dev/null 2>&1
sleep 2
out=$(sh "$SB" restore "${bundle#backups/}" --yes --force 2>&1)
check_has "restore --force succeeds with a session open" "Restored Sure" "$out"
check_eq "the database is the backup's again" "from-16" "$(canary)"
check_eq "every database is open and none is left over" "postgres:true sure_production:true" "$(databases)"

# The docs download the script with curl, which leaves it without the execute bit.
cp "$SB" ./sure-backup && chmod 644 ./sure-backup
check_has "a downloaded (mode 644) copy can create a backup" "Done: " "$(sh ./sure-backup create --version 0.0.0-test 2>&1)"
rm -f ./sure-backup

# --- 3. data in data/ : a failed upgrade, the way back, and a second attempt ---

section "3. data/ layout: PostgreSQL 18 fails to start, put back, upgrade again"
new_project data data
write_override "$dir" broken-db
out=$(upgrade)
check_has "the failure is reported" "did not start" "$out"
check_has "the failure prints the way back" "To go back to PostgreSQL 16" "$out"
check_has "the marker is in the volume" ".sure-upgrade-incomplete" "$(vol_ls "$volume")"

write_override "$dir"
docker compose stop >/dev/null 2>&1
check "the version check blocks the database meanwhile" sh -c '! docker compose up -d db'
check_has "and says why" "did not finish" "$(docker compose logs db-version-check 2>&1)"
out=$(upgrade)
check_has "a rerun does not upgrade again" "did not finish" "$out"
putback=$(printf '%s\n' "$out" | sed -n "s/.*alpine sh -c '\(.*\)'\$/\1/p" | head -n 1)
check "the rerun prints the put-back command" test -n "$putback"
docker compose stop >/dev/null 2>&1
check "the put-back command succeeds" vol "$volume" "$putback"
check_eq "the volume is as it was before" "data " "$(vol_ls "$volume")"
check "running it again is harmless" vol "$volume" "$putback"

out=$(upgrade)
check_has "the upgrade then succeeds" "Sure now runs on PostgreSQL 18" "$out"
check_upgraded data

# --- 4. data in 16/docker, on a server that holds another database ------------

section "4. <version>/docker layout: another database is refused, then upgrade"
new_project versioned versioned
old_server "$volume" /16/docker "CREATE DATABASE other"
out=$(upgrade)
check_has "another database stops the upgrade" "also holds other databases: other" "$out"
check_eq "nothing was moved" "16 " "$(vol_ls "$volume")"
check_eq "no backup-time leftovers" "" "$(docker ps -aq --filter "name=${project}-pg-upgrade")"

old_server "$volume" /16/docker "DROP DATABASE other"
out=$(upgrade)
check_has "the upgrade then succeeds" "Sure now runs on PostgreSQL 18" "$out"
check_upgraded versioned

# --- 5. checks made before Sure is stopped ------------------------------------

section "5. Refused before anything stops: disk space, a release that hasn't run yet"
new_project space root
vol "${project}_app-storage" 'head -c 3145728 /dev/zero > /v/receipt.bin'
out=$(SURE_UPGRADE_SPACE_PERCENT=100000000 sh "$SB" upgrade-postgres --yes 2>&1)
check_has "too little free space is refused" "not enough free disk space" "$out"
check_has "the uploaded files count toward the backup" "uploaded files 3 MB" "$out"
check_has "and says nothing changed" "Nothing was changed" "$out"
check_eq "the data stays at the volume root" "from-16" "$(old_server "$volume" "" "COPY e2e_canary TO STDOUT" sure_production)"
check_eq "no upgrade marker is left" "" "$(vol "$volume" 'ls -A /v | grep sure-upgrade || true')"
check_has "a margin that isn't a number is refused" "must be a whole number" "$(SURE_UPGRADE_SPACE_PERCENT=12x sh "$SB" upgrade-postgres --yes 2>&1)"
check_has "a margin with a leading zero is read as decimal" "not enough free disk space" "$(SURE_UPGRADE_SPACE_PERCENT=0900000000 sh "$SB" upgrade-postgres --yes 2>&1)"
# A margin that leaves room for the second copy but not also for the backup on the same disk.
# shellcheck disable=SC2016
m=$(vol "$volume" 'du -sk /v | cut -f1; df -Pk /v | awk "NR==2 {print \$4}"; stat -c %d /v')
data_kb=$(echo "$m" | sed -n 1p)
if [ "$(echo "$m" | sed -n 3p)" = "$(stat -c %d "$dir")" ]; then
  percent=$(($(echo "$m" | sed -n 2p) * 100 / data_kb - 25))
  out=$(SURE_UPGRADE_SPACE_PERCENT=$percent sh "$SB" upgrade-postgres --yes 2>&1)
  check_has "the backup and the copy on one disk are counted together" "all on the same disk" "$out"
elif [ -n "${CI:-}" ]; then
  fail "the volume and the backups must share a disk in CI, or the same-disk check goes untested"
else
  printf '  skip  the volume and the backups are on different disks here\n'
fi
out=$(SURE_UPGRADE_SPACE_PERCENT=100000000 sh "$SB" upgrade-postgres --yes --skip-space-check 2>&1)
check_has "--skip-space-check skips it" "Sure now runs on PostgreSQL 18" "$out"

# A backups folder that links to another disk is checked as that disk.
shm=/dev/shm
if [ -d "$shm" ] && [ -w "$shm" ] && [ "$(stat -c %d "$shm")" != "$(echo "$m" | sed -n 3p)" ]; then
  new_project linked root
  link_target=$(mktemp -d "$shm/sbe2e.XXXXXX")
  rm -rf backups && ln -s "$link_target" backups
  # Room for the copy alone in the volume (measured now); the backup goes to the linked disk.
  # shellcheck disable=SC2016
  m=$(vol "$volume" 'du -sk /v | cut -f1; df -Pk /v | awk "NR==2 {print \$4}"')
  percent=$(($(echo "$m" | sed -n 2p) * 100 / $(echo "$m" | sed -n 1p) - 25))
  out=$(SURE_UPGRADE_SPACE_PERCENT=$percent sh "$SB" upgrade-postgres --yes 2>&1)
  check_has "a backups folder linked to another disk is not counted with the volume" "Sure now runs on PostgreSQL 18" "$out"
  docker run --rm -v "$link_target:/b" alpine rm -rf /b/0.0.0-test >/dev/null 2>&1
  rm -rf "$link_target"
else
  printf '  skip  no other writable disk to link the backups folder to\n'
fi

new_project unstamped root
vol "${project}_app-storage" 'rm -f /v/.sure-runtime'
out=$(upgrade)
check_has "a release that hasn't run on the database yet is refused" "hasn't run on your database yet" "$out"
check_has "and says how to go on" "Start this release on PostgreSQL 16 first" "$out"
check_eq "nothing was moved" "$(vol_ls "${SEED}")" "$(vol_ls "$volume")"
check_eq "no upgrade marker is left" "" "$(vol "$volume" 'ls -A /v | grep sure-upgrade || true')"
# Once this release has started, the backup can be labelled without the stamp; the space check
# is the next stop.
# Started directly: Compose would wait for db, which the version check keeps down.
docker start "$(docker compose ps -aq web)" >/dev/null
out=$(SURE_UPGRADE_SPACE_PERCENT=100000000 sh "$SB" upgrade-postgres --yes 2>&1)
check_has "a release that has started goes past that check" "not enough free disk space" "$out"

# --- 6. other engines and interrupted runs -----------------------------------

section "6. A fully qualified image, a run killed outright, a rerun with Sure stopped"
# Podman reports docker.io/library/postgres:18 for postgres:18; a compose file can name it so too.
new_project qualified root
sed 's|^x-db-image: &db_image postgres:18|x-db-image: \&db_image docker.io/library/postgres:18|' compose.yml > compose.yml.new && mv compose.yml.new compose.yml
docker compose up -d db >/dev/null 2>&1
out=$(upgrade)
check_has "a fully qualified image name finds the old image" "Starting PostgreSQL 16 (postgres:16)" "$out"
check_has "and the upgrade succeeds" "Sure now runs on PostgreSQL 18" "$out"

# Killed with SIGKILL (power loss, OOM): no exit trap runs, so the next run clears what is left.
new_project killed root
sh "$SB" upgrade-postgres --yes > killed.log 2>&1 &
pid=$!
i=0
until grep -q "Starting PostgreSQL 18" killed.log || [ "$i" -ge 600 ]; do
  i=$((i + 1))
  sleep 0.2
done
kill -9 "$pid"
wait "$pid" 2>/dev/null
out=$(upgrade)
check_has "a run after a kill points to the recovery" "did not finish" "$out"
recover=$(printf '%s\n' "$out" | grep -oE "docker run --rm -v [^ ]+:/v alpine sh -c '.*'" | head -n 1)
docker compose stop >/dev/null 2>&1
check "the printed recovery command works" sh -c "$recover"
out=$(upgrade)
check_has "the first retry after the recovery succeeds" "Sure now runs on PostgreSQL 18" "$out"
check_eq "the data came across" "from-16" "$(db_sql "SELECT string_agg(v, ',') FROM e2e_canary")"

# The upgrade finished but Sure was not started again (killed during "Starting Sure...").
docker compose stop >/dev/null 2>&1
out=$(upgrade)
check_has "a rerun with the upgrade done says Sure is not running" "Sure is not running. Start it with: docker compose up -d" "$out"

# A leftover upgrade network still in use can't be removed or created again; Sure is
# already stopped at that point, so the run must say how to start it.
new_project netbusy root
docker network create "${project}_pg-upgrade" >/dev/null
docker run -d --rm --name "${RUN}-netbusy" --network "${project}_pg-upgrade" alpine sleep 600 >/dev/null
out=$(upgrade)
check_has "a network it can't recreate is named" "cannot create the network ${project}_pg-upgrade" "$out"
check_has "and the run says Sure is stopped and how to go on" "Sure is stopped" "$out"
docker rm -f "${RUN}-netbusy" >/dev/null 2>&1
docker network rm "${project}_pg-upgrade" >/dev/null 2>&1

# --- 7. recover: the services a restored copy pins and starts ------------------

section "7. Recover: a worker behind a profile, a backup without a worker"
# A backup from section 1. The restore container wrote it as root, readable
# only by root, so copies are made in a container and opened up for recover.
src=$(docker run --rm -v "${WORK}:/w" alpine sh -c \
  'find /w/root/backups -mindepth 3 -maxdepth 3 -name manifest.json | head -n 1')
src=${src#/w/}
src=${src%/manifest.json}
# recover_bundle NAME SCRIPT: a copy of that backup whose compose files SCRIPT
# changes (run in its config folder), with checksums to match.
recover_bundle() {
  docker run --rm -v "${WORK}:/w" alpine sh -c "
    mkdir -p /w/bundles && cp -a /w/${src} /w/bundles/$1 && cd /w/bundles/$1/config && $2 &&
    cd .. && find . -type f ! -name SHA256SUMS | sort | xargs sha256sum > SHA256SUMS &&
    chmod -R a+rwX /w/bundles"
  bundle="${WORK}/bundles/$1"
}
# recover_into NAME FLAG: recover --no-start of $bundle into $target.
recover_into() {
  target="${WORK}/${RUN}-$1"
  out=$(sh "$SB" recover "$bundle" --target "$target" --port 3000 "$2" --yes --no-start 2>&1)
}
restored_worker() { sed -n '/^  worker:$/{n;p;}' "${target}/compose.restore.yml"; }
restored_web() { sed -n '/^  web:$/{n;p;}' "${target}/compose.restore.yml"; }
# worker_started: "yes" once the copy's worker container has started, whether
# it still runs or has exited since; not for one only created.
worker_started() {
  id=$(docker ps -aq --filter "label=com.docker.compose.project=$(basename "$target")" \
    --filter label=com.docker.compose.service=worker | head -n 1)
  [ -n "$id" ] || return 0
  case "$(docker inspect -f '{{.State.StartedAt}}' "$id")" in "" | 0001-*) ;; *) echo yes ;; esac
}
# start_printed: runs the start command recover printed, after the database and
# restore steps. The copy is pinned to the release in the backup's manifest,
# which doesn't exist here, so it is moved to the stand-ins' image first.
start_printed() {
  sed 's#^    image: .*#    image: postgres:18#' "${target}/compose.restore.yml" > "${target}/restore.new" &&
    mv "${target}/restore.new" "${target}/compose.restore.yml"
  start_cmd=$(printf '%s\n' "$out" | grep -o 'docker compose up -d web[a-z ]*$' | tail -n 1)
  # shellcheck disable=SC2086 # split into the command and its arguments
  (cd "$target" && $start_cmd >/dev/null 2>&1)
}

# Only active profiles' services are listed by default; recover must still find this worker.
recover_bundle profiled "sed -i 's/^  worker:\$/  worker:\n    profiles: [jobs]/' compose.yml"
recover_into profiled --with-worker
backup_image=$(sed -n 's/^[[:space:]]*"image": "\([^"]*\)".*/\1/p' "${bundle}/manifest.json")
check_eq "a worker behind an inactive profile is pinned to the backup's image" "    image: ${backup_image}" "$(restored_worker)"
check_eq "as web is" "$(restored_web)" "$(restored_worker)"
check_has "and the file says so" "Pins web and worker" "$(cat "${target}/compose.restore.yml")"
check_has "and is in the start command" "docker compose up -d web worker" "$out"
start_printed
# Found by its labels, as Compose 5's `ps` leaves out inactive profiles'
# services. The stand-in worker may have exited since (its sleep doesn't take
# the worker's command), but it must have started.
check_eq "and starts" "yes" "$(worker_started)"
# `down` too leaves out inactive profiles' services, and so the volumes they use.
(cd "$target" && docker compose --profile '*' down -v >/dev/null 2>&1)

# Sidekiq runs inside web (SIDEKIQ_EMBEDDED): the backup has no worker service.
drop_worker="awk '/^  worker:/{s=1;next} s&&/^  [^ ]/{s=0} !s'"
recover_bundle embedded "for f in compose.yml compose.override.yml; do ${drop_worker} \$f > \$f.new && mv \$f.new \$f; done"
recover_into embedded --with-worker
check_eq "a backup without a worker gets none" "" "$(restored_worker)"
check_eq "and the file doesn't say it pins one" "" "$(grep -i worker "${target}/compose.restore.yml")"
check_has "and starts only web" "docker compose up -d web" "$out"
check_eq "and not a worker" "" "$(printf '%s\n' "$out" | grep 'up -d web worker')"
# With only web running, there is no worker to name: restore must still refuse.
start_printed
check_has "a restore over a running web without a worker is refused" \
  "Stop it first: docker compose stop web (" "$(cd "$target" && sh "$SB" restore latest --yes 2>&1)"
(cd "$target" && docker compose --profile '*' down -v >/dev/null 2>&1)

recover_bundle unchanged true
recover_into without --without-worker
check_has "restored without the worker, web runs no jobs either" 'SIDEKIQ_EMBEDDED: "false"' "$(cat "${target}/compose.restore.yml")"
check_has "and only web is started" "docker compose up -d web" "$out"
check_eq "and not the worker" "" "$(printf '%s\n' "$out" | grep 'up -d web worker')"

# Started with the worker, a profiled worker's storage is checked like the rest.
recover_bundle outside "sed -i 's/^  worker:\$/  worker:\n    profiles: [jobs]/' compose.yml &&
  printf '    volumes:\n      - /srv/sbe2e-elsewhere:/elsewhere\n' >> compose.override.yml"
recover_into outside --with-worker
check_has "a profiled worker's host path outside the folder stops recover" "host path /srv/sbe2e-elsewhere" "$out"
recover_into outside-unused --without-worker
check_has "but not when the worker isn't started" "Prepared" "$out"
docker run --rm -v "${WORK}:/w" alpine rm -rf /w/bundles

# -----------------------------------------------------------------------------

printf '\n'
if [ "$failures" -gt 0 ]; then
  echo "${failures} check(s) failed."
  exit 1
fi
echo "All checks passed."
