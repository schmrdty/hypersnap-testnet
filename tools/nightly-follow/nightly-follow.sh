#!/usr/bin/env bash
# nightly-follow: keep a host's Hypersnap testnet nodes on the newest upstream nightly,
# one node at a time. Run by nightly-follow.timer; safe to run by hand.
#
# Why one at a time: the testnet halts whenever fewer than two thirds of its validators sign,
# and with fewer than four validators that is any one of them. Recreating them in turn, each only after
# the previous one is back at the tip and the chain has moved, keeps the halt to the minute a
# single validator needs to restart. List read nodes first in NODES so a bad nightly shows up
# on a node whose failure does not stop the chain.
#
# What it does per run:
#   1. Takes a lock, so two runs never overlap.
#   2. Pulls IMAGE. If every node already runs the pulled image, exits (the usual case).
#   3. Refuses to start while the chain is not moving or a node is not answering: an upgrade
#      during a halt cannot be judged and can make the halt worse.
#   4. For each node in NODES order whose container runs an older image: saves the container's
#      whole log to LOG_ARCHIVE (a recreate deletes it, see below), then recreates it with
#      `docker compose up -d --pull never`, then waits up to NODE_TIMEOUT seconds until the
#      container is running, it answers with a version, its shards are within TOLERANCE blocks
#      of the highest node, and the chain tip has moved at least 5 blocks past where it stood
#      before the recreate. A panic in its log fails the node at once.
#   5. On failure: puts that node back on the image it ran before, stops (later nodes keep
#      their image), records the bad image id in STATE_DIR so the next runs skip it until a
#      newer nightly is pulled, and exits non-zero so the systemd unit shows failed.
#
# Why the log archive: Docker deletes a container's log together with the container, so every
# recreate wipes that node's history, however high the compose log limits are. On 2026-12-05 the
# start of a shard 1 slowdown was gone before anyone looked (docs/incident-2026-12-05-shard1.md).
# Each archive file holds one container's life, from its creation to its recreate.
#
# Configuration: /etc/default/nightly-follow (see nightly-follow.env.example).
#   NODES="project:/path/to/docker-compose.yml:api_port ..."  in upgrade order, read nodes first
#   IMAGE  default farcasterorg/hypersnap:nightly-latest (must match the compose files' image)
#   NODE_TIMEOUT default 300, TOLERANCE default 5, STATE_DIR default /var/lib/nightly-follow
#   LOG_ARCHIVE default /var/log/hypersnap-archive, LOG_KEEP_DAYS default 14
#
# Usage:
#   nightly-follow.sh            pull and upgrade what is behind
#   nightly-follow.sh check      read-only: pull nothing, print each node's image, version and heights
#   FORCE=1 NODES="..." nightly-follow.sh
#                                recreate the listed nodes even when current (to exercise the path
#                                on a read node; never needed in operation)
set -euo pipefail

CONF="${NIGHTLY_FOLLOW_CONF:-/etc/default/nightly-follow}"
# A NODES given on the command line wins over the file (for FORCE runs on one node).
CLI_NODES="${NODES:-}"
# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"
[ -n "$CLI_NODES" ] && NODES="$CLI_NODES"
IMAGE="${IMAGE:-farcasterorg/hypersnap:nightly-latest}"
NODE_TIMEOUT="${NODE_TIMEOUT:-300}"
TOLERANCE="${TOLERANCE:-5}"
STATE_DIR="${STATE_DIR:-/var/lib/nightly-follow}"
FORCE="${FORCE:-0}"
LOG_ARCHIVE="${LOG_ARCHIVE:-/var/log/hypersnap-archive}"
LOG_KEEP_DAYS="${LOG_KEEP_DAYS:-14}"
: "${NODES:?set NODES in $CONF: project:compose_file:api_port entries, read nodes first}"

log() { echo "[nightly-follow] $*"; }

proj() { echo "${1%%:*}"; }
file() { local r="${1#*:}"; echo "${r%:*}"; }
port() { echo "${1##*:}"; }
container() { docker compose -p "$(proj "$1")" -f "$(file "$1")" ps -q hypersnap 2>/dev/null | head -1; }
image_of() { local c; c="$(container "$1")"; [ -n "$c" ] && docker inspect -f '{{.Image}}' "$c" 2>/dev/null || true; }

# "version h0 h1 h2" sorted by shard id, or nothing when the node does not answer.
info() {
  curl -s -m 5 "http://127.0.0.1:$(port "$1")/v1/info" 2>/dev/null | python3 -I -c '
import json, sys
try:
    d = json.load(sys.stdin)
    hs = [s["maxHeight"] for s in sorted(d["shardInfos"], key=lambda s: s["shardId"])]
    v = d.get("version") or ""
    if v and hs: print(v, *hs)
except Exception:
    pass' 2>/dev/null || true
}
lowest() { local r; r="$(info "$1")"; [ -n "$r" ] || { echo 0; return; }; echo "$r" | cut -d' ' -f2- | tr ' ' '\n' | sort -n | head -1; }
tip() { local n m t=0; for n in $NODES; do m="$(lowest "$n")"; [ "$m" -gt "$t" ] && t="$m"; done; echo "$t"; }

# True when every shard of $1 is within TOLERANCE of the highest node on that shard.
at_tip() {
  local mine n other i best h
  mine="$(info "$1")"; [ -n "$mine" ] || return 1
  for i in 2 3 4; do
    h="$(echo "$mine" | cut -d' ' -f"$i")"; [ -n "$h" ] || continue
    best="$h"
    for n in $NODES; do
      other="$(info "$n" | cut -d' ' -f"$i")"
      [ -n "$other" ] && [ "$other" -gt "$best" ] && best="$other"
    done
    [ $(( best - h )) -le "$TOLERANCE" ] || return 1
  done
}

