# Pairing protocol

How another machine (the "Mac" below, though nothing is specific to one) gets a device key
from voxl, while someone runs `voxl pair` on voxl's machine. `src/pair.rs` is the server's
side and `tests/pair.py` has a complete client.

```
Mac                                   voxl                          terminal
 │ TLS: takes any certificate, notes    │                              │
 │ its SHA-256                          │ ◄── voxl pair opens pairing ─┤
 ├─ /pair/start: name, commitment ────► │                              │
 │ ◄───────────── pairing ID, nonce ────┤                              │
 ├─ /pair/reveal: its own nonce ──────► │                              │
 │ shows the code                       ├── "Mac" wants to pair ─────► │
 ├─ /pair/result, once a second ──────► │ ◄── the code, typed ─────────┤
 │ ◄───────────────────── the key ──────┤                              │
 ├─ /pair/confirm: the key ───────────► │ stores the key's hash        │
 │ ◄────────────────────── paired ──────┤── Paired. ─────────────────► │
 │ the user, having seen "Paired.",     │                              │
 │ clicks Done: only now it trusts      │                              │
 │ the certificate and stores the key   │                              │
```

## Why it's safe

The Mac can't check voxl's self-signed certificate, so someone on the network could stand in
the middle with a certificate of their own. The code covers the certificate each side sees,
so then the Mac shows a different code from the one voxl expects.

Six digits could be searched for a match, so neither side can influence the code once it
knows the other's nonce: the Mac commits to its nonce before it sees voxl's, and voxl sends
its nonce before it sees the Mac's. An attacker is left with guessing, at one in a million
for each request. voxl allows 10 requests and 3 wrong codes per `voxl pair`.

voxl never sends the code, and doesn't accept it over the network. It's only typed on
voxl's machine.

## Endpoints

HTTPS only, at voxl's usual port. All are `POST` with a JSON object of at most 2048 bytes as
the body, and answer with JSON. Binary values are lowercase hex. Ignore fields you don't
know.

They exist only while `voxl pair` runs, for at most 5 minutes. Otherwise, and over plain
HTTP, they answer like any unknown path: `401` without a JSON body (`404` if voxl's login is
off). Requests with an `Origin` header, which only web pages send, get the same answer. As
everywhere in voxl, a `Host` that is neither an IP address nor `localhost` gets a `403`, so
connect to the IP address, not the `.local` name.

| Request              | Body                                                         | Answer (`200`)                                                   |
| -------------------- | ------------------------------------------------------------ | ---------------------------------------------------------------- |
| `POST /pair/start`   | `name`: 1 to 256 bytes of UTF-8; `commitment`: 64 hex digits | `pairing`: this request's ID; `nonce`: 64 hex digits             |
| `POST /pair/reveal`  | `pairing`; `nonce`: 64 hex digits                            | `{"status":"waiting"}`                                           |
| `POST /pair/result`  | `pairing`                                                    | `{"status":"waiting"}` or `{"status":"approved","key":"voxl_…"}` |
| `POST /pair/confirm` | `pairing`; `key`                                             | `{"status":"paired"}`                                            |

The pairing ID is what shows that later requests come from the same client. Treat it like
the key: don't log or show it. The same goes for the nonces and the code.

### Errors

`{"error":"…"}` with one of these:

| Status | `error`           | Meaning, and what to do                                                                                                 |
| ------ | ----------------- | ----------------------------------------------------------------------------------------------------------------------- |
| `400`  | `bad_request`     | malformed, or out of order                                                                                              |
| `408`  | `too_slow`        | the body took more than 5 seconds                                                                                       |
| `409`  | `busy`            | `start`: another device is pairing, try again in a few seconds. `result`, `confirm`: the key is being stored, ask again |
| `410`  | `wrong_code`      | a wrong code was typed; this request is over                                                                            |
| `410`  | `refused`         | the user turned the request down                                                                                        |
| `410`  | `timed_out`       | a time limit below ran out                                                                                              |
| `410`  | `wrong_nonce`     | the nonce doesn't match the commitment                                                                                  |
| `410`  | `unknown_pairing` | no such request                                                                                                         |
| `413`  | `too_large`       | the body is over 2048 bytes                                                                                             |
| `429`  | `slow_down`       | too many requests; wait a second                                                                                        |
| `500`  | `internal`        | voxl couldn't make or store the key; its terminal says why. This attempt is over, see below                             |

