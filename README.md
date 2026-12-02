# Bitcoin, Litecoin, Monero over Arti / Tor

This bundle deploys three full nodes, encrypted default wallets, and
authenticated v3 onion-service RPC endpoints. No TCP port is published on the
Debian host. Podman Quadlet keeps the five containers under systemd.

All three chains reach the network **only through Tor**, and that is enforced by
the container network rather than by their own config files. There are two
Podman networks:

| Network | Members | Route to the internet |
|---|---|---|
| `crypto` | Arti, Bitcoin, Litecoin, Monero, Monero wallet RPC | none — `--internal --disable-dns` |
| `crypto-egress` | Arti | yes (no container DNS: Arti resolves nothing locally) |

Arti is on both, and is the only way anything on `crypto` reaches the outside
world. A daemon there cannot open a clearnet connection or resolve a hostname
even if its configuration told it to, so a bad `onlynet` line or a DNS seed
lookup fails closed instead of leaking.

**Proxied, not onion-only.** Every daemon sends all outbound traffic and every
DNS-seed lookup through Arti's SOCKS proxy, so nothing leaves this host outside
Tor. None of them sets `onlynet=onion`, so they reach clearnet peers as well as
onion ones, through Tor exit relays. That is a deliberate tradeoff: it gives a
far larger and healthier peer set than onion-only, at the cost of exit relays
being able to observe P2P traffic, which is unencrypted on Bitcoin's and
Litecoin's v1 transports. What an exit cannot see is this host's own address.

Litecoin is the weakest case, and the difference is measurable. Port 9333 is not
in Tor's reduced exit policy — 8333 is — so most exits refuse it. Eleven minutes
after a cold start on the test host, Bitcoin held 10 connections while Litecoin
held 2, with its log full of `Socks5() connect to <ip>:9333 failed: general
failure` as exit after exit declined the port. It still syncs: both chains were
pulling headers (Bitcoin past 650k, Litecoin past 1.5M) and Monero was adding
blocks. Expect Litecoin to find peers slowly and to run on a thin connection
count. If that is not good enough for you, put Litecoin back on
`crypto-egress.network` and drop its `proxy=` line — that trades its Tor-only
guarantee for clearnet peering, which is what this bundle used to do.

All four RPC endpoints are reachable only through an authenticated onion
service.

**Upgrading an existing install:** `podman network create --ignore` leaves an
already-existing network exactly as it was, so a host set up before this change
would keep a `crypto` network that still has egress and DNS — with nothing to
say the hardening had not applied. `setup.sh` and `update.sh --redeploy` both
check the live network's flags and rebuild it when they do not match, which
stops the daemons briefly. They refuse to continue if something is still
attached to the old network, rather than leave you looking hardened while
the daemons still have a route out. To check by hand:

```bash
sudo podman network inspect crypto --format 'internal={{.Internal}} dns={{.DNSEnabled}}'
```

All three chains are pruned. Bitcoin Core and Litecoin Core use a 10000 MiB
(~10 GB) automatic block/undo target, and Monero uses pruned-block sync. They
still fully validate the chain, but cannot provide old blocks, historical
transaction lookups, or full initial-sync service to other peers.

That target is deliberately well above Core's 550 MiB minimum. The prune depth
is exactly the depth a wallet rescan can reach, so 550 MiB would leave the
captured recovery material (see "Wallet recovery material") restorable only
against roughly a day of chain. 10 GB buys about a month on Bitcoin and several
months on Litecoin, for about 19 GB of extra disk across the two.

## Before installing

1. Use a fresh, supported Debian 13 host (amd64; `setup.sh` refuses any other
   architecture, since the daemon releases it installs are x86_64) with enough fast, redundant storage.
   Podman 5.0 or later is expected — Debian 13 ships 5.4, and that is what this
   bundle is tested against. `setup.sh` warns on anything older rather than
   refusing; the Quadlet syntax used here does still convert on Podman 4.9.
   As configured, budget roughly 150 GB and grow from there: about 22 GB for
   Bitcoin (10 GB of blocks plus chainstate), about 13 GB for Litecoin, and
   about 60 GB for pruned Monero, which is by far the largest consumer. A
   non-pruned Bitcoin node would instead need hundreds of GB. `setup.sh` refuses
   to start below that budget, checking both the chain-data filesystem and
   podman's image store, which are often not the same one; set `MIN_FREE_GIB`
   to lower the chain-data figure deliberately. On a re-run, chain data already
   on disk counts toward that budget, so a synced host is not asked for 150 GB
   free again — only for the remainder, and never less than 25 GiB. A disk that fills during initial
   sync is the one failure here that can leave Monero's database damaged.
2. Review the two pinned build base images, or replace them with your own.
   `setup.sh` ships a reviewed, digest-pinned default for each, so a clean
   checkout installs with no arguments.  Overriding is still allowed, but the
   bundle refuses mutable tags in either case: these daemons validate money, so
   image provenance is a security boundary.  Run `./setup.sh --help` for the
   exact variables, and see "Verifying or refreshing the build bases" below.
3. This is a **hot-wallet** deployment: the server generates and holds spend
   keys for default BTC, LTC, and XMR wallets. Fund it only with an amount you
   can accept losing if the server is compromised. Use an external signer or a
   watch-only wallet for material balances.

## Install

Copy this directory to the server and run:

```bash
sudo ./setup.sh
```

That is the whole install.  It is idempotent, so re-running it after a change
or a failed attempt is safe.  It asks one optional question (whether to install
Podman Desktop, default no); set `INSTALL_PODMAN_DESKTOP=no` to skip even that
and run completely unattended.

A re-run stops before touching anything in three cases. Wallet files this host
had are gone (usually `/srv/crypto-daemons` is not mounted): going on would make
new, empty wallets in their place. The wallets are there but the credentials
file that opens them is not: restore it from your backup. Or this copy of the
bundle would deploy an older component than the host runs, as recorded in
`images.env`; `update.sh --redeploy` refuses that too, and `ALLOW_DOWNGRADE=yes`
overrides it for a deliberate rollback. Read that release's notes first.

