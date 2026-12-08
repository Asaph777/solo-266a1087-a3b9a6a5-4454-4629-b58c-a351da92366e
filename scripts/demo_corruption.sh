#!/usr/bin/env bash
# End-to-end demo for the mid-WAL corruption recovery fix.
#
# Builds an "old volume" whose WAL has VERSIONS records with one corrupt
# middle record (intact header/length, bad payload CRC) and verifies:
#
#   1. first start: the newest *intact* version (VERSIONS) is recovered,
#      not the last good version before the damage;
#   2. station status exposes the corrupt version and its start offset in
#      the quarantined original WAL, and the original file is preserved;
#   3. a new curve can be committed while replay is still running and is
#      queryable immediately with a version above every old version;
#   4. after replay finishes and again after a restart with the same
#      volume, the new curve is still served and the damage info remains;
#   5. timing from first start until the newest intact version is
#      visible, and total bytes held by the data volume before vs after
#      recovery.
#
#   MODE=compose ./scripts/demo_corruption.sh   # docker compose (default)
#   MODE=local   ./scripts/demo_corruption.sh   # plain uvicorn
set -euo pipefail

MODE="${MODE:-compose}"
BASE_URL="${BASE_URL:-http://127.0.0.1:8000}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PYBIN="${PYBIN:-python3}"
PORT="${PORT:-8000}"
VERSIONS="${VERSIONS:-5}"
STATION="${STATION:-st-damaged}"
STAGE_DIR="${STAGE_DIR:-/tmp/dyno-damaged-stage}"
DATA_DIR="${DATA_DIR:-/tmp/dyno-damaged-data}"
PID_FILE="${PID_FILE:-/tmp/dyno-corrupt-api.pid}"
LOG_FILE="${LOG_FILE:-/tmp/dyno-corrupt-api.log}"

# Replay knobs for local mode (compose mode reads docker-compose.yml).
# Delays stay small for the first-start timing measurement; the
# replay-write phase restarts the API with a large per-record delay so
# replay is provably still running while the new curve is committed.
export DYNO_DATA_DIR="$DATA_DIR"
export DYNO_REPLAY_START_DELAY_MS="${DYNO_REPLAY_START_DELAY_MS:-200}"
export DYNO_REPLAY_RECORD_DELAY_MS="${DYNO_REPLAY_RECORD_DELAY_MS:-50}"
SLOW_REPLAY_RECORD_DELAY_MS="${SLOW_REPLAY_RECORD_DELAY_MS:-1500}"
export DYNO_TEST_HOOKS=1

