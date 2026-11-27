#!/usr/bin/env bash
# Fault scenarios on a local Hypersnap chain: N validators (default 4) on one machine, then
# scripted faults, with a pass or fail exit code. This is the part a clean devnet never
# exercises: a validator that falls behind, comes back, and takes proposer turns while it
# is still replaying.
#
# Why this exists: on 2026-11-21 mainnet validators lost one shard's engine at a time to a
# panic in the propose path (engine.rs:491, "post-fork block events must be consecutive").
# The consensus actor survived and kept voting nil, so one bad proposer turn removed a vote
# until the operator restarted. Two operators' logs showed it on a node at the tip and on a
# node replaying after downtime. A four-node devnet that only starts and runs clean cannot
# reach that state; a stop, wait, start scenario can.
#
# What it has and has not reproduced (2026-11-22, image 0.17.17): a validator stopped for ten
# minutes and restarted into a backlog of 247 fork block events caught up and held the tip
# with no panic, although it built 218 proposals from its mempool while behind. The mainnet
# cases differed in one way this script cannot create by stopping a node: one data shard was
# behind while the block shard was current. A smaller validator set for shard 1 alone was
# tried as a way to halt one shard; the node did not honour it (a validator left out of
# shard 1's entry still signed shard 1 blocks), so that option was removed. The scenario is
# kept as a regression check for recovery, and as the place to add the real trigger once
# upstream names it.
#
# Why four validators: quorum is more than two thirds, so 3 of 4 keep the chain moving
# while one is stopped. With two, stopping one halts everything.
#
# Everything stays on this machine: private bridge network with fixed
# addresses, no bootstrap peers outside it, fnames and chain RPC off, gossip not published,
# HTTP on loopback only. The only outbound traffic is the image pull. State lives in
# .faultnet/ at the repo root (gitignored).
#
# Usage, from the repo root:
#   tools/faultnet/faultnet.sh up                       generate keys and files, start all validators
#   tools/faultnet/faultnet.sh status                   heights and delays of every validator
#   tools/faultnet/faultnet.sh wait                     block until every validator's heights grow, or 180 s
#   tools/faultnet/faultnet.sh lag [node] [down] [watch]  stop one validator for <down> seconds (default v3, 600),
#                                        start it, watch <watch> seconds (default 600). Fails on a
#                                        panic in any node, a shard that stops advancing on the
#                                        others, or the node not reaching the tip in time
#   tools/faultnet/faultnet.sh upgrade [image] [sec]    move the running validators to <image> (default :latest) one at a
#                                        time: recreate one, wait up to <sec> seconds (default 300) for it to
#                                        report a new version, reach the tip, and for every node's heights to
#                                        grow, then the next. Fails on a panic, an exit, or a chain that does
#                                        not resume. Start the chain on the old image first:
#                                        HYPERSNAP_IMAGE=farcasterorg/hypersnap:0.17.15 faultnet.sh up
#   tools/faultnet/faultnet.sh ci-upgrade               reset, up on FAULT_FROM_IMAGE, wait, upgrade to FAULT_TO_IMAGE
#                                        (default :latest), then down. FAULTNET_VALIDATORS=2 rehearses a
#                                        two-validator set, where the chain halts during each recreate and
#                                        must resume after it
#   tools/faultnet/faultnet.sh panics                   panic lines from every node's log, with the lines before
#   tools/faultnet/faultnet.sh ci                       up, wait, lag with FAULT_DOWN_SEC / FAULT_WATCH_SEC, then down
#   tools/faultnet/faultnet.sh logs [node] [args]       docker compose logs for one node
#   tools/faultnet/faultnet.sh down                     stop and remove containers, keep keys and data
#   tools/faultnet/faultnet.sh reset                    down, then delete .faultnet entirely
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
D="$ROOT/.faultnet"
PROJECT="hs-faultnet"
IMAGE="${HYPERSNAP_IMAGE:-farcasterorg/hypersnap:latest}"
N="${FAULTNET_VALIDATORS:-4}"
TOLERANCE=5 # blocks a node may trail the tip and still count as caught up