A re-run reinstalls `bitcoin.conf`, `litecoin.conf` and `monero.conf` from this
bundle, so hand edits to those (a changed `prune`, for example) do not survive
one. `arti.toml` is the exception and is installed only once: reverting it would
silently turn restricted discovery back off in front of a spend-capable wallet.
A re-run prints a diff when the installed copy has drifted from the bundle's.
That cuts both ways — a change to `arti.toml` in a future version of this bundle
will not reach an existing install on its own; merge it from that diff.

Three scripts make up the bundle: `setup.sh` installs, `update.sh` maintains
(see "Applying security updates"), and `lib.sh` holds what they share — the
pins, the image build steps, and the Quadlet install.  `lib.sh` is sourced, not
run. `check.sh` runs `bash -n` over all four and then `shellcheck -x`, failing
if shellcheck is absent — `bash -n` alone finds parse errors and nothing else,
so it is not a lint gate on its own; `ALLOW_NO_SHELLCHECK=1` gives a syntax-only
run. It is for whoever edits the bundle; no deployed host needs it.

Expect it to take a while: it compiles arti from source and downloads three
daemon release tarballs before the nodes ever start syncing.

Those downloads are the one part of the install that does **not** go through
Tor. The image builds run on the host's own network: the two base images from
Docker Hub, Debian packages from its mirrors, arti's crates from crates.io, and
the release tarballs from bitcoincore.org, download.litecoin.org and
downloads.getmonero.org. The daemons, once running, are confined to Tor, and so
is the daily update check (see "Applying security updates"); a rebuild by
`update.sh --apply` or `--redeploy` downloads over the clearnet exactly as the
install does. If this host's address must never be seen asking for those
things, build the images somewhere else and load them here.

Builds are left on the clearnet on purpose. On a first install there is no Arti
yet to route through, since Arti is one of the images being built. After that,
routing a rebuild would need four separate proxy mechanisms to agree — podman's
own pull of the base images, `apt-get`, `cargo` and `curl` inside the build
containers — and the build containers moved onto the internal network so that
one of them ignoring its proxy fails instead of leaking. Each of those fails in
its own way, a rebuild is a by-hand step rather than a daily pattern, and none
of it can be proven short of a full rebuild through a live Arti, so it is not
done behind a switch that would only look like a guarantee.

To build against your own reviewed bases instead of the shipped pins:

```bash
sudo BASE_IMAGE='docker.io/library/debian@sha256:...' ARTI_RUST_IMAGE='docker.io/library/rust@sha256:...' ./setup.sh
```

### Verifying or refreshing the build bases

The defaults in `lib.sh` are the `docker.io/library/debian:trixie-slim` and
`docker.io/library/rust:1-trixie` indexes as resolved on 2026-12-02.  Both are
Debian 13, which matches the host this bundle targets and keeps the glibc of
the image that compiles arti in step with the image that runs it.

`sudo ./update.sh --check` reports whether either digest has moved, and
`sudo ./update.sh --apply base` (or `rust`) moves the pin and rebuilds.  To
confirm a pin independently of this bundle's own tooling, ask the registry
yourself:

```bash
repo=library/debian; tag=trixie-slim; tok=$(curl -fsSL "https://auth.docker.io/token?service=registry.docker.io&scope=repository:${repo}:pull" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p'); curl -fsSI -H "Authorization: Bearer $tok" -H 'Accept: application/vnd.oci.image.index.v1+json' -H 'Accept: application/vnd.docker.distribution.manifest.list.v2+json' "https://registry-1.docker.io/v2/${repo}/manifests/${tag}" | tr -d '\r' | sed -n 's/^[Dd]ocker-[Cc]ontent-[Dd]igest: //p'
```

Moving a pin by hand is a deliberate act: read what changed in the base first,
then edit `DEFAULT_BASE_IMAGE` / `DEFAULT_ARTI_RUST_IMAGE` in `lib.sh`, update
the date in the comment above them, and run `sudo ./update.sh --redeploy`.

## Where the binaries come from

No third-party daemon image is used. `setup.sh` builds every image locally:
Bitcoin Core, Litecoin Core and Monero come from each project's own official
release tarball, and Arti is compiled from the pinned `arti` crate. The only
images pulled from a registry are the two build bases above, which is why they
are digest-pinned rather than tagged.

Each `containers/*.Containerfile` pins the SHA256 of the release tarball it
downloads and fails the build if the download does not match. Those checksums
were taken from signed upstream manifests and verified against the projects'
own keys:

| Chain | Version | Manifest | Signature checked against |
|---|---|---|---|
| Bitcoin Core | 32.1 | `bitcoincore.org` `SHA256SUMS.asc` | 8 Guix builder keys (4 required) from `bitcoin-core/guix.sigs` |
| Monero | 0.18.5.4 | `getmonero.org` `hashes.txt` | binaryFate `81AC 591F E9C4 B65C 5806 AFC3 F0AF 4D46 2A0B DF92` |
| Litecoin Core | 0.21.5.8 | GitHub release `SHA256SUMS.asc` | David Burkett `D356 21D5 3A1C C6A3 4567 58D0 3620 E9D3 87E5 5666` |

**Litecoin caveat:** its manifest carries exactly one signature, and that
signing key is expired. The signature is cryptographically valid and the key
ships in Litecoin's own repository, but this is weaker provenance than Bitcoin's
multi-signer Guix attestations or Monero's current release key. Re-verify it
yourself before trusting the Litecoin node with funds.

To re-verify a pinned checksum, fetch the upstream manifest and its key, run
`gpg --verify`, and compare the hash with the `ARG *_SHA256` line in the
corresponding Containerfile. Changing a version means updating both the version
and its checksum together.

Those digests are the images this bundle was tested against: Bitcoin Core
32.1, Litecoin Core 0.21.5.8, and Monero 0.18.5.4 — the versions in the table
above and in `containers/*.Containerfile`, which are the only places a version
is declared. Review them yourself before trusting them with funds. If you substitute others, note that the
Quadlets bypass each image's entrypoint and invoke `bitcoind`, `litecoind`,
`monerod`, and `monero-wallet-rpc` directly, so the replacement must ship those
binaries; the Monero image must provide `monero-wallet-cli` and
`monero-wallet-rpc` as well as `monerod`.