say()  { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
info() { printf '   %s\n' "$*"; }
die()  { printf '\033[31mFAIL: %s\033[0m\n' "$*" >&2; exit 1; }

# ----------------------------------------------------------------- http
wait_health() {
  for _ in $(seq 1 120); do
    if curl -fsS --max-time 2 "$BASE_URL/health" >/dev/null 2>&1; then return 0; fi
    if [ "$MODE" != compose ] && [ -f "$PID_FILE" ] \
       && ! kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
      tail -20 "$LOG_FILE" >&2 || true
      die "local API process exited; log tail above"
    fi
    sleep 0.25
  done
  die "API did not become healthy"
}

get_status() { curl -fsS "$BASE_URL/stations/$STATION/status"; }
get_curves() { curl -fsS "$BASE_URL/stations/$STATION/curves"; }
state_of()   { get_status | jq -r .state; }

wait_ready() {
  local st=""
  for _ in $(seq 1 120); do
    st="$(state_of || true)"
    [ "$st" = ready ] && return 0
    sleep 0.25
  done
  die "timeout waiting for ready (last state: $st)"
}

dir_bytes() {  # total bytes of regular files under a directory tree
  local d="$1"
  [ -d "$d" ] || { echo 0; return; }
  (cd "$d" && find . -type f -printf '%s\n' | awk '{s+=$1} END{print s+0}')
}

# ------------------------------------------------- compose volume helpers
compose_volume() {
  (cd "$ROOT" && docker compose config --volumes | head -1)
}

compose_rm_volume() {
  local vol="$1"
  docker volume rm -f "$vol" >/dev/null 2>&1 || true
}

compose_stage_wal() {  # build image, then copy the generated WAL into the empty volume
  local vol="$1" image
  (cd "$ROOT" && docker compose build)
  image="$(cd "$ROOT" && docker compose config | awk '/image:/{print $2; exit}')"
  docker run --rm -v "$vol:/volume" -v "$STAGE_DIR:/stage:ro" "$image" \
    sh -c 'cp -a /stage/. /volume/ && sync'
}

compose_volume_bytes() {  # total file bytes inside a named volume
  local vol="$1"
  docker run --rm -v "$vol:/volume:ro" busybox \
    sh -c 'find /volume -type f -print0 | xargs -0 wc -c | tail -1 | awk "{print \$1}"'
}

# ------------------------------------------------------------- build WAL
build_damaged_volume() {
  say "build local sample: $STATION WAL, $VERSIONS versions, one corrupt middle record"
  rm -rf "$STAGE_DIR"
  mkdir -p "$STAGE_DIR"
  "$PYBIN" -I "$ROOT/scripts/make_damaged_wal.py" \
    --data-dir "$STAGE_DIR" --station "$STATION" \
    --versions "$VERSIONS" --json-dir "$STAGE_DIR/json" \
    | tee "$STAGE_DIR/build-report.json"
}

# ---------------------------------------------------------------- server
start_compose() {
  local vol
  vol="$(compose_volume)"
  compose_rm_volume "$vol"
  compose_stage_wal "$vol"
  PRE_BYTES="$(compose_volume_bytes "$vol")"
  info "data volume '$vol' bytes before recovery: $PRE_BYTES"
  START_TS="$(date +%s.%N)"
  (cd "$ROOT" && docker compose up -d)
}

start_local() {  # fresh data dir: seed from the staged damaged volume
  rm -rf "$DATA_DIR"
  mkdir -p "$DATA_DIR"
  cp -a "$STAGE_DIR/." "$DATA_DIR/"
  PRE_BYTES="$(dir_bytes "$DATA_DIR")"
  info "data dir bytes before recovery: $PRE_BYTES"
  START_TS="$(date +%s.%N)"
  _launch_local
}

_launch_local() {  # (re)start the uvicorn process against the current data
  (
    cd "$ROOT" || exit 1
    exec nohup "$PYBIN" -m uvicorn app.main:app \
      --host 127.0.0.1 --port "$PORT" >"$LOG_FILE" 2>&1
  ) &
  echo $! >"$PID_FILE"
}

_launch_local_slow_replay() {
  (
    cd "$ROOT" || exit 1
    DYNO_REPLAY_START_DELAY_MS=500 \
    DYNO_REPLAY_RECORD_DELAY_MS="$SLOW_REPLAY_RECORD_DELAY_MS" \
    exec nohup "$PYBIN" -m uvicorn app.main:app \
      --host 127.0.0.1 --port "$PORT" >"$LOG_FILE" 2>&1
  ) &
  echo $! >"$PID_FILE"
}

restart_server() {
  say "restart with the same data volume (no new curve before this point)"
  if [ "$MODE" = compose ]; then
    (cd "$ROOT" && docker compose restart api)
  else
    kill "$(cat "$PID_FILE")" 2>/dev/null || true
    for _ in $(seq 1 40); do
      kill -0 "$(cat "$PID_FILE")" 2>/dev/null || break
      sleep 0.25
    done
    rm -f "$PID_FILE"
    _launch_local  # keep the existing data directory untouched
    wait_health
    return 0
  fi
  wait_health
}

restart_slow_replay() {
  # Recreate with a large per-record replay delay so replay is provably
  # still running when the demo commits a new curve. The override file
  # only changes the replay knobs; everything else comes from the base
  # compose file (image, volume, port, healthcheck).
  if [ "$MODE" = compose ]; then
    local ov="$STAGE_DIR/docker-compose.slow.yml"
    cat >"$ov" <<YAML
services:
  api:
    environment:
      DYNO_REPLAY_START_DELAY_MS: "500"
      DYNO_REPLAY_RECORD_DELAY_MS: "${SLOW_REPLAY_RECORD_DELAY_MS}"
YAML
    (cd "$ROOT" && docker compose -f docker-compose.yml -f "$ov" \
      up -d --force-recreate api)
  else
    kill "$(cat "$PID_FILE")" 2>/dev/null || true
    for _ in $(seq 1 40); do
      kill -0 "$(cat "$PID_FILE")" 2>/dev/null || break
      sleep 0.25
    done
    rm -f "$PID_FILE"
    _launch_local_slow_replay
  fi
  wait_health
}

stop_server() {
  if [ "$MODE" = compose ]; then
    (cd "$ROOT" && docker compose down)
  else
    kill "$(cat "$PID_FILE")" 2>/dev/null || true
    rm -f "$PID_FILE"
  fi
}
# ---------------------------------------------------------------- phases
phase_recover() {
  build_damaged_volume
  say "first start: recover newest intact version from the damaged WAL"
  if [ "$MODE" = compose ]; then start_compose; else start_local; fi
  wait_health

  # The required timing: first start -> newest intact version queryable.
  local got="" END_TS=""
  for _ in $(seq 1 120); do
    got="$(get_curves 2>/dev/null | jq -r .version || true)"
    if [ "$got" = "$VERSIONS" ]; then
      END_TS="$(date +%s.%N)"
      break
    fi
    sleep 0.1
  done
  [ -n "$END_TS" ] || die "newest intact version $VERSIONS never became visible (got '$got')"
  ELAPSED_MS="$(awk "BEGIN{printf \"%.0f\", ($END_TS - $START_TS) * 1000}")"
  [ "$got" = "$VERSIONS" ] \
    || die "expected newest intact version $VERSIONS after recovery, got '$got'"
  info "OK: recovered $STATION version $got (the version after the corrupt one)"
  info "time from first start to newest intact version queryable: ${ELAPSED_MS} ms"

  say "damage must be reported with corrupt version and original offset"
  local status
  status="$(get_status)"
  echo "$status" | jq -c '{state, current_version, wal_max_version: .recovery.wal_max_version,
      corrupt_records: .recovery.corrupt_records,
      corruptions: .recovery.corruptions,
      torn_tail_bytes: .recovery.torn_tail_bytes,
      valid_bytes: .recovery.valid_bytes,
      bytes_read: .recovery.bytes_read}'
  local cver coff reason
  cver="$(echo "$status" | jq -r '.recovery.corrupt_records[0].version')"
  coff="$(echo "$status" | jq -r '.recovery.corrupt_records[0].offset')"
  reason="$(echo "$status" | jq -r '.recovery.corrupt_records[0].reason')"
  local expected_off expected_cver
  expected_off="$(jq -r .corrupt_offset "$STAGE_DIR/build-report.json")"
  expected_cver="$(jq -r .corrupt_version "$STAGE_DIR/build-report.json")"
  [ "$cver" = "$expected_cver" ] || die "corrupt version mismatch: $cver != $expected_cver"
  [ "$coff" = "$expected_off" ] || die "corrupt offset mismatch: $coff != $expected_off"
  [ "$reason" = "crc_mismatch" ] || die "unexpected reason: $reason"
  info "OK: corrupt version $cver starts at byte $coff of the original WAL"

  say "original damaged WAL must be preserved under quarantine"
  if [ "$MODE" = compose ]; then
    local vol; vol="$(compose_volume)"
    docker run --rm -v "$vol:/volume:ro" busybox \
      sh -c 'ls -l /volume/wal /volume/wal/quarantine'
    local qcopies
    qcopies="$(docker run --rm -v "$vol:/volume:ro" busybox \
      sh -c 'ls /volume/wal/quarantine | wc -l')"
    [ "$qcopies" -ge 1 ] || die "no quarantine copy in volume"
    POST_BYTES="$(compose_volume_bytes "$vol")"
  else
    ls -l "$DATA_DIR/wal" "$DATA_DIR/wal/quarantine"
    local qcopies
    qcopies="$(find "$DATA_DIR/wal/quarantine" -maxdepth 1 -name '*.wal' | wc -l)"
    [ "$qcopies" -ge 1 ] || die "no quarantine copy on disk"
    POST_BYTES="$(dir_bytes "$DATA_DIR")"
  fi
  info "data volume bytes after recovery: $POST_BYTES (before: $PRE_BYTES)"
}