ip_of() { echo "10.78.0.$((10 + $1))"; }
api_of() { echo $((15381 + 1000 * $1)); }
nodes() { for i in $(seq 0 $((N - 1))); do echo "v$i"; done; }
# A node's image: the one `upgrade` moved it to (kept in .faultnet/image-<node>), or the default.
image_of() { [ -f "$D/image-$1" ] && cat "$D/image-$1" || echo "$IMAGE"; }
idx() { echo "${1#v}"; }

need() { command -v "$1" >/dev/null 2>&1 || { echo "missing: $1" >&2; exit 1; }; }
dc() { docker compose -p "$PROJECT" -f "$D/docker-compose.yml" "$@"; }
info() { curl -s -m 5 "127.0.0.1:$1/v1/info"; }
# "h0 h1 h2" for shards 0 1 2, or nothing when the node does not answer.
heights() { info "$(api_of "$(idx "$1")")" 2>/dev/null | python3 -c 'import sys,json; d=json.load(sys.stdin); print(" ".join(str(s["maxHeight"]) for s in sorted(d["shardInfos"], key=lambda s: s["shardId"])))' 2>/dev/null || true; }
minh() { local h; h="$(heights "$1")"; [ -n "$h" ] && echo "$h" | tr ' ' '\n' | sort -n | head -n 1 || echo 0; }

keygen() { # $1 = name; writes $D/$1.pem and $D/$1.priv (both mode 600)
  umask 077
  openssl genpkey -algorithm ed25519 -out "$D/$1.pem"
  openssl pkey -in "$D/$1.pem" -text -noout | awk '/priv:/{f=1;next}/pub:/{f=0} f{p=p $0} END{gsub(/[: ]/,"",p);print p}' > "$D/$1.priv"
}
pubkey() { openssl pkey -in "$D/$1.pem" -text -noout | awk '/pub:/{f=1;next} f{p=p $0} END{gsub(/[: ]/,"",p);print p}'; }

ensure_keys() {
  local n
  for n in $(nodes); do [ -f "$D/$n.pem" ] || keygen "$n"; done
  umask 077
  for n in $(nodes); do echo "KEY_$n=$(cat "$D/$n.priv")"; done > "$D/.env"
}

peers_of() { # every other validator, comma separated
  local me="$1" out="" i
  for i in $(seq 0 $((N - 1))); do
    [ "v$i" = "$me" ] && continue
    out="${out:+$out,}/ip4/$(ip_of "$i")/udp/3382/quic-v1"
  done
  echo "$out"
}

node_service() { # $1 = name
  local n="$1" i; i="$(idx "$1")"
  cat <<SVC
  $n:
    image: $(image_of "$n")
    init: true
    # No restart policy on purpose: a node that exits must stay exited so the scenario sees it.
    environment:
      RUST_BACKTRACE: "1"
      KEY: "\${KEY_$n}"
      HYPERSNAP_CONFIG: |
        rpc_address="0.0.0.0:3383"
        http_address="0.0.0.0:3381"
        rocksdb_dir=".rocks.devnet"
        fc_network="Testnet"

        [statsd]
        prefix="hypersnap-faultnet"
        addr="statsd:8125"
        use_tags=true

        [fnames]
        disable = true

        [gossip]
        address="/ip4/0.0.0.0/udp/3382/quic-v1"
        announce_address="/ip4/$(ip_of "$i")/udp/3382/quic-v1"
        bootstrap_peers = "$(peers_of "$n")"

        [consensus]
        private_key = "__KEY__"
        shard_ids = [1,2]
        num_shards = 2

        [hyper]
        enabled = true

        [api]
        enabled = false

        [snapshot]
        load_db_from_snapshot=false
    entrypoint:
      - "/bin/bash"
      - "-c"
      - 'set -euo pipefail; printf "%s\n" "\$\$HYPERSNAP_CONFIG" | sed "s/__KEY__/\$\$KEY/" > config.toml; unset HYPERSNAP_CONFIG KEY; cat /app/validators.toml >> config.toml; exec "\$\$0" "\$\$@"'
    command: [ "./hypersnap", "--config-path", "config.toml" ]
    depends_on:
      statsd:
        condition: service_started
    ports:
      - "127.0.0.1:$(api_of "$i"):3381/tcp"
    volumes:
      - ./rocks-$n:/app/.rocks.devnet
      - ./validators.faultnet.toml:/app/validators.toml:ro
    networks:
      faultnet:
        ipv4_address: $(ip_of "$i")
    # Same open-files limit as the testnet compose files (upstream d78a667), so a rehearsal
    # runs the node under the limits it gets in production.
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
SVC
}

