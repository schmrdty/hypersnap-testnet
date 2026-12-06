# Hypersnap testnet operator runbook

Status of this document: WRITTEN as of 2026-11-16. It becomes TESTED when the
rehearsal in `docs/rehearsal-2026-11.md` has run every section with output shown.
Until then treat each step as a draft.

## 1. What this network is

| Item | Value |
|---|---|
| Protocol | Hypersnap (farcasterorg/hypersnap), image `farcasterorg/hypersnap:nightly-latest` (upstream nightly channel) |
| `fc_network` | `Testnet` (FarcasterNetwork value 2). Native registrations must be signed for network 2 (`native_registration.rs`); other messages are accepted when signed for any network except None, because only a mainnet node rejects other networks (`validations/message.rs`). Sign for 2 |
| Shards | 0 (block shard), 1 and 2 (data shards), same layout as mainnet |
| Accounts | Native registration from block 1: an account is created with a custody proof of work, no contract, FIDs start at 2^32 |
| Chain data imported | None. No L1 or L2 RPC, fnames disabled |
| Snapshots | None. Every node syncs from block 1; the chain is small |
| Network file | `validators.testnet.toml` in this repo, appended to every node's config at start |
| Genesis validators | testnet-0 (`https://hst0.schmidtiest.xyz`) and testnet-1 (`https://hst1.schmidtiest.xyz`), one dedicated server; addresses and peer ids in `validators.testnet.toml` |
| Health page | https://snapdiff.schmidtiest.xyz/?net=testnet |

## 2. Minimums

| Role | CPU | RAM | Disk | Network |
|---|---|---|---|---|
| Read node | 2 vCPU | 4 GB | 50 GB SSD | UDP 3382 reachable from the internet, TCP 3381 if you want your API public |
| Validator | 4 vCPU | 8 GB | 100 GB SSD | Static IPv4, UDP 3382 and TCP 3381 open, expected online all the time |

Open ports with your firewall before starting: `ufw allow 3381/tcp && ufw allow 3382/udp`.
Port 3383 (gRPC admin) is bound to localhost by the compose files and stays closed. If you put Caddy or another TLS proxy in front of the HTTP API, change the `3381:3381/tcp` mapping to `127.0.0.1:3381:3381/tcp` and recreate with `docker compose up -d`; UDP 3382 never goes through the proxy.

## 3. Join

1. `git clone <repo url> && cd hypersnap-testnet`
2. Read node: `./join.sh readnode`. Validator: `./join.sh validator`.
   The script asks for your public IPv4, writes `.env` (mode 600) and
   `docker-compose.yml`, pulls the image and starts the node.
3. After two minutes: `./join.sh status`. Heights on shards 0, 1 and 2 must climb.
4. Open an operator issue from the template with your public IP, peer id, and, for
   validators, the consensus PUBLIC key the script printed. Never post the private
   key, the `.env`, or the `.pem`.

A validator whose key is not yet in a validator set runs as a read node. When the pull
request with your key merges, run `git pull && docker compose restart hypersnap` before the
height. The node decides its role when it starts, from the validators file it has then
(`is_scheduled_validator` in the Hypersnap source, 0.17.22), so without that restart it
stays a read node after the height too.

## 4. Validator set changes

Changes are batched. Each batch is one pull request to `validators.testnet.toml`
that appends a `[[consensus.validator_sets]]` entry with an `effective_at` height
announced at least 48 hours ahead, plus a discovery seed line for the new node.

Every operator, before the height:

```
git pull && docker compose restart hypersnap && ./join.sh status
```

Then confirm the running node loaded the new entry. Every member of the new set does this
before every set-change height, and posts the output in its operator issue (4.4):

```
docker compose exec hypersnap grep -c "effective_at = <height>" config.toml
```

It must print 1. On 0 or an error the node will miss the height: pull and restart again.

Use `restart` here, not `up -d`. The entrypoint copies the validators file into
`config.toml` at every start, and `restart` starts the existing container again, so it
picks up the new file. `up -d` does nothing when the compose file and `.env` are
unchanged: the container keeps running with the config it started with (seen
2026-12-02).

