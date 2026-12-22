#!/bin/sh
# Fast, Docker-free regression coverage for upgrade-postgres preflight.
# Run: sh test/shell/sure_backup_preflight.sh
# Docker is a strict fake: any command outside preflight fails the test.
set -eu
REPO=$(cd "$(dirname "$0")/../.." && pwd)
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
export WORK
awk '/^command=/{exit} {print}' "$REPO/bin/sure-backup" > "$WORK/functions"
cat > "$WORK/run" <<'RUN'
. "$WORK/functions"
on_host() { return 0; }
docker() {
  case "$*" in
    'compose version') return 0 ;;
    'compose config') cat "$WORK/compose" ;;
    'volume inspect test-data') return 0 ;;
    'compose ps -aq web') echo web-id ;;
    'inspect -f {{range .Config.Env}}{{println .}}{{end}} web-id')
      printf 'POSTGRES_USER=sure\nPOSTGRES_DB=sure\nDB_HOST=db\n' ;;
    'inspect -f {{index .Config.Labels "com.docker.compose.project"}} web-id') echo test ;;
    'inspect -f {{.Image}} web-id') echo running-image ;;
    'pull -q target-image') return 0 ;;
    'run --rm --entrypoint postgres target-image --version') echo "postgres (PostgreSQL) $MAJOR.1" ;;
    'image inspect -f {{range .Config.Env}}{{println .}}{{end}} target-image') printf 'PGDATA=%s\n' "$IMAGE_PGDATA" ;;
    'run --rm --user 0 --entrypoint sh -v test-data:/v running-image -c '*)
      echo DATA_PROBE_REACHED >> "$WORK/trace"
      # Old data is still 16: the image/data version mismatch must be allowed.
      printf 'root 16 -\nno_target\n\n'
      if [ "$INCOMPLETE" = true ]; then
        printf 'major=16\nconfig=the old mount\nputback=restore-saved-data\n'
      fi
      ;;
    'run --rm --entrypoint pg_dump running-image --version')
      echo OLD_DATA_ACCEPTED >> "$WORK/trace"
      echo 'pg_dump (PostgreSQL) 16.1' ;;
    'run --rm --entrypoint pg_dump sure-image --version')
      echo 'pg_dump (PostgreSQL) 16.1' ;;
    *) echo "UNEXPECTED_DOCKER: $*" >> "$WORK/trace"; exit 98 ;;
  esac
}
cmd_upgrade_postgres --yes --skip-space-check
RUN
failures=0
cases=0
# Each case executes the real upgrade function up to the next phase.
run_case() {
  label=$1 mount=$2 pgdata=$3 expected=$4
  MAJOR=${5:-18}
  IMAGE_PGDATA=${6:-/var/lib/postgresql/$MAJOR/docker}
  export MAJOR IMAGE_PGDATA
  cat > "$WORK/compose" <<YAML
services:
  db:
    environment:
      POSTGRES_DB: sure
$pgdata
    image: target-image
$TMPFS
    volumes:
$BEFORE_MOUNT
      - type: volume
        source: postgres-data
        target: $mount
$EXTRA_MOUNT
  web:
    environment:
      PGDATA: /ignored/web/value
    image: sure-image
    tmpfs:
      - /var/lib/postgresql/18/docker:size=1g
    volumes:
      - type: volume
        source: storage
        target: /var/lib/postgresql/ignored-web-mount
volumes:
  postgres-data:
    name: test-data
YAML
  : > "$WORK/trace"
  status=0
  sh "$WORK/run" > "$WORK/output" 2>&1 || status=$?
  cases=$((cases + 1))
  if [ "$expected" = recovery ]; then
    if [ "$status" = 1 ] && grep -q 'an earlier upgrade-postgres run did not finish' "$WORK/output" && grep -q 'restore-saved-data' "$WORK/output" && [ "$(cat "$WORK/trace")" = DATA_PROBE_REACHED ]; then
      printf 'ok - %s\n' "$label"
      return
    fi
  elif [ "$expected" = accept ]; then
    if [ "$status" = 1 ] && grep -q 'needs a Sure version' "$WORK/output" && grep -q OLD_DATA_ACCEPTED "$WORK/trace" && grep -q DATA_PROBE_REACHED "$WORK/trace" && ! grep -q UNEXPECTED_DOCKER "$WORK/trace"; then
      printf 'ok - %s\n' "$label"
      return
    fi
  elif [ "$status" = 1 ] && grep -qF "$expected" "$WORK/output" && grep -q 'No services were stopped and no database data was changed' "$WORK/output" && [ ! -s "$WORK/trace" ]; then
    printf 'ok - %s\n' "$label"
    return
  fi
  printf 'FAIL - %s (exit %s)\n' "$label" "$status"
  cat "$WORK/output" "$WORK/trace"
  failures=$((failures + 1))
}
EXTRA_MOUNT=''
BEFORE_MOUNT=''
TMPFS=''
INCOMPLETE=false
export INCOMPLETE
run_case 'old mount fails before data access' /var/lib/postgresql/data '' 'Keep the same volume'
run_case 'nested target mount is unsupported' /var/lib/postgresql/18/docker '' 'single db data volume'
run_case 'default 18 layout accepts existing 16 data' /var/lib/postgresql '' accept
run_case 'explicit default PGDATA' /var/lib/postgresql '      PGDATA: /var/lib/postgresql/18/docker' accept
run_case 'double-quoted PGDATA' /var/lib/postgresql '      PGDATA: "/var/lib/postgresql/18/docker"' accept
run_case 'single-quoted PGDATA' /var/lib/postgresql "      PGDATA: '/var/lib/postgresql/18/docker'" accept
run_case 'old PGDATA rejected' /var/lib/postgresql '      PGDATA: /var/lib/postgresql/data' 'Remove the PGDATA override'
run_case 'wrong major PGDATA rejected' /var/lib/postgresql '      PGDATA: /var/lib/postgresql/17/docker' 'Remove the PGDATA override'
run_case 'custom PGDATA rejected' /var/lib/postgresql '      PGDATA: /custom/database' 'custom target layouts'
run_case 'explicit empty PGDATA rejected' /var/lib/postgresql '      PGDATA: ""' 'empty PGDATA'
run_case 'null PGDATA rejected' /var/lib/postgresql '      PGDATA: null' 'empty PGDATA'
run_case 'bare PGDATA rejected' /var/lib/postgresql '      PGDATA:' 'empty PGDATA'
run_case 'custom image PGDATA rejected' /var/lib/postgresql '' 'custom target layouts' 18 /custom/database
run_case 'Compose overrides custom image PGDATA' /var/lib/postgresql '      PGDATA: /var/lib/postgresql/18/docker' accept 18 /custom/database
run_case 'future major default accepted' /var/lib/postgresql '' accept 19
run_case 'pre-18 target behavior unchanged' /var/lib/postgresql/data '' accept 17
EXTRA_MOUNT='      - type: volume
        source: extra-data
        target: /var/lib/postgresql/data'