After a `410`, start again from `/pair/start` with a **new** nonce when the user clicks Pair
again. The same goes for a `500`; after one from `confirm`, pairing has closed too, and the
terminal says which of these it was:

- Storing the key failed before it could take effect: nothing was paired.
- Storing it failed or hung at the last moment: it's unconfirmed, and the key may work even so.
  The terminal says how to remove the device.

The `500` is the same for both, and so is what to do: forget the key and don't offer Done.

A `401` or `404` without this JSON means pairing isn't open: ask the user to run
`voxl pair`.

### Limits

- One request at a time. It's dropped if its nonce isn't revealed within 10 seconds, if the
  Mac doesn't ask for the result for 15 seconds, if its code isn't typed within 2 minutes, or
  if the key isn't confirmed within 30 seconds.
- 10 requests and 3 wrong codes per `voxl pair`; then pairing closes. Requests count whoever
  makes them, so someone on the network can use up all 10 and end pairing early. That lets
  nobody in, and `voxl pair` can be run again, but expect it: to the Mac it looks like pairing
  isn't open.
- Each address (each /64 for IPv6) gets 4 requests a second after a burst of 20, and 4 at a
  time. 32 are handled at a time overall.

## The code

`SHA-256` and `‖` (joining bytes) are all it needs. The labels are ASCII and end in one zero
byte.

```
commitment = SHA-256("voxl-pair-commit-v1\0" ‖ client_nonce)

digest = SHA-256("voxl-pair-code-v1\0"
                 ‖ certificate_sha256      32 bytes
                 ‖ client_nonce            32 bytes
                 ‖ server_nonce            32 bytes
                 ‖ length of name          4 bytes, big-endian, in bytes
                 ‖ name)                   UTF-8, exactly as sent

code = (first 8 bytes of digest, as a big-endian integer) mod 1 000 000, as 6 digits
```

- `certificate_sha256` is of the whole DER encoding of the leaf certificate from the TLS
  handshake: all 32 bytes, not the short `fp` from mDNS.
- `client_nonce` is 32 bytes from the system's secure random generator, new for every
  `/pair/start`.
- Don't normalize the name between sending it and hashing it. voxl cleans it only to show it.
- Keep leading zeros. Show the code as `482 913`; the terminal takes it with or without the
  space.

### Test vectors

`00..1f` stands for the 32 bytes `00 01 02 … 1f`, and so on.

With `client_nonce` = `20..3f`, `commitment` =
`53b8163530012aafa129a7615a206260b5bc298bf2b731c2f17b1a75c6baf8e5`.

| `certificate_sha256` | `client_nonce` | `server_nonce` | `name`                 | first 8 bytes of `digest` | code     |
| -------------------- | -------------- | -------------- | ---------------------- | ------------------------- | -------- |
| `00..1f`             | `20..3f`       | `40..5f`       | `Darren's MacBook Pro` | `7b3a7553ed6db846`        | `480326` |
| `00..1f`             | `20..3f`       | `40..5f`       | `Büro 💻` (10 bytes)   | `a130cdd8e230d67e`        | `990654` |
| `01..20`             | `20..3f`       | `40..5f`       | `Darren's MacBook Pro` | `6a82bd5bc0f9387b`        | `978491` |
| `SHA-256("abc")`     | 32 × `ff`      | 32 × `00`      | `Mac`                  | `7e27fd626f0e1e4e`        | `454094` |
| `00..1f`             | `20..3f`       | `40..5f`       | `Mac 56`               | `5416091679bde774`        | `000244` |

## What the Mac must do

1. **Pin the certificate for the attempt.** Accept whatever certificate the connection for
   `/pair/start` presents, note its SHA-256, and require the same one on every later
   connection of this attempt. If it changes, give up. Send nothing secret before Done: no
   password and no older key.
2. **Commit first.** Send `/pair/start`, and reveal the nonce only after its answer arrived.
   Never use a nonce for a second `/pair/start`.
3. **Show the code** once `/pair/reveal` succeeded, with "type this on the other machine".
   Don't ask the user to compare codes: typing it is what keeps them from skipping the check.
4. **Ask `/pair/result`** about once a second. When it has the key, keep it in memory only.
5. **Send `/pair/confirm`** with the key straight away. The key doesn't work before that.
6. **Wait for Done.** Tell the user: "Click Done only if the other machine says Paired."
   Until then store nothing and don't trust the certificate. After Done, store the key in the
   keychain together with the certificate's full SHA-256, and send the key only to a server
   that presents exactly that certificate.