A node that misses the height keeps running the old set and stops following the
chain at that height; the fix is the same command. Quorum math: with N validators,
floor((N-1)/3) may be offline at once. 1 validator tolerates 0, 4 tolerate 1,
7 tolerate 2. The set from 1_225_000 has 3 members, which tolerate 0: any one of
testnet-0, testnet-1 or testnet-3 down halts the chain. The set from 1_550_000 has 4
members (testnet-2 back), which tolerate 1. testnet-0, testnet-1 and testnet-2 share one
server, so that server being down still halts the chain.

### 4.1 Why the proofs below look the way they do

Incident 2026-12-01: the chain halted at 1_224_999 for about 1 hour 28 minutes.
testnet-3's operator pulled the repo at 21:41 UTC on 2026-11-29, 74 minutes before
the commit that added testnet-3 (`4c3de2a`, 22:55 UTC), and did not pull again until
00:12 UTC on 2026-12-02. The node held its key but no set that contained it, so it ran
as a read node, and a 3-of-3 set cannot commit without it.

No operator can prove, without being trusted, what file a running node loaded:
`config.toml` and `join.sh status` are the operator's own report, and gossiped contact info
carries no hash of the validator schedule. Your own node does see which peers joined the
consensus channel, and a new validator joins it only after starting with a file that lists
its key (4.4). That is strong evidence, not proof: modified software could join it anyway.
Two facts can be checked without trusting anyone, and the rules are built on them:

| Fact | Proof | What it does not prove |
|---|---|---|
| The operator holds the private key of the public key they handed in | An ed25519 signature over a fresh challenge (4.3). It reveals nothing about the key | That the node runs with that key, or with the new file |
| The node is a working validator | Its signatures in the commit certificates of real blocks, checked by your own node against `validators.testnet.toml` (4.5) | Anything before the node is in a set |

### 4.2 Rule: a new member is never needed for quorum at its first height

A batch may add at most floor((N-1)/3) members, where N is the size of the new set,
so the chain keeps committing if every member added in the batch fails to show up.
Members added in the batch count as untrusted until 4.5 shows their signatures; a later
batch may only count on them for quorum after that.

| Current set | New set | Members that may be added |
|---|---|---|
| 3 | 4 | 1 |
| 4 | 5 | 1 |
| 5 | 7 | 2 (4 straight to 7 would add 3, one too many) |

Reason: with this rule, the 2026-12-01 halt would have been a missing signature instead
of a stopped chain. The self-reported check in 4.4 catches the mistake early, but only
the rule makes a missed step harmless.

### 4.3 Key proof at onboarding (trustless)

Status: TESTED 2026-12-02 with a throwaway key (valid signature verified, tampered
message rejected).

1. The maintainer posts a challenge in the operator issue: the network, the planned
   `effective_at`, and a random nonce. Make the nonce with `openssl rand -hex 16`.
2. The operator saves the challenge text exactly as posted (no trailing newline) and, from
   the repo directory that holds `testnet-validator.pem`, runs:

```
printf '%s' 'hypersnap-testnet effective_at <height> nonce <nonce>' > challenge.txt && openssl pkeyutl -sign -inkey testnet-validator.pem -rawin -in challenge.txt | xxd -p -c 256
```

   and posts the 128-hex signature. Never the `.pem`.
3. The maintainer verifies against the public key from the issue, from any directory:

```
printf '%s' 'hypersnap-testnet effective_at <height> nonce <nonce>' > challenge.txt && echo "302a300506032b6570032100<64-hex public key>" | xxd -r -p > pub.der && echo "<128-hex signature>" | xxd -r -p > sig.bin && openssl pkeyutl -verify -pubin -keyform DER -inkey pub.der -rawin -in challenge.txt -sigfile sig.bin
```

   `Signature Verified Successfully` admits the key to the pull request. Anything else
   stops the batch. The prefix `302a300506032b6570032100` is the fixed DER header of an
   ed25519 public key.

### 4.4 Readiness before the height

After the pull request merges, each member of the new set pulls, restarts, and posts this
output in its operator issue, from its repo directory:

```
git log -1 --format='%h %ci' && docker compose exec hypersnap grep -c "effective_at = <height>" config.toml
```

The commit must be the merge commit or later, and the count must be 1. This is the
operator's word. For a NEW key, the maintainer also checks from the outside, against a node
they run:

```
curl -s https://hst0.schmidtiest.xyz/v1/mesh | python3 -c 'import sys,json; [print(p["consensus_public_key"], any(t["topic"]=="hypersnap/consensus" and t["subscribed"] for t in p["topics"])) for p in json.load(sys.stdin)["peers"]]'
```

The new key must show `True`. Run it after that node has restarted with the new file: the
view leaves out every key that is not in the newest set the node loaded, so before that
restart a new key is missing even when its node is ready. It
says nothing about a key that was in any earlier set, such as testnet-2: those nodes join
the channel with an old file too.

Every member loaded the new file: crawl from the NEW member's node. A node answers mesh
diagnostics only from keys in the newest set it loaded (`set_validator_peers` in the
Hypersnap source, 0.17.22), so a member still on the old file does not answer the new key.
From the new member's host (its API port in place of 3381):

```
curl -s "localhost:3381/v1/mesh?crawl=true" | python3 -c 'import sys,json; m=json.load(sys.stdin); print(len(m["nodes"]), "answered; missing:", [u["peer_id"][-6:] for u in m["unreachable"]])'
```

Every member of the new set must answer, and `missing` must be empty. On 2026-12-05 this
showed testnet-3 missing hours before the height. When the new member is the maintainer's
node the maintainer runs it; otherwise the new member posts the output.

Every new member is in sync on every shard: a member behind on a shard cannot vote on that
shard, and with a member of the old set on the old file that can be enough to stall it. Each
new member posts, from its host:

```
curl -s localhost:3381/v1/info | python3 -c 'import sys,json; d=json.load(sys.stdin); print([(s["shardId"], s["maxHeight"]) for s in sorted(d["shardInfos"], key=lambda s: s["shardId"])])'
```

Every shard must be within 10 blocks of https://hst0.schmidtiest.xyz/v1/info read at the same
time. On 2026-12-05 testnet-2 was about 15,000 blocks behind on shard 1 at the height, and
shard 1 ran at about one block in 25 seconds for 1 hour 45 minutes
(`docs/incident-2026-12-05-shard1.md`).

The maintainer moves the height later, in a new pull request before the old height, if a
member of a set that needs that member for quorum has not posted, is missing from the crawl,
or is behind on any shard.

### 4.5 Participation proof after the height (trustless)

Status: WRITTEN. The commit signatures are read with `HubService/GetBlocks` and
`GetShardChunks` on port 3383 of your own node (done by hand in the 2026-11 rehearsal,
`docs/rehearsal-2026-11.md`, section F). A tested one-line command is not in this
runbook yet. This section becomes TESTED when that command runs against a real height
with output shown.

Your own node verifies every commit against `validators.testnet.toml` before it applies
it, so a signature it accepted is proof, without trusting the signer or any other operator.
A new member counts as proven when its key appears in the commit certificates of each
of shards 0, 1 and 2 after the height. Certificates close as soon as quorum is reached,
so one missing signature in one block proves nothing; look across a range of blocks.

In a set where every member is needed for quorum, the chain moving at all is the proof:
each block past 1_225_000 needs testnet-3's signature.

### 4.6 When another node wants to join

A read node joins at any time: section 3, no set change, nothing to announce. It carries
the newest `validators.testnet.toml` like every other node.

A validator candidate joins as a read node first (section 3), opens an operator issue, and
passes the key proof (4.3). Then:

| When the candidate is ready | What happens |
|---|---|
| Before the next batch is merged | It takes the one open place in that batch, ahead of any extra node on the genesis server |
| After the batch is merged | It waits for the next batch. A merged entry is not edited to fit it in: operators may already have loaded the file |

One candidate joins per batch, and it replaces a validator on the genesis server instead of
making the set larger:

| Batch | Set | One node down | Genesis server down |
|---|---|---|---|
| 1_550_000 | testnet-0, testnet-1, testnet-2, testnet-3 | keeps going | halts (3 of 4 gone) |
| next candidate (A) replaces testnet-2 | testnet-0, testnet-1, testnet-3, A | keeps going | halts (2 of 4 gone) |
| next candidate (B) replaces testnet-1 | testnet-0, testnet-3, A, B | keeps going | keeps going (1 of 4 gone) |

