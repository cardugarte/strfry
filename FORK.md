# Fork-Specific: Travelsats Deployment

Fork of [`hoytech/strfry`](https://github.com/hoytech/strfry), deployed to two
environments from one branch.

## Branch model

| Branch | Role |
|---|---|
| `master` | Mirror of `upstream/master`. Do not commit here. |
| `travelsats` | **The deployment branch.** Both Fly and Coolify build from it. |

One branch serves both because the two deployments run identical code and
differ only in configuration. What makes that possible is that `strfry.conf`
is rendered at startup rather than baked in — see below.

```bash
git remote add upstream https://github.com/hoytech/strfry.git   # one-time
git fetch upstream && git checkout master && git merge --ff-only upstream/master
git checkout travelsats && git rebase master
```

## Why the config is rendered, not committed

NIP-42 validates auth challenges against `relay.auth.serviceUrl`. That URL is
necessarily different per environment, so a single literal `strfry.conf` would
break AUTH on whichever deployment did not own the URL.

`docker-entrypoint.sh` copies `strfry.conf`, applies any variables that are
set, and execs strfry against the result. **Every variable is optional and an
unset one keeps the file's existing value**, so an environment that sets
nothing renders a byte-identical config. This is what lets Fly keep working
untouched.

| Variable | Overrides |
|---|---|
| `STRFRY_SERVICE_URL` | `relay.auth.serviceUrl` — required for NIP-42 |
| `STRFRY_RELAY_NAME` | NIP-11 name |
| `STRFRY_RELAY_DESCRIPTION` | NIP-11 description |
| `STRFRY_RELAY_PUBKEY` | NIP-11 pubkey |
| `STRFRY_RELAY_CONTACT` | NIP-11 contact |
| `STRFRY_DB` | LMDB directory |
| `STRFRY_BIND` | listen interface |
| `STRFRY_WRITE_POLICY_PLUGIN` | `relay.writePolicy.plugin` |
| `STRFRY_ALLOWED_PUBKEYS` | read by the plugin itself, not by strfry |
| `STRFRY_MEMBERS_*` | read by the plugin itself; opt-in members source, see [Members source](#members-source-opt-in-the-dev-relay-only) |

## Write policy

strfry has no config equivalent to nostr-rs-relay's `restricted_writes`;
policy lives in plugins. `policy/whitelist.sh` accepts writes only from the
pubkeys in `STRFRY_ALLOWED_PUBKEYS` (comma-separated hex, not npub) and
**fails closed** — an empty list rejects everything.

It runs as one streaming `jq` process (in front of which the optional members source puts a thin reader, see below), not a per-event shell loop: strfry blocks
waiting for the plugin's answer before sending the next event, so spawning a
process per event would become the relay's write ceiling. `jq` is installed in
the runtime image for this.

### Kind 1059 gift wraps are exempt from the author whitelist

NIP-59 signs every gift wrap with a fresh one-time key, so an author whitelist
can never admit one. `policy/whitelist.sh` therefore accepts kind 1059 from
**any** author as long as it has **exactly one** `p` tag naming a member
(a **whitelisted** pubkey, 64 hex characters, case-insensitive): the relay is an inbox for members only,
and external NIP-17 clients may still write to a member. Wraps addressed to
non-members, with several `p` tags, or with a missing or malformed `p` value,
are rejected; every
other kind still needs a whitelisted author. Reads of kinds 4 and 1059 stay
NIP-42 gated (`restrictedReadKinds`, `restrictReadToInvolvedPubkey` in
`strfry.conf`), so only the recipient can fetch a wrap. Residual risk: anyone
can still write wraps addressed to a member, bounded only by
`maxEventSize = 65536`; this fork has no per-IP limits. Test without strfry:
`bash policy/whitelist.test.sh`.

Owner verification (placeholders in angle brackets):

```
RELAY=wss://relay.travelsats.ar   # or wss://relay-dev.travelsats.ar
RECIP=<recipient_pubkey_hex>
nak event -k 1059 -c "test-wrap" -p "$RECIP" --sec "$(nak key generate)" "$RELAY"   # expect OK
nak event -k 1 -c "should-fail" --sec "$(nak key generate)" "$RELAY"                 # expect blocked: not on write whitelist
nak req -k 1059 -p "$RECIP" "$RELAY"                                                 # expect auth-required (use websocat if nak hangs)
```

Deploy: on Fly run `fly config validate --config ./fly.toml --strict`, then
`fly deploy --config fly.toml` from a checkout of the new tag. On Coolify push
the tag (next is `v1.1.1-ts.5`; `v1.1.1-ts.4` is already taken), wait for the GHCR build, bump the image tag,
and redeploy.

### Kind 24133 (NIP-46 remote signer) is exempt from the author whitelist

A remote signer and the app talk through kind 24133 events signed by keys that
are never members: the app's throwaway client key and the signer's own key.
`policy/whitelist.sh` therefore accepts kind 24133 from **any** author as long
as it has **exactly one** `p` tag holding a 64-hex pubkey (case-insensitive).
Unlike gift wraps, the `p` value does not have to be a member, because neither
party of the pairing is one. Events with no `p` tag, several, or a malformed
value are rejected. Kind 24133 is ephemeral: strfry forwards it to live
subscribers and never stores it. Reads are not restricted: the content is
NIP-44 encrypted to the recipient, and gating reads would require both NIP-46
parties to authenticate with NIP-42, which common signers do not do. Residual
risk: anyone can send kind 24133 traffic through the relay, bounded by the
`strfry.conf` size limits; this fork has no per-IP limits.

```
nak event -k 24133 -c "test" -p <any_pubkey_hex> --sec "$(nak key generate)" "$RELAY"   # expect OK
nak event -k 24133 -c "test" --sec "$(nak key generate)" "$RELAY"                        # expect blocked: not on write whitelist
```

### Members source (opt-in; the dev relay only)

`policy/whitelist.sh` can also admit **members**: pubkeys it fetches over HTTPS
from a URL the operator configures. It is **off unless `STRFRY_MEMBERS_URL` is
set**. With it unset (or empty) the script ends in the same `exec jq` as before
and behaves exactly as described above, so Fly is unaffected.

> **Production must leave `STRFRY_MEMBERS_*` unset.** `fly.toml` does not set
> them and must not. Production admits only `STRFRY_ALLOWED_PUBKEYS` (plus
> gift wraps addressed to it). Check before any Fly deploy:
> `rg STRFRY_MEMBERS fly.toml` prints nothing.

**The rule, when the source is on.** An event is accepted when its author is in
`STRFRY_ALLOWED_PUBKEYS` or in the members list. A kind 1059 gift wrap is
accepted when it has exactly one `p` tag and that pubkey is in
`STRFRY_ALLOWED_PUBKEYS` or in the members list (same shape rules as before).
A kind 24133 event is accepted under the shape rule above, members or not.
Everything else is refused with `blocked: not on write whitelist`, unchanged.
Reads are untouched: only kinds 4 and 1059 are read-restricted.

The plugin is agnostic about *who a member is*. It admits whatever pubkeys the
URL returns. The Travelsats rule, "an account that belongs to a club", lives in
the URL the operator sets:

```
<SUPABASE_URL>/rest/v1/user_view?select=pubkey&club=not.is.null&order=pubkey.asc
```

(`order=pubkey.asc` keeps paging stable.) The URL is read with the public anon
key as `STRFRY_MEMBERS_APIKEY`.

| Variable | Default | Meaning |
|---|---|---|
| `STRFRY_MEMBERS_URL` | unset | Source URL. Unset or empty = feature off. |
| `STRFRY_MEMBERS_APIKEY` | unset | Optional. Sent as `apikey:` and `Authorization: Bearer`. |
| `STRFRY_MEMBERS_REFRESH_SECONDS` | `60` | Background refresh interval. |
| `STRFRY_MEMBERS_MISS_REFRESH_SECONDS` | `10` | At most one extra refresh per this window, triggered by a refusal. |
| `STRFRY_MEMBERS_FETCH_TIMEOUT_SECONDS` | `3` | Connect and total timeout of each request. |
| `STRFRY_MEMBERS_MAX_STALE_SECONDS` | `21600` | A list older than this is dropped. |
| `STRFRY_MEMBERS_CACHE_FILE` | `/tmp/strfry-members.json` | Where the list is kept between refreshes. |
| `STRFRY_MEMBERS_PAGE_SIZE` | `1000` | Rows asked per page. Keep it at or below the server's row cap. |

`STRFRY_MEMBERS_TICK_SECONDS` and `STRFRY_MEMBERS_LOCK_STALE_SECONDS` (default
twice the fetch timeout plus 5 seconds, see "How it works") exist only so the
test suite can run fast.

**What the source may return.** Either `{"pubkeys":["<64 hex>", ...]}` (taken as
the whole list) or a PostgREST array `[{"pubkey":"<64 hex>"}, ...]`. Hex is
accepted in either case and normalised to lowercase. For an `http(s)` array
source the plugin pages with `limit` and `offset`, sends `Prefer: count=exact`,
and keeps going until the reported `Content-Range` total is reached. If the
server reports no total, a page shorter than `STRFRY_MEMBERS_PAGE_SIZE` ends
it (so the page size must not exceed the server's cap). A server that ignores
`offset`, ends before its own total, or serves more than 500 pages is a
failed read, never a short list.

**Failure behaviour (it never gets worse than "static list only").**

- A fetch that fails, times out, returns a non-2xx status (a redirect counts:
  none is followed), exceeds 16 MiB, or returns anything that is not a valid
  list of 64-hex pubkeys leaves the **last good list** in place. One bad entry
  spoils the whole response.
- An empty list is accepted as empty only when the source really answered
  `[]` or `{"pubkeys":[]}`. An empty or unparseable body is a failure.
- A list older than `STRFRY_MEMBERS_MAX_STALE_SECONDS` is dropped, and then only
  `STRFRY_ALLOWED_PUBKEYS` admits. The age is watched by the supervisor (below),
  not by the refresher, so a refresher that is dead, stopped or stuck cannot
  keep an old list in force: within about a second of the limit the plugin
  behaves as if the list were empty. The cost of that choice: if the source is
  down, a member removed at the source stays admitted for up to six hours.
- A damaged or missing cache file admits nobody. After a failed fetch the next
  attempt comes after `STRFRY_MEMBERS_MISS_REFRESH_SECONDS`, not a full interval.
- The API key travels on curl's standard input as a header file: not in a
  process argument, not on disk, not in the logs.

**A new member waits seconds, not a restart.** An account that just got its
name is admitted by the next refresh (at most 60 s). Sooner: when an event
from an author, or a gift wrap for a recipient, is refused, the plugin may
trigger one immediate refresh. That is bounded for the whole relay, not per key
(one every `STRFRY_MEMBERS_MISS_REFRESH_SECONDS`, whoever the keys are), and it
never delays the answer: the event that caused it is refused and the client's
retry succeeds. A flood of events from fresh keys therefore costs one request
to the source per window, at most.

**How it works.** strfry runs the plugin as one long-lived process, so nothing
may block it. A background refresher (a child of the plugin) fetches the list
and writes it atomically to the cache file. In front of the streaming `jq`
sits a thin shell reader that, per event, reads the first line of that file (a
generation stamp) and only when it changed hands `jq` a control line with the
new list. No network call and no process spawn happens on the event path. (Not
the file's mtime: it has one-second resolution on some filesystems and would
miss two refreshes inside one second. Not touching the script to make strfry
reload the plugin: that would restart `jq` and kill the refresher on every
change, and cannot signal a refusal back.) The refresher writes nothing to
stdout, is killed when the plugin ends (EOF or SIGTERM), exits by itself
within a second if the plugin is killed outright, and holds a lock, so a plugin
restart or reload leaves exactly one.

The refresher is run by a small supervisor (also a child of the plugin, also
silent on stdout) that restarts it if it dies and, every second, raises a flag
file (`<cache>.stale`) while the cache is older than the max-stale limit. The
per-event reader looks at that flag with a file test (no process spawn) and
hands `jq` an empty list while it is up.

The lock lives in `<cache>.lock/` and is not trusted just because it exists:
`/tmp` can survive a container restart, so a lock left by a killed plugin may
name a pid that is now the new plugin itself or some unrelated process. The
owner renews a heartbeat (`<cache>.lock/hb`) every tick and between pages of a
fetch. A waiting refresher takes the lock over when its owner is dead, when it
names the waiting plugin itself, or when neither owner nor heartbeat has
changed for `STRFRY_MEMBERS_LOCK_STALE_SECONDS` (default `2 * fetch timeout +
5`). A live owner that keeps beating is never displaced.

`jq` and `curl` are already in the runtime image (see the `Dockerfile`); nothing
was added. `docker-entrypoint.sh` needs no change: strfry starts the plugin
with the container's environment.

`/app/policy/whitelist.sh --refresh-once` does one synchronous fetch with the
current environment and prints `members: N keys cached in <file>`. It exits
non-zero (and leaves the cache alone) if the source cannot be used.

**Follow-up work, not done here (standard signalling).**

- The relay's NIP-11 document should set `limitation.restricted_writes: true`
  once the relay is meant to be advertised as write-restricted (check that this
  strfry version can emit it; if not, it needs a small patch).
- The refusal text should tell a rejected user how to become a member, for
  example `blocked: not on write whitelist - join a club at travelsats.ar`. The
  machine prefix `blocked:` (NIP-01) stays. The message is deliberately left
  as it is here, because the rule is specified to refuse "with the same message
  as today".

Tests, without strfry: `bash policy/whitelist.test.sh` (needs bash, jq, curl and
python3; every URL is `file://` or `127.0.0.1`). Run the members cases under
another shell with `WHITELIST_SHELL=dash bash policy/whitelist.test.sh`.

#### Turning it on for the dev relay (Coolify, `relay-dev.travelsats.ar`)

Next tag: **`v1.1.1-ts.5`**. `v1.1.1-ts.4` already exists (the gift-wrap
exemption) and is what Fly runs; the dev instance may still run an older
image, and a build from this branch carries the gift-wrap exemption too.

1. Merge this branch into `travelsats`, tag it `v1.1.1-ts.5` and push the tag.
   Wait for the GHCR build of `ghcr.io/cardugarte/strfry:v1.1.1-ts.5`.
2. Check the source answers before touching Coolify (placeholders in angle
   brackets; the anon key is public). Expect a JSON array of `{"pubkey": ...}`:

   ```
   curl -s -H "apikey: <ANON_KEY>" -H "Authorization: Bearer <ANON_KEY>" \
     "<SUPABASE_URL>/rest/v1/user_view?select=pubkey&club=not.is.null&order=pubkey.asc&limit=3"
   ```

   A `401`, a `404` or `[]` means the view is not readable by the anon key or
   no member has a club yet. Stop and settle that first.
3. In Coolify, on the dev application, keep the existing variables and add:

   ```
   STRFRY_MEMBERS_URL      <SUPABASE_URL>/rest/v1/user_view?select=pubkey&club=not.is.null&order=pubkey.asc
   STRFRY_MEMBERS_APIKEY   <the project's public anon key>
   ```

   Leave `STRFRY_ALLOWED_PUBKEYS` as it is (the corporate key). The other
   `STRFRY_MEMBERS_*` defaults are right for dev.
4. Set the image tag to `v1.1.1-ts.5` and redeploy. Leave Coolify's own health
   check off, as above.
5. Check afterwards, from the Coolify terminal of the container:

   ```
   /app/policy/whitelist.sh --refresh-once      # expect: members: N keys cached in /tmp/strfry-members.json
   ```

   then from a machine with `nak`, with `RELAY=wss://relay-dev.travelsats.ar`:

   ```
   nak event -k 1 -c "member test" --sec <a-member-secret-key> "$RELAY"          # expect OK
   nak event -k 1 -c "should-fail" --sec "$(nak key generate)" "$RELAY"          # expect blocked: not on write whitelist
   nak event -k 1059 -c "test-wrap" -p <a-member-pubkey> --sec "$(nak key generate)" "$RELAY"   # expect OK
   ```

   and, last, give a test account a club: it is admitted within a minute
   without restarting anything (within about ten seconds if it retries after a
   first refusal).

If anything looks wrong, unset `STRFRY_MEMBERS_URL` in Coolify and redeploy: the
relay is back to the static list.

### Policy, NIP-11 and safety controls

`limitation.restricted_writes` is advertised as `true` whenever
`relay.writePolicy.plugin` is non-empty, and `false` when it is empty. That
lets clients discover that writes are restricted without probing the policy.

The policy is on by default, and the entrypoint enforces it

`strfry.conf` ships `writePolicy.plugin = "/app/policy/whitelist.sh"`, not
upstream's empty string, and `docker-entrypoint.sh` refuses to start when the
resulting path is empty or not executable. `STRFRY_ALLOW_OPEN_RELAY=1` is the
only way past that check.

This is not belt-and-braces for its own sake. On 2026-08-18 `relay.travelsats.ar`
was pointed at the Fly deployment before the write policy was configured there.
The relay was reachable, well-behaved, and completely open. Within the minutes
it took to deploy the policy, 33 events from 29 unrelated pubkeys had been
written to it and had to be deleted by hand.

Two properties come out of that:

- **An unconfigured deployment writes nothing.** Forgetting
  `STRFRY_ALLOWED_PUBKEYS` leaves the plugin with an empty allow-list, which
  rejects every event. The failure mode is "nobody can publish", which someone
  reports in minutes — not "anybody can publish", which nobody notices.
- **A broken image does not boot.** A missing or non-executable plugin is
  indistinguishable at runtime from a deliberate open relay, so the entrypoint
  treats it as fatal instead of serving traffic.

**Order matters when moving a hostname**: configure the write policy on the
target *before* DNS points at it. A relay on a real hostname takes traffic in
seconds.

## Deployments

### Fly — `relay.travelsats.ar` (production)

Serves the production hostname since 2026-08-18. Its configuration lives in
`fly.toml` under `[env]` rather than in `fly secrets`: every value is public —
the relay's advertised identity plus a list of public keys — so it belongs in
version control where a review can catch it being wrong.

> **Known drift — the version string under-reports.** `fly deploy` builds from
> the working tree, and the version strfry advertises comes from `git describe`
> at build time. The running deployment was built between the `v1.1.1-ts.2` and
> `v1.1.1-ts.3` tags, so it reports `v1.1.1-ts.2` while actually carrying the
> ts.3 changes — the fail-closed write policy and the entrypoint boot guard.
>
> The relay is not out of date; its label is. Treat NIP-11 `version` on Fly as
> a lower bound, not as the truth, and confirm against `fly releases` or the
> presence of the behaviour itself. Redeploying from a checkout of the tag
> clears it. Coolify does not have this problem: it pulls a tagged image from
> GHCR, so what it reports is what it runs.

`README.fly.md` remains the authority for the machine, volume and rollout
shape of that environment.

Earlier revisions of this file said Fly set no `STRFRY_*` variables and
therefore rendered a config byte-identical to the committed one. That stopped
being true when Fly became production: `serviceUrl` has to match the hostname
clients dial, because NIP-42 validates the AUTH challenge against it.

### Base image and CVEs

The Dockerfile builds on `alpine:3.24` (not 3.18, which is EOL) and runs
`apk --no-cache upgrade` in the runtime stage so a fresh build picks up current
package fixes. The runtime stage must also install `libressl4.3-libcrypto` and
`libressl4.3-libssl`: on 3.24 the `libressl` package no longer ships the shared
libraries, and without those two packages the binary cannot start
(`libcrypto.so.57`, `libssl.so.60`).

### Coolify — `relay-dev.travelsats.ar`

Runs `ghcr.io/cardugarte/strfry:<tag>`, built by
`.github/workflows/docker-build.yml` on tag push (amd64 only; upstream also
builds arm64 and publishes only `:latest`).

Required configuration:

```
STRFRY_SERVICE_URL          wss://relay-dev.travelsats.ar
STRFRY_RELAY_NAME           Travelsats Relay
STRFRY_RELAY_DESCRIPTION    The home of Bitcoin travel in Argentina. …
STRFRY_RELAY_PUBKEY         9e868499203cb9659fca70bff7f2f47c71e970fbabde1c8db3704ad2b55f662d
STRFRY_RELAY_CONTACT        hello@travelsats.ar
STRFRY_WRITE_POLICY_PLUGIN  /app/policy/whitelist.sh
STRFRY_ALLOWED_PUBKEYS      9e868499203cb9659fca70bff7f2f47c71e970fbabde1c8db3704ad2b55f662d
```

`9e868499…` is the Travelsats corporate pubkey. **Do not copy the NIP-11
`pubkey` out of the old relay's `config.toml`**: it carries `9e868932…`, a
corrupted transcription of the same key that appears nowhere else in the
project and that the retiring relay has been advertising as its owner.

**Leave Coolify's health check disabled.** Enabling it fails the deployment on
this app, and it has been ruled out carefully: scheme, host, port, path, method
and return code are all correct, `curl` is in the image, and the exact command
succeeds inside the container as both root and the `strfry` user. Coolify's API
returns no deployment logs, so the cause is not observable from outside.

The image carries its own `HEALTHCHECK` instead. Docker runs it and Coolify
surfaces the result — the app reports `running:healthy` with Coolify's own
check switched off, where an image without one reports `running:unknown`.

A **persistent volume mounted at `/app/strfry-db`** is mandatory. LMDB lives
there; without it the event history is destroyed on every container recreate.

`mapsize = 10995116277760` in `strfry.conf` is 10 TB of *virtual* address
space, not disk. It does not preallocate.

**`/metrics` shares the relay listener.** It is off by default in this fork:
`relay.metrics.enabled = false` makes `/metrics` answer 404. Enabling it exposes
Prometheus counters without authentication, so do not turn it on unless the
proxy blocks `/metrics` from the public internet.

**Per-IP limits stay at 0 until `relay.realIpHeader` is configured and verified.**
`relay.maxConnectionsPerIp` and `relay.maxEventsPerIpPerSecond` are implemented
in this fork, but both default to 0 (unlimited). Behind Coolify's Traefik and
Fly's proxy, strfry sees the proxy's address unless `realIpHeader` is set: with
the limits enabled and no trusted header, every client would share one bucket
and the first user could exhaust it for everyone.

## Migration from nostr-rs-relay

`relay.travelsats.ar` runs `nostr-rs-relay 0.9.0` on SQLite. There is no
in-place conversion to LMDB, and none was needed.

The old relay held **73 events, all authored by the corporate pubkey, and
every one of them was already replicated on public relays** — `nos.lol` alone
carried those 73 plus 274 more. So the content was backfilled from the public
network instead of being exported out of SQLite: read the corporate pubkey's
history from `nos.lol` / `relay.damus.io` / `nostr.land`, deduplicate by event
id, and republish the events as raw `["EVENT", …]` frames.

Republishing works because the write policy filters on the **event author**,
not the connection, and the events keep their original id and signature. No
host access, no downtime on the old relay, and a strictly larger result than
an export would have produced.

Two things to know before repeating this:

- **`nak req` is the wrong tool for a dump.** It waits to collect `limit`
  events instead of closing on EOSE, so any query returning fewer events than
  the limit hangs until its timeout — which reads exactly like a relay that
  refuses to answer. Use a client that closes on EOSE.
- Contrary to an earlier note here, the old relay does **not** require NIP-42
  AUTH to answer REQ. Reads are open; only writes are restricted.

`strfry import` (JSONL on stdin) remains the right tool when the source is a
database rather than a live relay.
