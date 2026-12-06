# Incident 2026-12-05: shard 1 slow for 1 h 45 min after testnet-2 joined at 1,550,000

Shard 1 produced about 12 blocks every 5 minutes, instead of 300, from about 18:50 to 20:33 UTC.
Shards 0 and 2 ran at normal speed throughout. The chain did not halt, and it recovered without
intervention. Every number below comes from an endpoint, the health page, or the saved node
logs at the time stated.

## Summary

| Item | Value |
|---|---|
| Set change | testnet-2 added as the fourth validator at `effective_at = 1_550_000` (commit `6ea72ed`, committed 2026-12-03 17:52 UTC) |
| Affected | Shard 1 only, the whole network |
| Duration | About 1 h 45 min (health page: network-wide stall rows on shard 1 from 18:50:18 to about 20:32 UTC) |
| Lowest rate | About 12 blocks per 5 minutes (health page rows 1,550,007 at 18:50 to 1,550,247 at 20:29) |
| Permanent effect | Shard 1 is about 5,275 blocks behind shards 0 and 2. Shards have independent heights, so this is not a fault |
| Data lost | None known |

## Causes

Two conditions held at the same time on shard 1. Either alone would have been survivable.

1. **testnet-3 ran the old validators file until about 20:31 UTC.** Its node used the three-member
   schedule to decide whose turn it was to propose. testnet-0's log shows 89 shard 1 proposals from
   testnet-3 out of turn between 20:06:40 and 20:30:57, each time when the four-member schedule
   expected testnet-0 (15), testnet-1 (45), or testnet-2 (29). The out-of-turn proposals stop at
   20:30:57, and shard 1 returns to 1 s blocks from 20:33. The health page then shows testnet-3 stuck
   at 1,550,271 for 43 minutes from 20:34, which is consistent with a restart and resync.
2. **testnet-2 was about 15,000 blocks behind on shard 1.** At 20:06 its shard 1 was at 1,535,217
   while its peers were at 1,550,198 (`SYNC REQUIRED: Falling behind` in its log). A member behind on
   a shard cannot vote there. It was in sync on shards 0 and 2.

| Shard | Votes the new set could count on | Result |
|---|---|---|
| 0 and 2 | testnet-0, testnet-1, testnet-2 (3 of 4, a quorum) | Normal speed |
| 1 | testnet-0 and testnet-1 only, plus testnet-3 in rounds where its old schedule happened to agree (likely, not verified) | About 1 block in 25 s |

Why testnet-2's shard 1 was behind is not known. The saved logs start at 20:06, after the start
of the slowdown. Its log shows `No peer to request sync from` on shard 1 391 times between 20:08
and 20:40.

## Timeline (UTC)

| When | What |
|---|---|
| 12-03 17:52 | Set change committed, height 1,550,000 announced for about 19:00 UTC on 12-05 |
| 12-05 01:31 | testnet-0 and testnet-1 still list testnet-2 as a non-validator: neither has loaded the new file |
| 12-05 16:11 | testnet-0 still on the old file |
| 12-05 16:31 | testnet-0, testnet-1 and testnet-2 restarted with the new file. A crawl from testnet-0 reaches all four validators. A crawl from testnet-2 is not answered by testnet-3 |
| 12-05 about 16:36 | testnet-3's operator asked to pull and restart |
| 12-05 18:47 to 18:50 | Height 1,550,000. Shard 1 slows down |
| 12-05 20:06 | Earliest saved log line. testnet-2's shard 1 at 1,535,217, peers at 1,550,198 |
| 12-05 20:30:57 | Last out-of-turn proposal from testnet-3 |
| 12-05 20:33 | Shard 1 back to 1 s blocks (testnet-0 log: 1,550,249 at 20:30, 1,550,450 at 20:36) |
| 12-05 22:24 | All shards at 60 blocks a minute. Crawls from testnet-0 and testnet-1: 4 of 4 answered |
| 12-05 22:32 | Logs saved from testnet-0, testnet-1 and testnet-2. Everything before 20:06 had rotated away |

## What I got wrong

I told the operator group that if testnet-3 missed the height the chain would keep going, because
testnet-0, testnet-1 and testnet-2 are 3 of 4. That held for shards 0 and 2. It did not hold for
shard 1, because I checked that testnet-2 had the new file and did not check that it was in sync
on every shard.

## Logs

The node logs rotated 5 files of 200 MB. During the incident they grew at about 410 MB an hour,
so only 2.5 hours were left when they were saved, and the first 75 minutes after the height were
gone. About 85 percent of the saved lines on every node are one sync message on shards 0 and 2,
`Received value response from host, sending it out height=1550000`, repeated: some peer kept
requesting block 1,550,000. Which peer is not in the logs; testnet-3 on the old file, unable to
accept a block signed by testnet-2, is the likely one.

The saved logs are kept outside this repository because they contain peer addresses.

## Changes made

| File | Change |
|---|---|
| `RUNBOOK.md` 4.4 | Before the height: a crawl from the new member's node, which every member answers only if it loaded the new file, and every new member's heights on every shard within 10 blocks of the network |
| `RUNBOOK.md` 5.1 | Log retention, how to apply it to an existing node, saving the log before any recreate, and saving an incident window at once |
| `docker-compose.validator.yml`, `docker-compose.readnode.yml` | Logs: 100 files of 200 MB, compressed (was 5 files) |
| `tools/nightly-follow` | Saves each node's whole container log to `/var/log/hypersnap-archive/` before a recreate, kept 14 days |