render() {
  local n
  umask 022
  {
    echo "# Generated by faultnet.sh: local $N-validator genesis. Same shape as validators.testnet.toml."
    echo "[[consensus.validator_sets]]"
    echo "effective_at = 0"
    echo "shard_ids = [ 0, 1, 2 ]"
    echo "validator_public_keys = ["
    for n in $(nodes); do echo "  \"$(pubkey "$n")\","; done
    echo "]"
    cat <<'TOML'

[gossip.topic_cutovers]
"0" = 0
"1" = 0
"2" = 0

[consensus.native_registration.activation_heights]
"0" = 0
"1" = 0
"2" = 0

[consensus.native_registration.api_activation_heights]
"1" = 0
"2" = 0
TOML
  } > "$D/validators.faultnet.toml"
  {
    echo "# Generated by faultnet.sh. $N validators on a private bridge network; only HTTP reaches the host, on loopback."
    echo "services:"
    for n in $(nodes); do node_service "$n"; echo; done
    cat <<'TAIL'
  statsd:
    image: graphiteapp/graphite-statsd:1.1.10-5
    networks:
      faultnet: {}

networks:
  faultnet:
    driver: bridge
    ipam:
      config:
        - subnet: 10.78.0.0/24
TAIL
  } > "$D/docker-compose.yml"
}

status() {
  local n h
  for n in $(nodes); do
    h="$(info "$(api_of "$(idx "$n")")" 2>/dev/null | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("version"), " ".join("s%d=%d(%ds)" % (s["shardId"], s["maxHeight"], s["blockDelay"]) for s in sorted(d["shardInfos"], key=lambda s: s["shardId"])))' 2>/dev/null || true)"
    echo "$n ${h:-not answering}  [$(docker inspect --format '{{.State.Status}}' "$PROJECT-$n-1" 2>/dev/null || echo absent)]"
  done
}

# Panic lines from one node since a time, with the two lines before each. Empty when none.
panics_of() { dc logs --no-log-prefix --since "$2" "$1" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -a -B2 -A1 "panicked at" || true; }

wait_flow() { # every validator's lowest shard height must grow by 3
  local n start now ok
  declare -A s0
  for n in $(nodes); do s0[$n]="$(minh "$n")"; done
  for _ in $(seq 1 90); do
    ok=1
    for n in $(nodes); do now="$(minh "$n")"; [ "$now" -ge $(( ${s0[$n]} + 3 )) ] && [ "$now" -ge 3 ] || ok=0; done
    [ "$ok" = 1 ] && { echo "blocks flowing on all $N validators"; return 0; }
    sleep 2 # waits for the validators to find each other and commit blocks
  done
  echo "no height growth on every validator within 180 s" >&2; status >&2; return 1
}

