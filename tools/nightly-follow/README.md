# nightly-follow

Keeps the Hypersnap testnet nodes on one host on the newest upstream nightly
(`farcasterorg/hypersnap:nightly-latest`), one node at a time. A systemd timer runs it hourly.

## Why one at a time

With fewer than four validators the chain halts whenever any one is down. The script recreates one node,
waits until it is back at the tip and the chain has moved five blocks, and only then moves on.
Below four validators, each recreate costs about a minute of halted chain. With four, one
recreate at a time costs none, and two at once still halt it. Read
nodes go first, so a bad nightly fails on a node whose failure does not stop the chain.

## What a run does

1. Takes a lock (`/var/lib/nightly-follow/lock`).
2. Pulls the image. When every node already runs it, exits; this is almost every run.
3. Refuses to start if any node is not answering or the chain tip did not move in 10 s.
4. Saves the container log of each node that runs an older image to
   `/var/log/hypersnap-archive/<project>/` (gzipped; files older than 14 days are deleted),
   recreates the node (`docker compose up -d --pull never`), then
   waits up to `NODE_TIMEOUT` seconds for: container running, no panic in its log, every shard
   within `TOLERANCE` blocks of the highest node, chain tip 5 blocks past where it was.
5. On a failure: rolls that node back to the image it ran before, leaves later nodes alone,
   writes `held-<image id>` to the state directory so later runs skip that image until a newer
   nightly appears, and exits 1 (the unit shows failed).

Each recreate drops that node's mempool and starts a fresh container log. Docker deletes the
old container's log with the container, which is why step 4 saves it first: without the
archive, a node's history went back only to the last nightly.

## Install (as root on the node host)

From a checkout of this repo:

```
install -m 755 tools/nightly-follow/nightly-follow.sh /usr/local/sbin/ && install -m 644 tools/nightly-follow/nightly-follow.service tools/nightly-follow/nightly-follow.timer /etc/systemd/system/ && cp tools/nightly-follow/nightly-follow.env.example /etc/default/nightly-follow
```

Edit `/etc/default/nightly-follow` (`NODES`: read nodes first), then check and enable:

```
nightly-follow.sh check && systemctl daemon-reload && systemctl enable --now nightly-follow.timer
```

## Operate

| Want | Command |
|---|---|
| See what each node runs | `nightly-follow.sh check` |
| Last runs | `journalctl -u nightly-follow.service -n 30 --no-pager` |
| Next run | `systemctl list-timers nightly-follow.timer` |
| Pause following | `systemctl disable --now nightly-follow.timer` |
| Read a saved log | `ls -lt /var/log/hypersnap-archive/<project>/`, then `zcat <file> \| grep -a ...` |
| Retry a held image | `rm /var/lib/nightly-follow/held-*`, then `systemctl start nightly-follow.service` |

A node rolled back after a failure runs the older image until the next newer nightly. A manual
`docker compose up -d` in that node's directory would move it onto the held image, because the
compose files pull `nightly-latest`.