The script is idempotent: rerunning it preserves data, RPC credentials, and
Arti onion-service keys. It builds `localhost/crypto-arti` from the pinned
`arti` crate with onion-service support, tagged with the version in
`containers/arti.Containerfile`, installs Quadlets into
`/etc/containers/systemd`, creates encrypted default wallets once, then
restarts `arti`, `bitcoin`, `litecoin`, `monero`, and `monero-wallet-rpc` so a
rerun adopts any image it just rebuilt.

During an interactive run it asks whether to install Podman Desktop through
Flathub for the login that invoked `sudo`; choose **No** on a headless server.
For noninteractive use, set `INSTALL_PODMAN_DESKTOP=yes` and (when needed)
`PODMAN_DESKTOP_USER=<desktop-login>`.

When it finishes, the script prints everything needed to point an application
at these nodes: each onion address and port, the RPC username and password, the
authentication scheme, the wallet names, the wallet passphrases, and the default
receive addresses. The same text is saved to
`/etc/crypto-daemons/secrets/connection-details.txt` (mode 0600).

It ends with a **For CryptoStore** block: for each coin, the boxes on the
store's Admin → Nodes page in the order the page shows them, what to type in
each, and the store `.env` variable that does the same job. It names the
wallet `default` — the store's own default is `wallet`, which these nodes do
not have — and the Monero wallet RPC's port, 18088, where the store suggests
18083. Passwords are not repeated in that block; each line names the one
above it to copy.

To print it again later without reinstalling:

```bash
sudo ./setup.sh --print-details
```

## Applying security updates

`setup.sh` installs; `update.sh` maintains. They are separate entry points on
purpose: `setup.sh` prints wallet recovery material every time it runs, which is
correct once at install time and wrong as a routine patching step. `update.sh`
never prints spend keys or RPC credentials — it cannot, since those functions
live in `setup.sh` — so it is safe to run where output is captured, including
from a timer whose stdout lands in the journal.

### Checking

```bash
sudo ./update.sh --check
```

Read-only. For each component it reports the pinned version against what
upstream currently offers, and for the three daemons it downloads the release
manifest and verifies its signatures before showing you the checksum.
Upstream's "latest" is only an update when it is a *later* version: a
maintenance release on an older branch, published after the pinned one, is
reported `current` with a note, and `--apply` never moves a pin backwards.

```
Fetching through Tor, via Arti at 10.89.0.10:9150.

Component  Status       Detail
---------------------------------------------------------------
  bitcoin   UPDATE       32.1 -> 32.2  (8 trusted sigs)
                         sha256:4c1d7e…
  litecoin  current      0.21.5.8
  monero    current      0.18.5.4
  arti      current      2.9.0
  base      UPDATE       sha256:8aa5a7b… -> sha256:9c1e77b…
  disk      ok           412 GiB free on /srv/crypto-daemons
```

The disk line is there because free space is checked once at install and the
failure it guards against — a full disk during sync, which is what can damage
Monero's database — arrives months later. Below 25 GiB it reports `LOW` and
exits non-zero.

A release whose signature does not meet the threshold is reported `BLOCKED`,
with how many of the required signatures it has, and its checksum is never
printed, so an unverified hash cannot be copied into a pin by hand either.
`pending` means the release exists and its signed manifest verified but does
not list the tarball yet — normal for Monero, whose `hashes.txt` covers one
release and is updated after the release appears — and is not a failure.
`unknown` means upstream could not be reached, with curl's reason in the row.
`BLOCKED`, `unknown` and `LOW` make the command exit non-zero; `UPDATE` and
`pending` do not.

### Which road the requests take

Every request `--check` and `--apply` make — GitHub, crates.io, Docker Hub,
bitcoincore.org, getmonero.org, and the weekly release-key refresh — goes
through Arti's SOCKS proxy, so this host's own address is never seen asking
them the same questions every day. Each destination gets a circuit of its own
(Arti isolates streams by SOCKS username), so no single exit sees the whole
pattern, and a failed request is tried once more on a fresh circuit: an exit
that refuses the port, or one whose shared address has used up GitHub's
anonymous API allowance, costs a retry rather than an `unknown` row.