lag() { # $1 node, $2 seconds down, $3 seconds to watch after the start
  local victim="${1:-v$((N - 1))}" down="${2:-600}" watch="${3:-600}" ref n t0 started before after p left h r i lagged
  ref="v0"; [ "$victim" = "v0" ] && ref="v1"
  t0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  before="$(heights "$ref")"
  echo "[$(date -u +%H:%M:%S)] stopping $victim for ${down}s; the other $((N - 1)) of $N must keep producing (reference $ref at: $before)"
  dc stop "$victim" >/dev/null
  left="$down"
  while [ "$left" -gt 0 ]; do
    sleep $(( left < 60 ? left : 60 )) # the outage the scenario is about
    left=$(( left - 60 ))
    after="$(heights "$ref")"
    [ -n "$after" ] || { echo "FAIL: $ref stopped answering while $victim was down" >&2; return 1; }
    echo "[$(date -u +%H:%M:%S)] $ref at: $after"
  done
  [ "$(echo "$after" | awk '{print $1+$2+$3}')" -gt "$(echo "$before" | awk '{print $1+$2+$3}')" ] || { echo "FAIL: the chain did not advance with $victim down" >&2; return 1; }
  for i in 1 2 3; do
    [ "$(echo "$after" | cut -d' ' -f"$i")" -gt "$(echo "$before" | cut -d' ' -f"$i")" ] || { echo "FAIL: shard $((i - 1)) did not advance with $victim down ($before -> $after)" >&2; return 1; }
  done
  started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  # The stopped node logs a panic of its own while shutting down ("Block decision tx is
  # closed", mempool.rs, seen on 0.17.17): its mempool task outlives the consensus actor by a
  # moment. That is noise for this scenario, so the victim's log is read from its start and
  # the other nodes' logs from the stop.
  since_for() { [ "$1" = "$victim" ] && echo "$started" || echo "$t0"; }
  echo "[$(date -u +%H:%M:%S)] starting $victim; it is about $(( $(echo "$after" | cut -d' ' -f1) - $(echo "$before" | cut -d' ' -f1) )) shard 0 blocks behind"
  dc start "$victim" >/dev/null
  left="$watch"
  while [ "$left" -gt 0 ]; do
    sleep 10 # replay and proposer turns happen here
    left=$(( left - 10 ))
    for n in $(nodes); do
      p="$(panics_of "$n" "$(since_for "$n")")"
      if [ -n "$p" ]; then
        echo "FAIL: panic on $n after $victim was restarted:" >&2; echo "$p" | cut -c1-300 >&2
        echo "--- state ---" >&2; status >&2; return 1
      fi
    done
    [ "$(docker inspect --format '{{.State.Status}}' "$PROJECT-$victim-1" 2>/dev/null)" = "running" ] || { echo "FAIL: $victim exited after the restart" >&2; dc logs --tail 20 "$victim" >&2; return 1; }
    h="$(heights "$victim")"; r="$(heights "$ref")"
    [ -n "$h" ] && [ -n "$r" ] || continue
    lagged=0
    for i in 1 2 3; do [ $(( $(echo "$r" | cut -d' ' -f"$i") - $(echo "$h" | cut -d' ' -f"$i") )) -le "$TOLERANCE" ] || lagged=1; done
    if [ "$lagged" = 0 ]; then
      # At the tip is not enough: the node must keep up through a few more proposer turns.
      sleep 40 # N proposer rotations at one block a second, several times over
      for n in $(nodes); do
        p="$(panics_of "$n" "$(since_for "$n")")"
        [ -z "$p" ] || { echo "FAIL: panic on $n after $victim reached the tip:" >&2; echo "$p" | cut -c1-300 >&2; return 1; }
      done
      h="$(heights "$victim")"; r="$(heights "$ref")"
      for i in 1 2 3; do [ $(( $(echo "$r" | cut -d' ' -f"$i") - $(echo "$h" | cut -d' ' -f"$i") )) -le "$TOLERANCE" ] || { echo "FAIL: $victim fell behind again on shard $((i - 1)) ($h vs $r)" >&2; return 1; }; done
      echo "[$(date -u +%H:%M:%S)] PASS: $victim caught up ($h) and held the tip; no panic on it since its start or on the others since the stop"
      return 0
    fi
    echo "[$(date -u +%H:%M:%S)] $victim at: $h   $ref at: $r"
  done
  echo "FAIL: $victim did not reach the tip within ${watch}s ($h vs $r)" >&2
  echo "--- last shard lines on $victim ---" >&2
  dc logs --no-log-prefix --tail 400 "$victim" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | grep -a "WARN\|ERROR" | sed -E 's/^[0-9T:.Z-]+ +//; s/[0-9]{4,}/N/g' | cut -c1-160 | sort | uniq -c | sort -rn | head -8 >&2
  return 1
}