phase_replay_write() {
  say "restart with slow replay, then commit a new curve mid-replay"
  restart_slow_replay

  # Pause replay so the commit provably happens *during* replay. Retry
  # through the replay start-delay window.
  local paused=""
  for _ in $(seq 1 120); do
    if curl -fsS -X POST "$BASE_URL/admin/stations/$STATION/replay/pause" \
        >/tmp/dyno-pause.json 2>/dev/null; then
      paused="$(jq -r .paused </tmp/dyno-pause.json)"
      break
    fi
    sleep 0.25
  done
  local st; st="$(state_of || true)"
  info "state before commit: $st (paused=$paused)"
  [ "$st" = recovering ] || die "commit must be tested while replay is in progress"

  local new_v
  new_v="$(curl -fsS -X POST "$BASE_URL/stations/$STATION/curves" \
      -H 'Content-Type: application/json' \
      --data-binary "@$STAGE_DIR/json/$STATION-v1.json" | jq -r .version)"
  local expected_new=$((VERSIONS + 1))
  [ "$new_v" = "$expected_new" ] \
    || die "new version must be $expected_new (above all old versions), got $new_v"
  info "OK: committed during replay -> version $new_v"

  local visible
  visible="$(get_curves | jq -c '{version, state}')"
  echo "$visible"
  [ "$(echo "$visible" | jq -r .version)" = "$expected_new" ] \
    || die "new curve not immediately queryable"
  info "OK: new curve queryable immediately after fsync confirmation"

  say "resume replay: old records must not roll the new curve back"
  curl -fsS -X POST "$BASE_URL/admin/stations/$STATION/replay/resume" \
    | jq -c '{state, paused}' || true
  wait_ready
  local final_v; final_v="$(get_curves | jq -r .version)"
  [ "$final_v" = "$expected_new" ] || die "rolled back after replay: $final_v"
  info "OK: after replay finished $STATION stays at version $final_v"
  get_status | jq -c '{state, current_version,
      applied: .recovery.records_applied, skipped: .recovery.records_skipped,
      corruptions: .recovery.corruptions}'
}