The host reaches Arti at `10.89.0.10:9150` across the internal network's
bridge, whose gateway address the host holds (see "Podman bridges are routable
from the host itself" below), so nothing is published and no container joins a
network for it. The timer's unit adds the kernel's half: `IPAddressDeny=any`
with `IPAddressAllow=10.89.0.10/32`, so a request that somehow skipped the proxy
fails instead of leaving. A helper container on the internal network was the
other way to do this; it would have meant running podman from the timer, which
needs every sandbox line in that unit switched off.

If Arti cannot carry a request, **nothing is fetched and nothing falls back to
the clearnet**. A stopped Arti is said so at once. A listening Arti that has not
built a circuit yet — normal for a few minutes after it starts, which is also
when `setup.sh` fires the first check — is waited for, up to ten minutes:

```
Waiting for Arti to build a circuit (up to 10 minutes)...
Fetching through Tor, via Arti at 10.89.0.10:9150.
```

If it still cannot, the run says why, prints no table, and exits **75**
(nothing was checked), as distinct from 1 (checked, and something needs you).
The timer tries again the next day; `sudo systemctl start
crypto-update-check.service` tries now. `--apply` refuses the same way and
changes nothing.

To fetch from this host's own address instead, as this bundle did before:

```bash
sudo UPDATE_CHECK_ROUTE=direct ./update.sh --check      # one run
sudo UPDATE_CHECK_ROUTE=direct ./setup.sh               # the daily timer too
```

The second writes `/etc/systemd/system/crypto-update-check.service.d/route.conf`,
which sets the variable and clears the two `IPAddress` lines; `systemctl cat
crypto-update-check.service` shows it. A later `setup.sh` run without the
variable keeps whichever route the host has; `UPDATE_CHECK_ROUTE=tor
./setup.sh` removes that file again. Run by hand with the variable unset,
`update.sh` follows the timer's route.

What Tor does not hide: exits see which public sites are asked, as any
visitor's would be, and the image rebuilds `--apply` hands over to still
download over the clearnet (see "Install"). Docker Hub and the download sites
occasionally refuse an exit; that shows as an `unknown` row with curl's reason,
and the next day's check usually goes through.

### Applying

```bash
sudo ./update.sh --apply bitcoin
```

Re-verifies, rewrites the version and checksum in the Containerfile, rebuilds
only what that component affects, restarts it, and waits for the daemon to
answer RPC again before reporting success. Components are `bitcoin`,
`litecoin`, `monero`, `arti`, `base` and `rust`; name more than one to do
several at once. There is deliberately no "apply everything" flag — see below.

Only components that actually moved are rebuilt and restarted; naming one that
turns out to be current reports it and leaves it running. `arti` and `rust`
rebuild and restart Arti alone — the chains keep running through it, since
they only `Want` it — while `base` is under every image and restarts all five
services.

If a run stops after re-pinning but before deploying (a failed build, a
dropped connection), run the same `--apply` again: it compares the pin with
what this host actually runs, recorded in `/etc/crypto-daemons/images.env`,
and deploys the pin rather than calling it current.

A base image given at install time (`BASE_IMAGE=… ./setup.sh`) is remembered
only in `images.env`. A later partial rebuild that would put some images on a
different base is refused, with the two commands that resolve it: pass the
same `BASE_IMAGE` again, or `--redeploy` everything onto the bundle's pin.

`sudo ./update.sh --redeploy` rebuilds and restarts from the pins exactly as
they stand, without consulting upstream. Use it after editing a Containerfile
by hand.

### Moving an existing host to the pins of 2026-12-02

A host set up before then runs Bitcoin Core 31.1, Litecoin Core 0.21.5.6, Monero
0.18.5.1 and Arti 2.5.1. Copy the new bundle over and re-run `sudo ./setup.sh`,
which is preferred because it also brings the new configs, or run
`sudo ./update.sh --redeploy`, which keeps the installed configs; the new releases
accept those too. `setup.sh` prints the recovery material again and recreates the
Bitcoin and Litecoin exports, so run `--shred-recovery` again if you had.
Back up the two `wallets` directories, `monero-wallet` and `arti` first, as for any
release. What changes:

* **Bitcoin Core 32.1** answers 16 connected RPC clients at once by default and
  leaves the rest hanging, so `bitcoin.conf` sets `rpcmaxconnections=256`. With
  `--redeploy` only, add that line to `/etc/crypto-daemons/bitcoin.conf` and
  restart `bitcoin`. Wallet files and the pruned chain are used as they are, and
  fee estimates move to `fees/` on first start.
* **Litecoin Core 0.21.5.8** carries a soft fork at block 3,172,640. A node left on
  0.21.5.6 would follow blocks the rest of the network rejects if one were mined
  against the new rule, so do not stay behind.
* **Monero 0.18.5.4** has no new options to set. The wallet RPC's config now names
  a ring database inside the wallet directory, where it can be written.
* **Arti 2.9.0** replaces a Tor directory authority and fixes several remotely
  triggered faults. Onion addresses and the config file carry over unchanged; see
  the next section for what to watch.

### After an Arti update

`--apply arti` waits for Arti's SOCKS port to answer, and that is all it can
prove: a listening Arti can still be unable to build a single circuit. The
failure seen in practice is a new Arti reading the previous version's guard
state — `No usable guards. Rejected 60/60 as down` in `journalctl -u arti` —
while directory downloads carry on working and look healthy. Watch the chains'
peer counts for a few minutes after a version change; if they fall to zero
with that line in Arti's log:

```bash
sudo systemctl stop arti
sudo mv /srv/crypto-daemons/arti/state/guards.json /srv/crypto-daemons/arti/state/guards.json.old
sudo systemctl start arti
```

**Never clear `/srv/crypto-daemons/arti` as a fix.** It also holds the
keystore, which *is* the four onion addresses; Arti would come back healthy
under addresses no client knows. Moving the one file costs a fresh set of
entry guards and nothing else.

### How releases are trusted

`keys/fingerprints.txt` is the trust anchor: it lists the primary-key
fingerprint of every signer this bundle accepts, and how many must agree.
Key material itself is fetched from the projects' own repositories at check
time, but nothing is imported unless its fingerprint already appears in that
file, so the download does not have to be trusted — only the list, which is
reviewable in git. A key that cannot be fetched is reported and skipped; whether
the ones held are enough is decided by the threshold. Keys already held are fetched again once a week, so a
revocation or a renewed expiry date published upstream reaches the keyring; a
refresh that fails is reported in one line and the copy already held is used. Keys go into a keyring under `/etc/crypto-daemons/keys`
rather than root's, so verifying a release never widens what the rest of the
system trusts.

Bitcoin Core requires four independent Guix builder signatures; Monero and
Litecoin publish one signature each. Litecoin's signing key is expired, and
`--check` prints `[signing key EXPIRED]` on every report rather than hiding it.
A *revoked* key is different: it is not counted toward the threshold at all, and
`--check` says so. One Bitcoin builder rotating a key therefore costs one
signature out of eleven rather than blocking the release.

Fingerprints are primary keys, not subkeys: several Bitcoin builders sign with
subkeys, and pinning one would break the moment it is rotated.

### What to automate, and what not to

`--check` is safe to run on a timer, and `setup.sh` installs one:
`crypto-update-check.timer` runs it daily with up to four hours of jitter, and
`Persistent=true` so a missed day is caught up rather than skipped.

```bash
systemctl list-timers crypto-update-check.timer
journalctl -u crypto-update-check.service
```

`setup.sh` enables the timer as its last step, and because `Persistent=true`
has no stamp file to read on a fresh install, the first check runs right then.
The unit records the path the bundle was installed from, so moving the bundle
breaks the timer — rerun `setup.sh` from the new location to repoint it. A
non-zero exit is deliberate signal rather than noise: it means a component was
unreachable, or that a new release failed its signature threshold and was
reported `BLOCKED`, or (75) that Arti could not carry the check at all. All of
them show up in `systemctl --failed`.

Applying is a different question per component:

- **`base` and `rust`, plus host packages** — reasonable to apply on a schedule.
  This is where most CVEs are, the blast radius of a bad one is small, and it is
  the same class of change as `apt upgrade` on any other host.
- **`bitcoin`, `litecoin`, `monero`, `arti`** — apply deliberately. Signature
  checking is automatic and reliable, but consensus code can need a reindex or a
  migration, and an unattended restart that fails leaves a hot wallet down with
  nobody watching. Read the release notes.

One caveat specific to the container userland: while the base digest is
unchanged, the `apt-get` layers stay cached and a rebuild pulls in no package
updates. Patches for glibc, openssl and friends arrive only when the base pin
moves, which invalidates every layer beneath it. `--check` reports when that
digest has moved; treat it with the same urgency as Debian security updates on
a normal host.

The host itself is not managed here at all. `setup.sh` installs podman and its
dependencies but configures no `unattended-upgrades` and no timer. A rootful
podman vulnerability is a container-escape path on a machine holding spend keys,
so keep the host patched by whatever means you already trust.

## Wallet recovery material

After creating the wallets, `setup.sh` also prints and saves the material needed
to restore them, to `/etc/crypto-daemons/secrets/wallet-recovery.txt` (0600):

```bash
sudo ./setup.sh --print-recovery
```

**Only Monero has a mnemonic.** Bitcoin Core and Litecoin Core have never used
BIP39 seed phrases, so there is no 25-word backup to print for them. What the
script captures instead is the real equivalent:

| Chain | Recovery material | Saved to |
|---|---|---|
| Monero | 25-word mnemonic | `monero-default-wallet-recovery.txt` |
| Bitcoin | descriptors, each carrying the master private key | `bitcoin-wallet-descriptors.json` |
| Litecoin | wallet dump with the HD master key | `litecoin-wallet-dump.txt` |

Both Core exports require an unlocked wallet, so they are taken once at creation
time and the wallet is re-locked immediately afterwards. The Litecoin dump is
moved out of the chain data directory into the secrets directory, because
`dumpwallet` writes every private key in cleartext wherever it is told to.

This material is strictly more dangerous than the RPC credentials: it spends the
coins with no password at all. Until it is off the server, the wallet encryption
is decorative — the cleartext master keys sit in the same directory as the
wallets they protect. Copy it offline, verify that backup, then:

```bash
sudo ./setup.sh --shred-recovery
```

That shreds `wallet-recovery.txt`, `bitcoin-wallet-descriptors.json`,
`litecoin-wallet-dump.txt` and `monero-default-wallet-recovery.txt`, after
requiring you to type `SHRED`. It leaves the RPC credentials and wallet
passphrases alone, since the daemons need those to run.

Files left by an interrupted run or by an earlier, replaced wallet (`*.earlier-*`
in the secrets directory) hold spend keys too, and are listed and shredded with
the rest.

Three things to know before you do it:

* **The Monero mnemonic exists nowhere else on the host.** Afterwards it can
  only be recovered from the wallet itself, using `MONERO_WALLET_PASSWORD` from
  `rpc-credentials.env` with `monero-wallet-cli`. Stop the wallet RPC first, and
  type the password both times it is asked for:

  ```bash
  sudo systemctl stop monero-wallet-rpc
  sudo podman run --rm -it --network none --user 0 --entrypoint monero-wallet-cli \
    -v /srv/crypto-daemons/monero-wallet:/wallets \
    "$(sudo sed -n 's/^MONERO_IMAGE=//p' /etc/crypto-daemons/images.env)" \
    --wallet-file /wallets/default --offline seed
  sudo systemctl start monero-wallet-rpc
  ```
* **The Bitcoin and Litecoin exports are derived from their wallets**, so a
  later full run of `setup.sh` recreates them. Shred again after any such run.
* `shred` cannot promise much on a copy-on-write or journalling filesystem, or
  on flash with wear levelling. Treat it as closing the obvious hole, not as
  forensic erasure.

A Litecoin dump cannot be put back through this node: `importwallet` refuses on
a pruned one ("Importing wallets is disabled when blocks are pruned"). Restore it
on an unpruned Litecoin Core. Copying `wallets/default` back, with its passphrase,
works here as long as the blocks since that copy have not been pruned.

## Reboots

The Quadlet units carry `WantedBy=multi-user.target`, and the generator wires
them into the boot target, so all five services start again by themselves after
a reboot. Arti keeps its onion addresses, because the service keys persist in
`/srv/crypto-daemons/arti`.

Two things do not survive a restart:

* **The Bitcoin and Litecoin wallets come back locked.** `walletpassphrase`
  keeps the key in memory only. Receiving and address generation still work,
  but a send needs the wallet unlocked again.
* **Any Monero wallet closed over RPC stays closed** unless
  `monero-wallet-rpc` was started with `--wallet-dir`; the shipped unit uses
  `--wallet-file`, which reopens the wallet automatically at start.

The wallets themselves are loaded automatically: `setup.sh` writes a
`wallet=default` line into each Core config once the wallet exists.

## Connecting a client

Use a Tor SOCKS proxy on the client and standard HTTP Basic authentication.
Bitcoin and Litecoin RPC are authenticated with the generated `rpcauth`
credentials. Monero has two endpoints: the daemon's restricted RPC and a
separate, authenticated, spend-capable wallet RPC service.

For CryptoStore, the end of `connection-details.txt` says which box on the
store's Nodes page takes which value (see "Install").

Coins that arrive at an address the wallet has already spent from count like any
other. `setup.sh` used to create the Bitcoin and Litecoin wallets with
`avoid_reuse`, which hid such coins from the balance and from sends: a top-up to
an order after a sweep was seen by the store and could not be forwarded or
refunded. New wallets do not have the flag, and `setup.sh`, or an `update.sh`
that restarts the chain, clears it on an old one. Hidden coins then appear in the
balance. It does this once per wallet, says so when there was something to clear,
and prints the command that turns the flag back on. A flag you turn on afterwards
stays on (`/etc/crypto-daemons/avoid-reuse-settled` is the record).

To replace the RPC passwords, for example after they were shared by mistake:

```bash
sudo sed -i '/_RPC_PASSWORD=/d' /etc/crypto-daemons/secrets/rpc-credentials.env
sudo rm /etc/crypto-daemons/secrets/{bitcoin-rpcauth,litecoin-rpcauth,monero-rpc}.conf
sudo ./setup.sh
```

That makes new ones, restarts the daemons with them and prints them. Do both of
the first two commands: editing the credentials file alone changes what is
printed and not what Bitcoin and Litecoin accept. Never change a
`*_WALLET_PASSPHRASE` or `MONERO_WALLET_PASSWORD` line; those open the wallets.

Default receive addresses are in
`/etc/crypto-daemons/secrets/default-wallet-addresses.env`. RPC credentials
and the BTC/LTC wallet passphrases are in
`/etc/crypto-daemons/secrets/rpc-credentials.env`. The generated Monero
mnemonic is stored only in
`/etc/crypto-daemons/secrets/monero-default-wallet-recovery.txt`; copy it to
offline storage and then securely remove that server-side recovery file if your
operating model permits. Never place any of these values in shell history.

## Security posture

What this deployment enforces, and what it does not.

Enforced:

* Arti's SOCKS proxy — the one listener here that takes no credentials — is
  bound to its internal-bridge address rather than to `0.0.0.0`, so it does not
  also appear on the egress network. All three chains proxy through it, and
  all of them are on the internal network. On a host installed before this
  change, the deployed `arti.toml` keeps its old `socks_listen`; a re-run
  prints the diff to apply.
* No port is published to the host. Every listener exists only inside the
  private Podman networks; the only way in is an onion service.
* No daemon has a route to the internet at all. `crypto.network` is created
  `--internal --disable-dns`, so the Tor-only posture survives a bad config
  rather than depending on one — a wrong `proxy=` line fails closed instead of
  leaking. Arti alone is on `crypto-egress.network`, because it is the one
  process here that must reach the Tor network directly.
* **No container can open a connection to the host.** A Podman bridge has a
  gateway address that the host holds, so any service on the host that listens
  on `0.0.0.0` was reachable from inside, the internal network included.
  `crypto-host-guard.service` drops that in an nftables table of its own,
  `inet crypto_host_guard`, which names only this bundle's two bridges and
  subnets. No other rule on the host is read or changed. It is in place before
  the containers start, and goes back by itself within moments when something
  clears it (`systemctl reload nftables` starts with `flush ruleset`). The host
  can still reach the containers. Both `setup.sh` and `update.sh` install it. If
  it cannot be applied they say so and the nodes run without it. To remove it:
  `systemctl disable --now crypto-host-guard`, then
  `/usr/local/libexec/crypto-host-guard remove`.
* Bitcoin and Litecoin accept RPC only from Arti's address on their bridge,
  not from the whole subnet. Core always permits loopback in addition, which is
  what each container's own health check uses.
* All four RPC endpoints require credentials. Bitcoin and Litecoin use salted
  `rpcauth` hashes (the plaintext password is never stored in a file the daemon
  reads); Monero's daemon and wallet RPC use HTTP digest auth. Unauthenticated
  and wrong-password requests are rejected with 401.
* Every container runs with all Linux capabilities dropped, `no-new-privileges`,
  and a read-only root filesystem. State exists only in the mounted volumes.
* Daemon binaries are built from upstream signed releases, not third-party
  images. See the provenance table above.
* Secrets are mode 0600 in a 0700 directory, and both the wallet directories
  and the chain data directories are 0700.
* Every peer connection is made through Arti. Verify with `getpeerinfo`: each
  peer's `addr` is reached over SOCKS, and no connection originates from this
  host's own address.

Not enforced, and worth understanding before funding anything:

* **This is a hot wallet.** The RPC credentials, the Bitcoin/Litecoin wallet
  passphrases and the Monero wallet password all sit on the same host as the
  wallets. Anyone with root on the server can spend the funds. No amount of
  container hardening changes that.
* **Containers run as uid 0 inside their namespace.** Capabilities are dropped
  and privilege escalation is blocked, but a container-escape vulnerability
  would land as root. Running each daemon under a dedicated unprivileged uid
  would be a further improvement.
* **The spend-capable wallet RPC cannot be IP-restricted.** Bitcoin's and
  Litecoin's RPC now admit only Arti's bridge address, but `monero-wallet-rpc`
  has no equivalent option, so anything on the internal network — bitcoind
  included — can reach its port and attempt authentication. Splitting it onto a
  network of its own would fix that, at the cost of a third bridge; it is
  credentials and Tor that protect it today.
* **The Monero wallet RPC is spend-capable for its whole lifetime.** It has no
  per-request confirmation. Anyone who obtains its onion address *and* its
  credentials can transfer the balance. Bitcoin and Litecoin are better off
  here: their wallets stay encrypted and a send needs an explicit unlock.
* **The onion layer is not access-controlled by default.** Anyone who learns an
  onion address can reach the RPC port and attempt authentication, so treat the
  addresses as secrets. Restricted discovery closes this and is shipped ready to
  turn on — see "Restricted discovery" below. It is off by default because
  enabling it without first authorizing a client locks you out of that service.
* **Podman bridges are routable from the host itself.** Nothing is published,
  so nothing is reachable from the LAN, but root on this host can reach every
  container listener directly by IP. That is not a new exposure — root here can
  spend the coins anyway — but `ss -ltnp` showing no listener is a statement
  about the host's own ports, not about unreachability. It holds for the
  internal network too: its bridge carries the gateway address `10.89.0.1`
  even with no route out and no DNS (measured on netavark 1.16.1), and that is
  how the update check reaches Arti's SOCKS port. The same path is open to any
  local user, not only root, so treat a shell account on this host as able to
  use that proxy.
* **The daily update check goes through Tor by default, and is only as
  confined as its unit.** `UPDATE_CHECK_ROUTE=direct` (see "Which road the
  requests take") puts it back on the clearnet from this host's own IP, where
  the pattern of endpoints asked every day is itself distinctive. On a kernel
  without cgroup BPF, systemd ignores the unit's `IPAddressDeny=` and logs
  that it did; `update.sh`'s own routing still sends every request through
  Arti, but the kernel no longer backs it.
* **Peers are not restricted to onion.** Traffic is proxied, not onion-only, so
  Tor exit relays carry the clearnet portion of it and can read the unencrypted
  v1 P2P protocol. Add `onlynet=onion` to a chain's config if you would rather
  have a smaller peer set than an observable one; Bitcoin and Monero sustain
  that well, Litecoin does not.
* **Litecoin's provenance is weaker** than the other two — a single signature
  from an expired key. Its node is the least trustworthy component in this
  bundle.
* **The install itself is not routed through Tor.** The image builds fetch
  from Docker Hub, Debian's mirrors, crates.io and the three projects'
  download sites from this host's own address; see "Install".

## Restricted discovery

By default an onion address is the only thing standing between the internet and
an RPC login prompt. Restricted discovery adds a second gate: Arti encrypts
the service descriptor to a set of x25519 client keys, so a client without a key
cannot even find the service, let alone attempt to authenticate.

This bundle ships it ready but **off**, in two halves. `arti` is compiled with
the `restricted-discovery` cargo feature (see `containers/arti.Containerfile`),
and `config/arti.toml` carries the configuration commented out. Both halves
matter: Arti refuses to start on a configuration asking for client
authorization when the feature was not compiled in, which would take all four
services down at once. If your Arti image predates that Containerfile change,
rebuild before touching the config:

```bash
sudo ./update.sh --redeploy arti
```

Then authorize a client. The service names are `bitcoin-rpc`, `litecoin-rpc`,
`monero-rpc` and `monero-wallet-rpc`:

```bash
sudo ./setup.sh --add-rpc-client bitcoin-rpc laptop
```

That generates an x25519 keypair, records the public half in
`/srv/crypto-daemons/arti/authorized_clients/bitcoin-rpc/laptop.auth`, and
prints the private half once. The private key is never stored on the server;
capture it when it is printed. For a C-tor client it goes in
`ClientOnionAuthDir` as `<onion-address-without-.onion>:descriptor:x25519:<key>`.

A client that made its own key — every Arti client, CryptoStore's included —
brings the public half instead, and nothing secret is made or shown:

```bash
sudo ./setup.sh --add-rpc-client bitcoin-rpc store --public-key 'descriptor:x25519:<52 base32 characters>'
```

The key is checked before anything is written: `descriptor:x25519:` and 52
base32 characters, whose last must be `A` or `Q` (it carries one bit of key and
four that Arti requires to be zero). Lower case and a missing prefix are
accepted and normalised. A C-tor *client* line,
`<onion address>:descriptor:x25519:<key>`, is refused outright, because that is
a private key and has no business on this server. The same key under a second
name is refused too, so that removing one file cannot look like revoking a
client that the other still lets in.

Only then uncomment that service's `restricted_discovery.enabled` line and its
`key_dirs` block in `/etc/crypto-daemons/arti.toml`, and restart Arti. That file
is installed once and never reinstalled, so a later `setup.sh` run leaves your
edits in place.

Once a service has restricted discovery on, `--add-rpc-client` (either form)
restarts Arti itself so the new key takes effect, and reads Arti's log since
the restart: Arti names a key file there only when it could not use it, and
the command fails, quoting that line, if it did. A restart rather than a
reload because Arti reads these keys when it starts; with Arti 2.8.0 a SIGHUP
reloaded the configuration without any sign of rereading the key directory.
The restart makes all four onion services unreachable for a few minutes while
they republish. `RESTART_ARTI=no` skips it and leaves the new client locked
out until your own next `systemctl restart arti`.

**Enabling a service whose key directory is empty publishes a descriptor nobody
can decrypt, which locks you out of it.** Do one service, confirm you can still
reach it from a client holding the key, and only then do the rest.

The key format and directory layout follow C-tor's client-authorization
convention. Verify the first service end to end before converting the others,
and keep a way in — an unconverted service, or console access — while you do.

**An Arti client cannot use the key `--add-rpc-client` prints.** Arti as a
client has no way to accept a pasted private key; it makes its own with
`arti hsc key get` and prints the public half, as
`descriptor:x25519:<52 base32 characters>`. That is the case for any
application that reaches these nodes through its own Arti — CryptoStore's
included — and is what `--public-key` above is for. The private half never
leaves the client, which is the better arrangement anyway.

Treat restricted discovery as what Arti's own documentation calls it, a
denial-of-service resistance mechanism rather than access control: removing a
client's `.auth` file is not guaranteed to revoke a client that already found
the service, because the introduction points are not rotated when the list
changes. The RPC credentials remain the real lock.

## Important operating notes

* Arti runs as root inside its container, with every capability dropped, a
  read-only root filesystem and `application.allow_running_as_root` set; it
  refuses to start otherwise.  `HOME` is pointed at its state volume because it
  writes a port-info file there. If you
  would rather it ran unprivileged, add a dedicated UID to the image, set `User=`
  in `arti.container`, and `chown` `/srv/crypto-daemons/arti` to match.
* Arti enforces filesystem permission checks. `/etc/crypto-daemons/arti.toml`
  must not be group-writable and `/srv/crypto-daemons/arti` must be no wider
  than 0755, or Arti exits at startup. `setup.sh` installs both correctly.
* Arti's onion-service implementation is still developing.  Keep its version
  pinned and test an upgrade against a copy of this configuration before
  changing production keys.
* All three chains proxy every outbound connection through Arti and none of
  them restricts peers to onion.  None accepts inbound P2P connections.  RPC remains unauthenticated at the onion layer
  but is protected by daemon authentication; treat an onion address as private
  and rotate credentials if it is shared unexpectedly (see "Connecting a
  client").
* Bitcoin and Litecoin wallets are encrypted and start locked. A send requires
  an authenticated RPC call to unlock the selected wallet for a short period,
  then a send call, then `walletlock`. Monero wallet RPC remains a fully
  spend-capable hot wallet for its lifetime; protect its onion address and RPC
  credentials accordingly.
* The Bitcoin wallet is a descriptor wallet; the Litecoin wallet is a legacy
  wallet, because Litecoin Core 0.21 rejects descriptor wallets outright. Both
  are encrypted and both auto-load through a `wallet=default` line that
  `setup.sh` appends once the wallet exists.
* Pruned BTC/LTC nodes can only rescan as far back as the blocks they still
  hold -- roughly a month on Bitcoin and several months on Litecoin at the
  10 GB target. Do not import an older already-used key into these default
  wallets unless you have an appropriate rescan strategy or rebuild from an
  archival source.
* Each daemon container is given an explicit `--stop-timeout` (nine minutes for
  the three chains, four for the wallet RPC). Quadlet stops containers with
  `podman rm -f`, whose grace period is the container's own stop timeout —
  10 seconds by default — and *not* the unit's `TimeoutStopSec`, which only
  bounds how long systemd waits for that command. Without it both Core daemons
  are killed mid-flush on every restart and reboot and replay blocks on the way
  back up. If you add a daemon here, give it the same treatment.
* The three chain units carry `Wants=arti.service`, not `Requires=`. The
  Tor-only guarantee comes from `crypto.network` having no route out, so a
  daemon fails closed whether or not Arti is running; `Requires=` would add no
  safety while dragging all three chains through every Arti restart. Measured:
  restarting a unit restarts everything that `Requires=` it.
* **Arti is always SIGKILLed on stop.** It does not exit on SIGTERM in this
  configuration, so podman falls back to a kill after its 10-second grace and
  the container reports 137. Raising the stop timeout to 30 or 60 seconds, and
  adding `--init` so Arti is not PID 1, were both measured and changed nothing,
  so the default is left alone rather than making every shutdown slower for the
  same outcome. `SuccessExitStatus=137` in the unit keeps that expected kill out
  of `systemctl --failed`; the tradeoff is that a genuine OOM kill of Arti also
  reads as success, which `Restart=always` and the restart counter still expose.
  Arti's state under `/srv/crypto-daemons/arti` therefore has to tolerate an
  abrupt stop — one more reason the README asks you to back it up.
* `setup.sh` and `update.sh` note the ID of every `localhost/crypto-*` image
  before they build, and once the restarted services answer they remove, by
  that exact ID and without force, each one no current tag points at any more
  — the old tag after a version bump, and the now-untagged image after a base
  refresh rebuilt under the same tag. They report how many went, and name any
  that podman kept because a container still uses it. Nothing outside those
  four repositories is ever a candidate, so there is no `podman image prune`
  here: it acts on the whole host, which may not be dedicated to this. The
  layers of arti's Rust build stage are not reachable from those IDs and stay
  behind as build cache — they are what lets a re-run skip recompiling arti.
  After several Arti versions they are worth reclaiming by hand, by ID, with
  `podman images -a`.
* Changing `prune` is not retroactive. Raising it keeps more from the restart
  onwards; blocks already deleted are gone, so a freshly raised target takes a
  full window to become useful. Lowering it prunes back down immediately.
  Neither direction needs a reindex, but going from pruned to unpruned does
  require a full re-sync. To change it on a running host, edit
  `/etc/crypto-daemons/{bitcoin,litecoin}.conf` and restart the two services;
  `update.sh` does not touch configs, and re-running `setup.sh` would reinstall
  them from this bundle.
* Back up `/srv/crypto-daemons/arti` as it holds the onion-service keys under
  `state/`, and any client authorizations under `authorized_clients/`.
  Back up daemon data only if the re-sync cost matters; do not back up it as a
  substitute for wallet-key backups.
* For an already-synced Monero data directory, `prune-blockchain=1` marks data
  prunable but does not immediately make its LMDB file smaller. Stop Monero and
  use the version-matched `monero-blockchain-prune` tool with a verified backup
  before expecting reclaimed host disk space.
* Every container carries a health check, and all of them are **report-only**:
  a failure shows in `podman ps` and `systemctl status` but restarts nothing.
  That is deliberate — a subtly wrong check that restarts a money-handling
  daemon is worse than no check at all. Once you have watched one be accurate
  on your host, add `HealthOnFailure=kill` to that unit to make it act. Bitcoin
  and Litecoin are checked with their own `-cli` against the cookie the daemon
  writes; Monero, its wallet RPC and Arti are checked with a TCP connect,
  because an RPC call there could fail on credentials and report a healthy
  daemon as sick.
  Those three TCP checks were written with double quotes until this was run
  through Debian 13's Quadlet, which drops a double quote that ends a value:
  podman received `bash -c "exec 3<>/dev/tcp/…` with no closing quote, `/bin/sh`
  rejected it, and Arti, Monero and the wallet RPC showed `unhealthy` for
  ever. They are single-quoted now. A host installed earlier gets the fixed
  units from its next `setup.sh` or `update.sh --redeploy`, and each service
  takes its fixed check on its next restart.
* The daemon units order themselves `After=time-sync.target`, and `setup.sh`
  enables `systemd-time-wait-sync` so that target is actually reached — on its
  own the ordering is a no-op, because nothing pulls that target in by default.
  `setup.sh` also drops in a `TimeoutStartSec=5min` for that unit: it waits
  indefinitely by default, and since every container orders itself behind the
  target, an unreachable NTP server would otherwise hold the entire deployment
  at boot rather than starting it with a slightly wrong clock.
  If the host uses chrony or ntpsec instead of `systemd-timesyncd`, `setup.sh`
  says so and leaves clock synchronisation to you. Both Core daemons and Monero
  handle a badly skewed clock poorly.
* Review firewall rules separately.  This bundle publishes no ports, and apart
  from its own `crypto_host_guard` table (see "Security posture") it does not
  touch the host's firewall.
* To update an image, use `update.sh` (see "Applying security updates"), and
  read the chain's upgrade notes first. `/etc/crypto-daemons/images.env`
  records exactly which images the installed units run.

## Checks

```bash
sudo systemctl status arti bitcoin litecoin monero monero-wallet-rpc
sudo podman ps --format 'table {{.Names}}\t{{.Status}}'
sudo ss -ltnp
sudo journalctl -u arti -u bitcoin -u litecoin -u monero -u monero-wallet-rpc -f
```

`ss` should show no listener added by this bundle on the host.  All listeners
exist only inside the private Podman networks.  `podman ps` shows each
container's health state alongside its uptime.

To confirm the internal network really has no way out — this should fail, and
the DNS lookup should fail too:

```bash
sudo podman exec bitcoin bash -c 'exec 3<>/dev/tcp/1.1.1.1/443' ; echo "exit=$?"
```

To confirm no container can reach the host, with a listener on the host that
they could otherwise connect to (the second command should time out):

```bash
sudo nft list table inet crypto_host_guard
sudo podman exec bitcoin timeout 5 bash -c 'exec 3<>/dev/tcp/10.89.0.1/22' ; echo "exit=$?"
```

To see which network each container is on:

```bash
sudo podman ps --format '{{.Names}}' | xargs -I{} sh -c 'printf "%-18s " {}; podman inspect {} --format "{{range \$k, \$v := .NetworkSettings.Networks}}{{\$k}} {{\$v.IPAddress}} {{end}}"; echo'
```