version_of() { info "$(api_of "$(idx "$1")")" 2>/dev/null | python3 -c 'import sys,json; print(json.load(sys.stdin).get("version") or "")' 2>/dev/null || true; }

# Rolling upgrade: the procedure an operator runs on a live set, on a throwaway chain. Each
# validator is recreated on the new image over the database the old image wrote. With four
# validators the other three keep producing; with two the chain halts during each recreate,
# which is the live testnet's case while its set has two keys, and must resume afterwards.
upgrade() { # $1 image to move to, $2 seconds allowed per node
  local to="${1:-farcasterorg/hypersnap:latest}" per="${2:-300}" n o ref t0 started was v0 v1 tip0 m left ok lagged h r i p
  t0="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  docker pull -q "$to" >/dev/null
  for n in $(nodes); do
    ref="v0"; [ "$n" = "v0" ] && ref="v1"
    was="$(image_of "$n")"; v0="$(version_of "$n")"
    [ -n "$v0" ] || { echo "FAIL: $n was not answering before its upgrade" >&2; status >&2; return 1; }
    tip0=0; for o in $(nodes); do m="$(minh "$o")"; [ "$m" -gt "$tip0" ] && tip0="$m"; done
    echo "$to" > "$D/image-$n"; render
    started="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    echo "[$(date -u +%H:%M:%S)] $n: version $v0 on $was, recreating it on $to (highest lowest-shard height $tip0)"
    dc up -d --no-deps "$n" >/dev/null 2>&1
    left="$per"; ok=0
    while [ "$left" -gt 0 ]; do
      sleep 5 # the new image opens the old database and rejoins here
      left=$(( left - 5 ))
      [ "$(docker inspect --format '{{.State.Status}}' "$PROJECT-$n-1" 2>/dev/null)" = "running" ] || { echo "FAIL: $n exited after being recreated on $to" >&2; dc logs --no-log-prefix --tail 30 "$n" >&2; return 1; }
      for o in $(nodes); do
        # A recreated container has a new log, so every node is read from the start of the run.
        p="$(panics_of "$o" "$t0")"
        [ -z "$p" ] || { echo "FAIL: panic on $o during the upgrade of $n:" >&2; echo "$p" | cut -c1-300 >&2; status >&2; return 1; }
      done
      v1="$(version_of "$n")"; h="$(heights "$n")"; r="$(heights "$ref")"
      [ -n "$v1" ] && [ -n "$h" ] && [ -n "$r" ] || continue
      lagged=0
      for i in 1 2 3; do [ $(( $(echo "$r" | cut -d' ' -f"$i") - $(echo "$h" | cut -d' ' -f"$i") )) -le "$TOLERANCE" ] || lagged=1; done
      for o in $(nodes); do [ "$(minh "$o")" -ge $(( tip0 + 5 )) ] || lagged=1; done
      [ "$lagged" = 0 ] && { ok=1; break; }
    done
    [ "$ok" = 1 ] || { echo "FAIL: after ${per}s $n is not at the tip, or the chain did not move 5 blocks past $tip0 ($n at: ${h:-no answer}, $ref at: ${r:-no answer})" >&2; status >&2; return 1; }
    [ "$was" = "$to" ] || [ "$v1" != "$v0" ] || { echo "FAIL: $n still reports version $v0 after moving from $was to $to" >&2; return 1; }
    echo "[$(date -u +%H:%M:%S)] $n: now version $v1, at $h, every node past $(( tip0 + 5 ))"
  done
  sleep 30 # a few full proposer rotations with every validator on the new image
  for o in $(nodes); do
    p="$(panics_of "$o" "$t0")"
    [ -z "$p" ] || { echo "FAIL: panic on $o after the last upgrade:" >&2; echo "$p" | cut -c1-300 >&2; return 1; }
  done
  wait_flow >/dev/null || { echo "FAIL: blocks stopped after the last upgrade" >&2; status >&2; return 1; }
  echo "[$(date -u +%H:%M:%S)] PASS: all $N validators moved to $to one at a time; blocks flowing, no panic"
}