# Save node $1's whole container log, gzipped, before a recreate deletes it, then delete archive
# files older than LOG_KEEP_DAYS. nice keeps gzip from competing with the validators on this host.
# A failed save is logged and does not block the upgrade: a stale node is worse than a lost log.
archive_logs() {
  local n="$1" c d f
  c="$(container "$n")"; [ -n "$c" ] || return 0
  d="$LOG_ARCHIVE/$(proj "$n")"; f="$d/$(date -u +%Y%m%dT%H%M%SZ)-${c:0:12}.log.gz"
  mkdir -p "$d"
  if docker logs "$c" 2>&1 | nice -n 19 gzip > "$f"; then
    log "$(proj "$n"): log saved to $f ($(du -h "$f" | cut -f1))"
  else
    log "$(proj "$n"): saving the log failed; continuing"
  fi
  find "$d" -name '*.log.gz' -mtime +"$LOG_KEEP_DAYS" -delete 2>/dev/null || true
}

check() {
  local n
  for n in $NODES; do
    printf '%s image %s info %s\n' "$(proj "$n")" "$(image_of "$n" | cut -c8-19)" "$(info "$n" || true)"
  done
  log "pulled $IMAGE locally: $(docker image inspect -f '{{.Id}}' "$IMAGE" 2>/dev/null | cut -c8-19)"
}

# Wait until node $1 is healthy after a recreate started at $2 (RFC 3339) with chain tip $3.
wait_healthy() {
  local n="$1" since="$2" tip0="$3" left="$NODE_TIMEOUT" c p
  while [ "$left" -gt 0 ]; do
    sleep 5 # the node opens its database and rejoins the mesh here
    left=$(( left - 5 ))
    c="$(container "$n")"
    [ -n "$c" ] && [ "$(docker inspect -f '{{.State.Status}}' "$c" 2>/dev/null)" = "running" ] || { log "$(proj "$n"): container not running"; return 1; }
    p="$(docker logs --since "$since" "$c" 2>&1 | grep -iE 'panicked|panic:' | head -3 || true)"
    [ -z "$p" ] || { log "$(proj "$n"): panic in log: $(echo "$p" | cut -c1-300)"; return 1; }
    [ -n "$(info "$n")" ] || continue
    at_tip "$n" || continue
    [ "$(tip)" -ge $(( tip0 + 5 )) ] || continue
    return 0
  done
  log "$(proj "$n"): not healthy after ${NODE_TIMEOUT}s (info: $(info "$n" || true); tip $(tip), was $tip0)"
  return 1
}

main() {
  if [ "${1:-}" = "check" ]; then check; return 0; fi

  mkdir -p "$STATE_DIR"
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || { log "another run holds the lock; exiting"; return 0; }

  docker pull -q "$IMAGE" >/dev/null
  local new n old v0 tip0 since behind=0 h1 h2 recreate
  new="$(docker image inspect -f '{{.Id}}' "$IMAGE")"

  if [ -f "$STATE_DIR/held-${new#sha256:}" ] && [ "$FORCE" != 1 ]; then
    log "image ${new:7:12} failed on this host before (held-${new:7:12}); waiting for a newer nightly"
    return 0
  fi
  for n in $NODES; do [ "$(image_of "$n")" = "$new" ] || behind=1; done
  if [ "$behind" = 0 ] && [ "$FORCE" != 1 ]; then return 0; fi

  # Preconditions: every node answers and the chain moves.
  for n in $NODES; do [ -n "$(info "$n")" ] || { log "$(proj "$n") is not answering; not upgrading during an outage"; return 1; }; done
  h1="$(tip)"; sleep 10 # one sample apart: 1 s blocks give about 10
  h2="$(tip)"
  [ "$h2" -gt "$h1" ] || { log "chain tip did not move in 10 s ($h1 -> $h2); not upgrading during a halt"; return 1; }

  log "upgrading to $IMAGE ${new:7:12}"
  for n in $NODES; do
    old="$(image_of "$n")"
    if [ "$old" = "$new" ] && [ "$FORCE" != 1 ]; then continue; fi
    v0="$(info "$n" | cut -d' ' -f1)"
    tip0="$(tip)"
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    log "$(proj "$n"): version $v0 image ${old:7:12} -> ${new:7:12}, chain tip $tip0"
    # FORCE: compose skips a recreate when image and config are unchanged, so ask for one.
    if [ "$FORCE" = 1 ]; then recreate="--force-recreate"; else recreate=""; fi
    archive_logs "$n"
    # shellcheck disable=SC2086
    docker compose -p "$(proj "$n")" -f "$(file "$n")" up -d --pull never $recreate hypersnap >/dev/null 2>&1
    if wait_healthy "$n" "$since" "$tip0"; then
      log "$(proj "$n"): now version $(info "$n" | cut -d' ' -f1), at the tip"
      continue
    fi
    # Roll this node back: point the tag at the old image for the recreate, then restore it.
    log "$(proj "$n"): FAILED on ${new:7:12}; rolling back to ${old:7:12} and stopping"
    : > "$STATE_DIR/held-${new#sha256:}"
    if [ -n "$old" ]; then
      docker tag "$old" "$IMAGE"
      archive_logs "$n"
      docker compose -p "$(proj "$n")" -f "$(file "$n")" up -d --pull never --force-recreate hypersnap >/dev/null 2>&1 || true
      docker tag "$new" "$IMAGE"
      wait_healthy "$n" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$(tip)" && log "$(proj "$n"): back on ${old:7:12}" || log "$(proj "$n"): STILL UNHEALTHY after rollback; needs a person"
    fi
    return 1
  done
  log "done: every node on ${new:7:12}"
}

main "$@"