phase_restart() {
  restart_server
  wait_ready
  local v; v="$(get_curves | jq -r .version)"
  [ "$v" = "$((VERSIONS + 1))" ] || die "after restart expected $((VERSIONS + 1)), got $v"
  info "OK: after restart with original volume, new curve still served (version $v)"

  say "damage info survives the restart (persistent sidecar)"
  local status; status="$(get_status)"
  echo "$status" | jq -c '{state, current_version,
      corrupt_records: .recovery.corrupt_records,
      corruptions: .recovery.corruptions}'
  local cver coff
  cver="$(echo "$status" | jq -r '.recovery.corruptions[0].corrupt_records[0].version')"
  coff="$(echo "$status" | jq -r '.recovery.corruptions[0].corrupt_records[0].offset')"
  [ "$cver" = "$(jq -r .corrupt_version "$STAGE_DIR/build-report.json")" ] \
    || die "sidecar lost corrupt version"
  [ -n "$coff" ] && [ "$coff" != null ] || die "sidecar lost corrupt offset"
  info "OK: corrupt version $cver at original offset $coff still queryable"

  if [ "$MODE" = compose ]; then
    POST_BYTES="$(compose_volume_bytes "$(compose_volume)")"
  else
    POST_BYTES="$(dir_bytes "$DATA_DIR")"
  fi
}

main() {
  trap stop_server EXIT
  phase_recover
  phase_replay_write
  phase_restart
  say "SUMMARY ($MODE, versions=$VERSIONS)"
  info "first-start -> newest intact version visible: ${ELAPSED_MS} ms"
  info "data volume total bytes  before recovery: $PRE_BYTES"
  info "data volume total bytes   after recovery: $POST_BYTES"
  say "corruption recovery demo passed"
}

main "$@"
