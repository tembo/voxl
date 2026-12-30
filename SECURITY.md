# Security

## Reporting a vulnerability

Report vulnerabilities privately on GitHub: open the repository's **Security** tab and
choose **Report a vulnerability**
([direct link](https://github.com/tembo/voxl/security/advisories/new)). Please don't
open a public issue. Say which version (`voxl --version`) and platform you found it on,
and how to reproduce it. We'll confirm we got it and keep you posted while we fix it.

## Supported versions

Fixes go into the latest release, so upgrade to get them.

## What voxl protects, and what it leaves to you

Whoever signs in to voxl gets the desktop it streams: they see the screen and, unless
voxl runs with `--read-only`, type, click, use the clipboard and move files. So:

- **Login:** on by default. Every request needs the password except the page's scripts
  and assets and `/healthz`. Without `--basic-auth-password` or `VOXL_PASSWORD`, voxl
  makes up a random 128-bit one when it starts. A `?token=` link carries the password,
  so treat the link like the password. `--enable-basic-auth=false` turns the login off;
  only do that behind a proxy that signs people in itself.
- **Paired devices:** each has its own random 256-bit key, accepted like the password but
  only in a header, and only over HTTPS or from the same machine. Requests
  through a proxy on the same machine count as coming from it, so a TLS proxy there must
  not accept plain HTTP from other machines. voxl stores only the keys' SHA-256.
  `voxl devices remove` disconnects a device, but doesn't keep it out with
  `--enable-basic-auth=false`. Commands reach a running voxl over a local socket or pipe
  that only the same user can open.
- **Pairing:** only while `voxl pair` runs in a terminal, for at most 5 minutes, and only over
  TLS, four `/pair/` endpoints answer without signing in. A device gets a key once
  the code it shows is typed in that terminal. The code covers the certificate the device
  sees, so it doesn't match with someone in the middle. Anyone on the network can use up
  the few requests a `voxl pair` allows, which ends pairing but lets nobody in.
  [docs/pairing.md](docs/pairing.md) has the details.
- **TLS:** voxl serves plain HTTP. Away from localhost, put it behind a TLS proxy or an
  SSH tunnel, or the password and the stream cross the network unencrypted.
- **Listen address:** on Linux voxl listens on `0.0.0.0`, since a VM's display usually
  sits behind its platform's proxy. On macOS and Windows, where it streams your own
  screen, it listens on `127.0.0.1`. `--addr` changes either.
- **Other sites:** voxl only answers requests for an IP address, `localhost` or a host
  `--allowed-hosts` names, and turns away browsers' requests from other sites' pages
  unless `--allowed-origins` names them. That keeps out DNS rebinding and pages that
  open a WebSocket to voxl.
- **Files:** the Files panel only reaches `--files-root` (`$HOME` by default); nothing
  outside it is reachable. `--file-transfers=none` turns transfers off.
- **Watch-only viewers:** `--read-only` refuses input, clipboard writes, the
  microphone, uploads and resizing.