**Why Done is needed.** Nothing the Mac receives proves that it's talking to the right
machine. A fake one can take any request, never check a code, hand out a made-up key and
claim success. The Mac would then trust the fake's certificate, and stream someone else's
desktop or send it what the user types. The real machine's terminal is the only place the
fake can't write to. So "Paired." there, read by the user, is the proof. The Mac must
not skip Done, click it after a timeout or preselect it with the Return key.

If the user cancels instead, forget the key and the certificate. If the other machine said
Paired before that, it doesn't hear of the cancelling: the device stays in its `voxl devices`,
never used, until someone removes it with `voxl devices remove <name>`. Tell the user so.

## Lost connections

A key works only once voxl stored its hash, which happens when the Mac sends the key back in
`/pair/confirm`. One that got lost on the way was never valid, so there's nothing to revoke.

| What got lost             | What to do                                                                           |
| ------------------------- | ------------------------------------------------------------------------------------ |
| the answer to `start`     | start again with a new nonce; `409` until voxl drops the old request (10 seconds)    |
| the answer to `reveal`    | send the same `reveal` again                                                         |
| the answer to `result`    | ask again: the same client gets the same key until it confirms it, within 30 seconds |
| the request for `confirm` | send it again                                                                        |
| the answer to `confirm`   | see below                                                                            |

**The answer to `confirm`.** Once the key is stored pairing closes, so sending `confirm` again
gets a `401`, or a `404` with voxl's login off. So does a key that wasn't stored because
pairing ended first. To tell them apart, on the pinned certificate:

1. `GET /stats` without an `Authorization` header. A `401` means the login is on; a `200` means
   it's off.
2. Login on: `GET /stats` with `Authorization: Bearer <key>`. A `200` means the key was
   stored. A `401` means it wasn't: forget it and start again.
3. Login off: voxl lets every request in and doesn't look at keys, so a `200` says nothing
   about this one. The Mac can't find out; only the terminal can tell.

In both cases that's only what a server claims, and a fake one can claim it too. It decides
whether to give up, never whether pairing worked. The user must see `Paired.` in the terminal
before clicking Done, with the login on or off. If the terminal says anything else, the user
cancels.

**When `voxl pair` ends early.** Ctrl-C, the time limit and voxl exiting cancel pairing until
just before voxl replaces its devices file with the one that has the key's hash. Up to there
nothing is stored, and `confirm` answers as if pairing were closed. From there on it can't be
cancelled, although the key only works once the file is replaced. That normally takes
milliseconds, and then the terminal says `Paired.`, even after Ctrl-C.

Nobody waits forever for a disk that hangs. If pairing is cancelled before that point, `confirm`
is answered within about a second, even if voxl is still busy storing. A new `voxl pair` can
start meanwhile. If the old write still blocks the file 5 seconds after the new `confirm`, that
one answers `500`, and nothing was paired. After that point:

- After about 5 seconds the terminal says that it's unconfirmed whether the device was paired, and
  `confirm` answers `500`. If the file turns out to be replaced just as the time runs out, it
  says `Paired.`, which is true.
- After Ctrl-C, `voxl pair` waits up to 3 seconds for voxl to say how it ended, then says that
  it's unconfirmed.
- voxl puts off exiting for up to 2 seconds to finish. If that isn't enough, or voxl is killed,
  the terminal says that it's unconfirmed.

If voxl exits, `confirm` may get no answer at all, whenever that happens.

On Windows, while no device has been paired yet and an old write still blocks the file,
`voxl pair` and `voxl devices` fail after 5 seconds, saying that it stays locked. Try again later.

**Settling an unconfirmed result.** The Mac forgets the key, whatever happened, so all that's
left is to remove the device if it was stored. Run `voxl devices` on voxl's machine, and if it's
listed, `voxl devices remove <name or ID>`. If it isn't, it can still turn up while voxl is
storing it. Until that's over, `voxl pair` refuses to start; once it starts again, or voxl has
exited, the list is final.

**How long to wait for `confirm`.** It normally answers at once. With a slow disk, or another
voxl changing the same file, it can take 10 seconds, so give it 15. After that, treat its answer as
lost.