Reason for replacing: a set of 5 needs 4 signatures and still tolerates only one absent
member, so growing from 4 to 5 adds a node that can fail and no tolerance. The next gain is
at 7 members, which tolerate 2. A replaced validator keeps running as a read node.

After the pull request with its key merges, the candidate pulls and restarts AGAIN, then
posts the 4.4 output. A clone or pull made before the merge does not contain its entry; that
is what halted the chain on 2026-12-01.

## 5. Upgrades

The testnet follows upstream's nightly channel, `farcasterorg/hypersnap:nightly-latest` (built
from upstream main), since 2026-11-29. Because the compose files set `pull_policy: always`,
any `docker compose up -d` moves the node to the newest nightly. `tools/nightly-follow` does
this on a timer, one node at a time with a rollback on failure (the genesis host runs it since
2026-11-29). Routine upgrade by hand, from the repo directory:

```
docker compose pull hypersnap && docker compose up -d && sleep 60 && ./join.sh status
```

The `sleep` waits for the node to reopen its database before the status read.
Downtime is one to two minutes. Validators upgrade one at a time, at a time agreed with the
other operators: below four validators, each one that restarts pauses the chain.

### 5.1 Logs

Keep enough log to read back an incident: the start of one is the part that matters, and it
is the first to go. The compose files keep 100 files of 200 MB, gzipped except the current
one: about two days at incident volume (410 MB an hour on 2026-12-05) and about a week at
normal volume, in about 1.2 GB of disk. A node created before 2026-12-05 keeps 5 files (about
2.5 hours at incident volume). To change it, from the repo directory (the first command saves
the current log, because a recreate deletes it):

```
docker compose logs --no-log-prefix hypersnap | gzip > ~/hypersnap-$(date -u +%Y%m%dT%H%M%SZ).log.gz && sed -i 's/^\( *\)max-file: "5"$/\1max-file: "100"\n\1compress: "true"/' docker-compose.yml && grep -A2 'max-file' docker-compose.yml
```

Then recreate, keeping the image it runs now (`--pull never`):

```
docker compose up -d --pull never && sleep 60 && ./join.sh status
```

The `sleep` waits for the node to reopen its database. A validator agrees the time with the
other operators first, as for an upgrade.

Any recreate (`up -d` after a change, `--force-recreate`, `down`) deletes the container's log;
`restart` keeps it. Save it first with the first command above. `tools/nightly-follow` does
this itself before each upgrade, into `/var/log/hypersnap-archive/`. After an incident, save the
window at once, before rotation reaches it:

```
docker compose logs --no-log-prefix --since <start, e.g. 2026-12-05T18:45:00Z> hypersnap | gzip > ~/incident-$(date -u +%Y%m%d).log.gz
```

## 6. Troubleshooting

| Symptom | Check | Fix |
|---|---|---|
| Heights stay at 0 on a read node | `docker compose logs hypersnap \| grep -i peer` shows no connections | UDP 3382 is blocked, or `TESTNET_BOOTSTRAP_PEERS` in `.env` is empty. Re-run `./join.sh readnode` after `git pull`. |
| One shard frozen after a restart, the others move | logs filtered for that shard id | Seen on mainnet 2026-11-16. Upgrade to the current image first; then stop, and report the log lines in an issue. |
| "activation schedule differs from gossip" at startup | `validators.testnet.toml` edited by hand | Restore the file with `git checkout validators.testnet.toml`. |
| Node starts as read node although you are a validator | your key is not yet in a set, or `.env` lost `TESTNET_PRIVATE_KEY`, or you changed `.env` or the compose file and only ran `restart` | Run `git pull && docker compose restart hypersnap` once your entry is merged; check `.env`; after any change to `.env` or `docker-compose.yml` run `docker compose up -d` (recreate), `restart` only re-reads `validators.testnet.toml`. |
| Validator misses proposals | clock skew, CPU starvation | `timedatectl` shows NTP synchronized; keep the host for this node only. |

## 7. Leaving

Read node: `docker compose down`. Validator: open an issue asking for removal; a
set change at an announced height removes your key, after which `docker compose down`.
Removing a validator without a set change costs the network one of its tolerated
failures until the next batch.
