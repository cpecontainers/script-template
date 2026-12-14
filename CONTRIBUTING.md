# Contributing

Fixes, and results from gateway firmware this has not been run on, are
welcome. For anything larger, open an issue first.

```bash
sh tests/run.sh                      # end to end, in Alpine (needs Docker)
docker run --rm -v "$PWD:/mnt:ro" koalaman/shellcheck:stable -s sh /mnt/loader/loader.sh /mnt/runner/runner.sh /mnt/isp/release.sh
```

Everything that runs on a gateway is POSIX `sh` with the tools busybox
offers, and is tested under busybox. A change that uses a tool not every
gateway has says which, and what happens without it.

A recipe line names a public source for what its command does. A
command that changes anything on the gateway, or starts a WiFi scan, is
not accepted.

Write only about firmware whose source is public or behaviour reachable
through a standard interface. Do not describe a vendor's firmware
internals, and do not include an operator's name, a serial number, an
address or a credential anywhere.

Pull requests are squash-merged, so the title becomes the commit
subject: `type(area): summary`.
