# script-template

A starting point for an app on a gateway with no app runtime: a loader a
vendor builds into firmware once, a runner that collects what a recipe
names, a tool for the ISP to sign releases, and a receiver for the
reports. All of it is POSIX shell for busybox, except the receiver.

It is a sample, for the gateways nothing else reaches: closed vendor
firmware built on a chipset maker's SDK, with no app runtime, no USP
Broker and no package manager, where what an app has is a shell, an HTTP
client and the chipset's own tools. The vendor builds the loader into
such a firmware once; everything after that arrives signed. On a gateway
that has anything better, use it: a container, the data model over USP
or TR-069, or the firmware's own packages.

[app-template](https://github.com/cpecontainers/app-template) is the
same for a gateway that can run a container. Read
[Apps on gateways with no app runtime](https://cpecontainers.io/guides/legacy/)
for how this fits a vendor and an ISP, and
[Release, recipe and report formats](https://cpecontainers.io/guides/formats/)
for the files it reads and writes.

## What is here

| Path | Runs on | What it does |
|---|---|---|
| `loader/loader.sh` | The gateway, built into firmware | Fetches the ISP's manifest, checks its signature with `usign` or `openssl`, checks every file's hash, runs the app from tmpfs, follows new releases, falls back when one dies at once, stops on a manifest that names no file |
| `runner/runner.sh` | The gateway, fetched by the loader | The app: runs the recipe's commands and reads its files, and sends the output as it was, in a report |
| `recipes/example.recipe` | | What this example collects: load, memory, uptime, interface counters and link state |
| `isp/release.sh` | The ISP's signing machine | Writes and signs a manifest naming the app and recipe by hash |
| `receiver/receiver.py` | A server | Checks each gateway's credential, reads the report format strictly and keeps each report as it came |

Make an app by changing the recipe, and the name and description in
`app.yaml`. The runner stays the same: what an app collects is data, in
a recipe signed with the release, so changing it needs no new code.

## What it refuses

Tested end to end under busybox, every case in `tests/scenarios.sh`:

- a manifest not signed by one of the ISP's keys;
- a manifest whose sequence is lower than one already run;
- a manifest past its expiry;
- a file or recipe whose hash or size differs from the manifest;
- a recipe line holding a shell metacharacter. Commands run with their
  arguments as written, never through a shell.

Every download and every report has a time limit that the scripts
enforce themselves, since not every HTTP client on firmware can time out
every stage of a request: the loader's `timeout` setting, 120 seconds by
default, and 60 seconds for a report.

A release that exits within a minute of starting is marked bad and the
one before it put back. A manifest that names no file stops the app.
Until the gateway's clock is set the loader checks nothing, since it
cannot judge an expiry.

## Seen working

OpenWrt is the stand-in here, not the target: it is open, so anyone can
run the same test again, and its busybox userland is close to what
closed firmware ships. Nothing below says how a given vendor's firmware
will behave; each such firmware gets its own result when it is run.

**OpenWrt 24.10.8** (x86-64, emulated in
[cpe-labs](https://github.com/ispx-limited/cpe-labs)), release 0.1.1 as
published, using only the tools the firmware ships, apart from the
virtual radios the WiFi recipe reads:

- the manifest checked with `usign`, the only key installed being a
  usign public key;
- files fetched and reports sent with `uclient-fetch`, the reports
  compressed with `gzip`;
- the example recipe, and then a recipe reading WiFi through `iw` on two
  virtual radios, one an access point with the other associated to it,
  taken up by the running loader as a new release;
- a manifest naming no file stopped the app;
- about 1 MB resident for each of the loader and the runner, both
  busybox `sh`, and 80 KB in tmpfs.

The record is in `compatibility.yaml`.

**Alpine 3.20** (busybox `sh` and `wget`, `openssl`): everything in
`tests/scenarios.sh`, in CI.

## What a gateway needs

- busybox `sh`, `sed`, `awk`, `head`, `wc` and `sleep`, present on
  almost every firmware.
- `curl`, `uclient-fetch` or busybox `wget`.
- `usign`, or `openssl` 1.0 or later, for the signature.
- `sha256sum`, or `openssl` in its place.
- Optional: `gzip`, used only with `curl` or `uclient-fetch`.

What each client lacks, found on firmware and allowed for here:

- busybox `wget` sends a file only up to its first NUL byte, so reports
  sent with it are not compressed, and a command whose output holds a
  NUL byte makes a report the receiver refuses.
- `uclient-fetch` does not answer an authentication challenge to a
  POST, and sends the body chunked. The runner sends its credential with
  every request, and the receiver reads chunked bodies.
- Busybox builds often leave out `base64`, `cksum` and `od`; the runner
  and loader use `awk` instead.

## Limitations

- **Times are whole seconds.** busybox `date` has no finer clock, so a
  section's duration is a multiple of 1000 milliseconds.
- **One report kept.** A report that cannot be sent is kept until the
  next, and only one: memory on a gateway is not a queue.
- **It runs as part of the firmware**, usually as root, with no container
  around it. That is why everything it runs is named in a signed recipe,
  read-only and checked.
- **Sequence numbers are forgotten at a reboot.** The manifest's expiry
  bounds how long an old one can be replayed; keep it short.