run_case 'overlapping data mounts rejected' /var/lib/postgresql '' 'remove overlapping PostgreSQL mounts'
EXTRA_MOUNT='      - type: bind
        source: /tmp/config
        target: /etc/postgresql'
run_case 'unrelated config mount allowed' /var/lib/postgresql '' accept
EXTRA_MOUNT=''
run_case 'trailing slash mount accepted' /var/lib/postgresql/ '' accept
run_case 'repeated trailing slashes accepted' /var/lib/postgresql/// '' accept
BEFORE_MOUNT='      - type: volume
        source: unrelated
        target: /var/lib/postgresql-backups'
run_case 'selection and validation ignore sibling-prefix mounts' /var/lib/postgresql/ '' accept
BEFORE_MOUNT='      - type: volume
        source: unrelated
        target: /var/lib/postgresql:other'
run_case 'volume targets do not interpret colons as tmpfs options' /var/lib/postgresql '' accept
BEFORE_MOUNT='      - type: volume
        source: postgres-data
        target: /var/lib/postgresql/'
run_case 'normalization still rejects multiple data mounts' /var/lib/postgresql/ '' 'remove overlapping PostgreSQL mounts'
BEFORE_MOUNT=''
for destination in /var/lib/postgresql /var/lib/postgresql/18/docker /var/lib/postgresql/18/docker:size=1g /var/lib/ /var /; do
  TMPFS="    tmpfs:
      - $destination"
  run_case "service tmpfs rejected at $destination" /var/lib/postgresql '' 'tmpfs mounts overlapping PostgreSQL storage'
done
TMPFS='    tmpfs:
      - "/var/lib/postgresql/18/docker/:rw,size=1g"'
run_case 'quoted service tmpfs with options rejected' /var/lib/postgresql '' 'tmpfs mounts overlapping PostgreSQL storage'
TMPFS="    tmpfs:
      - '/var/lib/postgresql/18/docker/:rw,size=1g'"
run_case 'single-quoted tmpfs with options rejected' /var/lib/postgresql '' 'tmpfs mounts overlapping PostgreSQL storage'
TMPFS='    tmpfs:
      - /tmp:rw,size=1g
      - /var/lib/postgresql-backups:size=1g'
run_case 'unrelated service tmpfs allowed' /var/lib/postgresql '' accept
TMPFS=''
EXTRA_MOUNT='      - type: tmpfs
        target: /var/lib/postgresql/18/docker'
run_case 'long-syntax tmpfs rejected without inherited volume source' /var/lib/postgresql '' 'tmpfs mounts overlapping PostgreSQL storage'
EXTRA_MOUNT=''
INCOMPLETE=true
run_case 'invalid mount prevents reading interrupted-upgrade marker' /var/lib/postgresql/data '' 'Keep the same volume'
run_case 'invalid PGDATA prevents reading interrupted-upgrade marker' /var/lib/postgresql '      PGDATA: /var/lib/postgresql/data' 'Remove the PGDATA override'
run_case 'corrected target exposes saved recovery instructions without starting services' /var/lib/postgresql/ '' recovery
printf '%s cases, %s failures\n' "$cases" "$failures"
[ "$failures" -eq 0 ]
