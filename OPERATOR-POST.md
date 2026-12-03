# Operator call

Hypersnap testnet is up.

What it is: a Hypersnap chain with fc_network Testnet, three shards like mainnet, 1 s blocks, genesis 2026-11-17 (second genesis; the first one taught us a bug, farcasterorg/hypersnap issue 88). Accounts are native (custody proof of work, no contract, no fnames). First native FID: 4294967296. Code is upstream farcasterorg/hypersnap:nightly-latest (the nightly channel), unchanged. No value, resettable with 7 days notice.

What exists today: three validators, and a fourth from height 1550000. testnet-0, testnet-1 and testnet-2 (the fourth) are mine, on one server. testnet-3 is run by an outside operator on their own host. Public API: https://hst0.schmidtiest.xyz/v1/info. Health page: https://snapdiff.schmidtiest.xyz/?net=testnet

What I am looking for, in this order:
1. Two more validators on their own hosts. With four total the chain survives one being down, but three of the four share my server, so it still halts when that server does. Each new outside validator replaces one of mine; two more fix that. Needs 4 vCPU, 8 GB RAM, 100 GB SSD, static IPv4, UDP 3382 and TCP 3381 open, always on.
2. Read nodes. 2 vCPU, 4 GB, 50 GB, UDP 3382 reachable. Gives you a testnet API endpoint for your own client.

How to join, about ten minutes:
1. git clone https://github.com/schmrdty/hypersnap-testnet, then ./join.sh validator or ./join.sh readnode. It generates your key (validators), writes the config, pulls the image, starts the node. Nothing leaves your machine except the image pull.
2. Two minutes later: ./join.sh status. Shards 0, 1, 2 should be climbing. The rehearsal read node synced the whole chain in under a minute.
3. Open an operator issue from the repo template: public IP, peer id, and for validators the consensus PUBLIC key the script printed. Never post the private key, the .env or the .pem.

What happens next: read nodes are live as soon as they sync. Validators are added in batches: one pull request to validators.testnet.toml with an effective height announced 48 hours ahead, everyone pulls and restarts before it. One new validator joins per batch, so a newcomer missing a step does not stop the chain on its own. Testnet follows upstream's nightly-latest image, so changes run here before they reach mainnet's stable tag.

Full RFC: https://github.com/schmrdty/hypersnap-testnet/issues/1. Runbook in the repo. Questions here or in the repo issues.