case "${1:-}" in
  up)
    need docker; need openssl; need curl; need python3
    docker compose version >/dev/null 2>&1 || { echo "missing: docker compose plugin" >&2; exit 1; }
    [ "$N" -ge 2 ] || { echo "FAULTNET_VALIDATORS must be 2 or more" >&2; exit 1; }
    mkdir -p "$D"
    ensure_keys
    # Record the image each node starts on, so a later `upgrade` in another shell knows what it moved from.
    for n in $(nodes); do [ -f "$D/image-$n" ] || echo "$IMAGE" > "$D/image-$n"; done
    render
    dc up -d
    echo "started $N validators. API on loopback: $(for n in $(nodes); do printf '%s http://127.0.0.1:%s  ' "$n" "$(api_of "$(idx "$n")")"; done)"
    ;;
  status) status ;;
  wait) wait_flow ;;
  lag)
    [ "$N" -ge 4 ] || { echo "lag needs FAULTNET_VALIDATORS of 4 or more: with fewer, stopping one validator halts the chain" >&2; exit 1; }
    lag "${2:-}" "${3:-}" "${4:-}" ;;
  upgrade) upgrade "${2:-}" "${3:-}" ;;
  ci-upgrade)
    : "${FAULT_FROM_IMAGE:?set FAULT_FROM_IMAGE to the image the chain starts on, for example farcasterorg/hypersnap:0.17.15}"
    "$0" reset >/dev/null 2>&1 || true
    HYPERSNAP_IMAGE="$FAULT_FROM_IMAGE" "$0" up && "$0" wait && rc=0 && { "$0" upgrade "${FAULT_TO_IMAGE:-farcasterorg/hypersnap:latest}" "${FAULT_UPGRADE_SEC:-300}" || rc=$?; }
    "$0" status || true
    "$0" down >/dev/null 2>&1 || true
    exit "${rc:-1}"
    ;;
  panics) for n in $(nodes); do p="$(panics_of "$n" "1970-01-01T00:00:00Z")"; [ -z "$p" ] && echo "$n: none" || { echo "$n:"; echo "$p" | cut -c1-300; }; done ;;
  ci)
    "$0" up && "$0" wait && rc=0 && { "$0" lag "" "${FAULT_DOWN_SEC:-600}" "${FAULT_WATCH_SEC:-600}" || rc=$?; }
    "$0" status || true
    "$0" down >/dev/null 2>&1 || true
    exit "${rc:-1}"
    ;;
  logs) shift; n="${1:-v0}"; shift || true; dc logs "$@" "$n" ;;
  down) dc down --remove-orphans ;;
  reset)
    dc down --remove-orphans -v 2>/dev/null || true
    # RocksDB directories are root-owned (the node runs as root); remove them from a throwaway container.
    if ls -d "$D"/rocks-v* >/dev/null 2>&1; then
      docker run --rm -v "$D":/w --entrypoint /bin/bash "$IMAGE" -c 'rm -rf /w/rocks-v*'
    fi
    rm -rf "$D"; echo "removed $D" ;;
  *) sed -n '2,/^set -euo pipefail/p' "$0" | sed '$d'; exit 2 ;;
esac
