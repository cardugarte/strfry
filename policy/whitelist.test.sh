#!/usr/bin/env bash
# Deterministic test for policy/whitelist.sh. Needs bash, jq, curl and python3
# (python3 only runs the local HTTP stub used by the members-source tests).
# Nothing here contacts a remote host: URLs are file:// or 127.0.0.1.
#
# WHITELIST_SHELL=dash bash policy/whitelist.test.sh runs the members-source
# cases with another POSIX shell interpreting the plugin.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin_file="$here/whitelist.sh"
allowed="$(printf 'a%.0s' {1..64})"
random="$(printf 'b%.0s' {1..64})"
export STRFRY_ALLOWED_PUBKEYS="$allowed"
# The cases below must never inherit a members source from the caller.
unset STRFRY_MEMBERS_URL STRFRY_MEMBERS_APIKEY STRFRY_MEMBERS_REFRESH_SECONDS \
  STRFRY_MEMBERS_MISS_REFRESH_SECONDS STRFRY_MEMBERS_FETCH_TIMEOUT_SECONDS \
  STRFRY_MEMBERS_MAX_STALE_SECONDS STRFRY_MEMBERS_CACHE_FILE \
  STRFRY_MEMBERS_PAGE_SIZE STRFRY_MEMBERS_TICK_SECONDS

fail=0
reject='{"id":"id1","action":"reject","msg":"blocked: not on write whitelist"}'
accept='{"id":"id1","action":"accept"}'

# ev <type> <kind> <pubkey> <tags-json>
ev() {
  jq -nc --arg t "$1" --argjson k "$2" --arg p "$3" --argjson tags "$4" \
    '{type:$t, event:{id:"id1", kind:$k, pubkey:$p, tags:$tags}}'
}

# check <name> <input-jsonl> <expected-output>
check() {
  local got
  got="$(printf '%s\n' "$2" | "$here/whitelist.sh")"
  if [ "$got" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    echo "  want: $3"
    echo "  got:  $got"
    fail=1
  fi
}

check "kind 1 whitelisted author -> accept" \
  "$(ev new 1 "$allowed" '[]')" "$accept"
check "kind 1 random author -> reject" \
  "$(ev new 1 "$random" '[]')" "$reject"
check "kind 1059 random author with p tag -> accept" \
  "$(ev new 1059 "$random" "[[\"p\",\"$allowed\"]]")" "$accept"
check "kind 1059 random author without p tag -> reject" \
  "$(ev new 1059 "$random" '[["e","x"]]')" "$reject"
check "1059 to whitelisted recipient from random author -> accept" \
  "$(ev new 1059 "$random" "[[\"p\",\"$(printf '%s' "$allowed" | tr a A)\"]]")" "$accept"
check "1059 to non-whitelisted recipient -> reject" \
  "$(ev new 1059 "$random" "[[\"p\",\"$random\"]]")" "$reject"
check "1059 with malformed p value -> reject" \
  "$(ev new 1059 "$random" '[["p","not-hex"],["p"],["p",42]]')" "$reject"
check "1059 with two p tags, one whitelisted -> reject" \
  "$(ev new 1059 "$random" "[[\"p\",\"$allowed\"],[\"p\",\"$random\"]]")" "$reject"
check "1059 with one whitelisted p tag plus an e tag -> accept" \
  "$(ev new 1059 "$random" "[[\"e\",\"x\"],[\"p\",\"$allowed\"]]")" "$accept"
check "kind 24133 random author with one p tag -> accept" \
  "$(ev new 24133 "$random" "[[\"p\",\"$random\"]]")" "$accept"
check "kind 24133 upper-case p value -> accept" \
  "$(ev new 24133 "$random" "[[\"p\",\"$(printf '%s' "$random" | tr b B)\"]]")" "$accept"
check "kind 24133 without p tag -> reject" \
  "$(ev new 24133 "$random" '[["e","x"]]')" "$reject"
check "kind 24133 with no tags -> reject" \
  "$(ev new 24133 "$random" '[]')" "$reject"
check "kind 24133 with two p tags -> reject" \
  "$(ev new 24133 "$random" "[[\"p\",\"$allowed\"],[\"p\",\"$random\"]]")" "$reject"
check "kind 24133 with malformed p value -> reject" \
  "$(ev new 24133 "$random" '[["p","not-hex"],["p"],["p",42]]')" "$reject"
check "kind 24133 with a single non-hex p value -> reject" \
  "$(ev new 24133 "$random" '[["p","not-hex"]]')" "$reject"
check "kind 1 random author with one p tag -> still reject" \
  "$(ev new 1 "$random" "[[\"p\",\"$allowed\"]]")" "$reject"
check "kind 24134 random author with one p tag -> still reject" \
  "$(ev new 24134 "$random" "[[\"p\",\"$random\"]]")" "$reject"
check "non-new type is ignored" \
  "$(ev lookback 1 "$allowed" '[]')" ""

# ---------------------------------------------------------------------------
# Members source (STRFRY_MEMBERS_URL). Everything below runs the plugin with
# the members source switched on, against file:// URLs or a stub on 127.0.0.1.
# ---------------------------------------------------------------------------

work="$(mktemp -d "${TMPDIR:-/tmp}/whitelist-test.XXXXXX")"
stub_pid=""
live_pid_a=""
live_pid_b=""
cleanup() {
  local p
  for p in "$stub_pid" "$live_pid_a" "$live_pid_b"; do
    if [ -n "$p" ]; then kill "$p" 2>/dev/null || true; fi
  done
  exec 5>&- 6<&- 7>&- 8<&- 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

member1="$(printf 'c%.0s' {1..64})"
member2="$(printf 'd%.0s' {1..64})"
member3="$(printf 'e%.0s' {1..64})"
fresh="$(printf 'f%.0s' {1..64})"
dead_url="http://127.0.0.1:1/members"

run_plugin() {
  if [ -n "${WHITELIST_SHELL:-}" ]; then
    "$WHITELIST_SHELL" "$plugin_file" "$@"
  else
    "$plugin_file" "$@"
  fi
}

exec_plugin() {
  if [ -n "${WHITELIST_SHELL:-}" ]; then
    exec "$WHITELIST_SHELL" "$plugin_file"
  else
    exec "$plugin_file"
  fi
}

eq() { # name got want
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    echo "  want: $3"
    echo "  got:  $2"
    fail=1
  fi
}

assert() { # name command...
  local name=$1
  shift
  if "$@"; then
    echo "ok   $name"
  else
    echo "FAIL $name"
    fail=1
  fi
}

wait_until() { # seconds command...
  local tries=$(($1 * 5)) i=0
  shift
  while ! "$@"; do
    i=$((i + 1))
    if [ "$i" -ge "$tries" ]; then return 1; fi
    sleep 0.2
  done
}

# The cache is: header line "<epoch> <generation> <count>", then a JSON array.
cache="$work/cache.json"
seed_n=0
seed_cache() { # file epoch key...
  local f=$1 epoch=$2 n
  shift 2
  n=$#
  seed_n=$((seed_n + 1))
  {
    printf '%s seed.%s %s\n' "$epoch" "$seed_n" "$n"
    if [ "$n" -gt 0 ]; then jq -nc '$ARGS.positional' --args "$@"; else echo '[]'; fi
  } >"$f"
}
now() { date +%s; }
# Matching-line count with plain grep (the runtime image has no ripgrep):
# prints 0 for no match and for a missing file.
count() { _n=$(grep -c -- "$1" "$2" 2>/dev/null) || true; echo "${_n:-0}"; }
sorted() { jq -nc '$ARGS.positional | sort' --args "$@"; }
cache_keys() { tail -n +2 "$cache" 2>/dev/null | jq -c 'sort' 2>/dev/null || true; }
cache_has() { tail -n +2 "$cache" 2>/dev/null | jq -e --arg k "$1" 'index($k) != null' >/dev/null 2>&1; }
cache_sum() { cksum <"$cache" 2>/dev/null || echo none; }

# mcheck <name> <input-jsonl> <expected-output>: one event through the plugin
# with the members source on. The URL is dead on purpose, so only the cache
# the test seeded can admit anyone.
mcheck() {
  local got
  got="$(printf '%s\n' "$2" | (
    export STRFRY_MEMBERS_URL="$dead_url" STRFRY_MEMBERS_CACHE_FILE="$cache"
    run_plugin
  ) 2>/dev/null)"
  eq "$1" "$got" "$3"
}

# -- the rule ---------------------------------------------------------------

seed_cache "$cache" "$(now)" "$member1" "$member2"
mcheck "members: author in the list -> accept" \
  "$(ev new 1 "$member1" '[]')" "$accept"
mcheck "members: author in the list, upper-case on the wire -> accept" \
  "$(ev new 1 "$(printf '%s' "$member2" | tr d D)" '[]')" "$accept"
mcheck "members: author in neither list -> reject" \
  "$(ev new 1 "$random" '[]')" "$reject"
mcheck "members: STRFRY_ALLOWED_PUBKEYS author still accepted" \
  "$(ev new 1 "$allowed" '[]')" "$accept"
mcheck "members: 1059 to a member from a random author -> accept" \
  "$(ev new 1059 "$random" "[[\"p\",\"$member1\"]]")" "$accept"
mcheck "members: 1059 to a member, upper-case p tag -> accept" \
  "$(ev new 1059 "$random" "[[\"p\",\"$(printf '%s' "$member1" | tr c C)\"]]")" "$accept"
mcheck "members: 1059 to a non-member -> reject" \
  "$(ev new 1059 "$random" "[[\"p\",\"$random\"]]")" "$reject"
mcheck "members: 1059 to the static list still accepted" \
  "$(ev new 1059 "$random" "[[\"p\",\"$allowed\"]]")" "$accept"
mcheck "members: 1059 with two p tags, one a member -> reject" \
  "$(ev new 1059 "$random" "[[\"p\",\"$member1\"],[\"p\",\"$random\"]]")" "$reject"
mcheck "members: 1059 with a malformed p value -> reject" \
  "$(ev new 1059 "$random" '[["p","not-hex"],["p"],["p",42]]')" "$reject"
mcheck "members: 1059 without a p tag -> reject" \
  "$(ev new 1059 "$random" '[["e","x"]]')" "$reject"
mcheck "members: 24133 from a random author, one p tag -> accept" \
  "$(ev new 24133 "$random" "[[\"p\",\"$random\"]]")" "$accept"
mcheck "members: 24133 without a p tag -> reject" \
  "$(ev new 24133 "$random" '[["e","x"]]')" "$reject"
mcheck "members: 24133 with two p tags -> reject" \
  "$(ev new 24133 "$random" "[[\"p\",\"$member1\"],[\"p\",\"$random\"]]")" "$reject"
mcheck "members: 24133 with a malformed p value -> reject" \
  "$(ev new 24133 "$random" '[["p","not-hex"],["p"],["p",42]]')" "$reject"
mcheck "members: kind 1 from a non-member with one p tag -> still reject" \
  "$(ev new 1 "$random" "[[\"p\",\"$member1\"]]")" "$reject"
mcheck "members: kind 24134 from a non-member with one p tag -> still reject" \
  "$(ev new 24134 "$random" "[[\"p\",\"$random\"]]")" "$reject"
mcheck "members: non-new type is ignored" \
  "$(ev lookback 1 "$member1" '[]')" ""

# Same cases as the feature-off ones above, now with the feature on and the
# cache empty or absent: the answers must not change.
for variant in empty absent; do
  rm -f "$cache"
  if [ "$variant" = empty ]; then seed_cache "$cache" "$(now)"; fi
  mcheck "members($variant): static author -> accept" "$(ev new 1 "$allowed" '[]')" "$accept"
  mcheck "members($variant): random author -> reject" "$(ev new 1 "$random" '[]')" "$reject"
  mcheck "members($variant): 1059 to static recipient -> accept" \
    "$(ev new 1059 "$random" "[[\"p\",\"$allowed\"]]")" "$accept"
  mcheck "members($variant): 1059 to random recipient -> reject" \
    "$(ev new 1059 "$random" "[[\"p\",\"$random\"]]")" "$reject"
  mcheck "members($variant): 1059 two p tags -> reject" \
    "$(ev new 1059 "$random" "[[\"p\",\"$allowed\"],[\"p\",\"$random\"]]")" "$reject"
  mcheck "members($variant): 1059 p tag plus e tag -> accept" \
    "$(ev new 1059 "$random" "[[\"e\",\"x\"],[\"p\",\"$allowed\"]]")" "$accept"
  mcheck "members($variant): 24133 one p tag -> accept" \
    "$(ev new 24133 "$random" "[[\"p\",\"$random\"]]")" "$accept"
  mcheck "members($variant): 24133 two p tags -> reject" \
    "$(ev new 24133 "$random" "[[\"p\",\"$allowed\"],[\"p\",\"$random\"]]")" "$reject"
done

# -- a stale or damaged cache admits nobody ----------------------------------

seed_cache "$cache" 1000 "$member1"
mcheck "stale cache (older than max-stale) is dropped -> reject" \
  "$(ev new 1 "$member1" '[]')" "$reject"
mcheck "stale cache still lets the static list through" \
  "$(ev new 1 "$allowed" '[]')" "$accept"
printf '%s seed.x 1\nthis is not json\n' "$(now)" >"$cache"
mcheck "garbled cache list admits nobody -> reject" \
  "$(ev new 1 "$member1" '[]')" "$reject"
mcheck "garbled cache keeps the plugin alive for the static list" \
  "$(ev new 1 "$allowed" '[]')" "$accept"
printf '%s seed.y 1\n["zz", 5]\n' "$(now)" >"$cache"
mcheck "cache with invalid entries admits nobody -> reject" \
  "$(ev new 1 "$member1" '[]')" "$reject"
printf 'garbage header\n["%s"]\n' "$member1" >"$cache"
mcheck "cache with a garbled header admits nobody -> reject" \
  "$(ev new 1 "$member1" '[]')" "$reject"

# -- the source: file:// and the HTTP stub ----------------------------------

refresh() { # url [VAR=val ...]  -> runs one synchronous fetch, quietly
  local url=$1
  shift
  (
    export STRFRY_MEMBERS_URL="$url" STRFRY_MEMBERS_CACHE_FILE="$cache"
    local kv
    for kv in "$@"; do export "$kv"; done
    run_plugin --refresh-once
  ) </dev/null >/dev/null 2>&1
}

# refresh_keeps <name> <url> [VAR=val ...]: the fetch must fail and leave the
# cache byte for byte as it was.
refresh_keeps() {
  local name=$1 url=$2 before after rc=0
  shift 2
  before="$(cache_sum)"
  refresh "$url" "$@" || rc=$?
  after="$(cache_sum)"
  if [ "$rc" -ne 0 ] && [ "$before" = "$after" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name (exit $rc, cache before=$before after=$after)"
    fail=1
  fi
}

want_refresh() { # name url [VAR=val ...] expects success
  local name=$1 url=$2
  shift 2
  if refresh "$url" "$@"; then echo "ok   $name"; else echo "FAIL $name"; fail=1; fi
}

rm -f "$cache"
printf '{"pubkeys":["%s","%s"]}\n' "$member1" "$(printf '%s' "$member2" | tr d D)" >"$work/obj.json"
want_refresh "object shape {pubkeys:[...]} is read" "file://$work/obj.json"
eq "object shape: keys normalised to lowercase" "$(cache_keys)" "$(sorted "$member1" "$member2")"
mcheck "a fetched member is admitted" "$(ev new 1 "$member2" '[]')" "$accept"

rm -f "$cache"
printf '[{"pubkey":"%s"},{"pubkey":"%s"},{"pubkey":"%s"}]\n' \
  "$member1" "$(printf '%s' "$member3" | tr e E)" "$member1" >"$work/arr.json"
want_refresh "PostgREST array shape [{pubkey}] is read" "file://$work/arr.json"
eq "array shape: normalised and de-duplicated" "$(cache_keys)" "$(sorted "$member1" "$member3")"
eq "cache header records the key count" "$(head -n 1 "$cache" | { read -r _ _ n; echo "$n"; })" "2"

# A good list is in place; everything below must leave it untouched.
good_sum="$(cache_sum)"
printf '{"pubkeys":["%s"' "$member1" >"$work/truncated.json"
refresh_keeps "truncated JSON keeps the last good list" "file://$work/truncated.json"
printf '{"message":"JWT expired","code":"PGRST301"}\n' >"$work/err.json"
refresh_keeps "an error document keeps the last good list" "file://$work/err.json"
printf '[{"pubkey":"%s"},{"pubkey":"abc123"}]\n' "$member1" >"$work/short.json"
refresh_keeps "one truncated pubkey spoils the whole list" "file://$work/short.json"
printf '[{"pubkey":"%s"}]\n' "$(printf 'z%.0s' {1..64})" >"$work/nothex.json"
refresh_keeps "a non-hex pubkey spoils the whole list" "file://$work/nothex.json"
printf '{"pubkeys":["%s"]}{"pubkeys":[]}\n' "$member1" >"$work/two.json"
refresh_keeps "two JSON documents in one response are refused" "file://$work/two.json"
printf '<html>502 Bad Gateway</html>\n' >"$work/html.json"
refresh_keeps "an HTML body keeps the last good list" "file://$work/html.json"
: >"$work/empty-body.json"
refresh_keeps "an empty body is not an empty list" "file://$work/empty-body.json"
refresh_keeps "a missing file keeps the last good list" "file://$work/does-not-exist.json"
refresh_keeps "an unreachable host keeps the last good list" "$dead_url"
eq "the good list survived all of the above" "$(cache_sum)" "$good_sum"

printf '[]\n' >"$work/empty-list.json"
want_refresh "a real empty list is accepted" "file://$work/empty-list.json"
eq "a real empty list empties the cache" "$(cache_keys)" "[]"
mcheck "after an empty list nobody but the static list is admitted" \
  "$(ev new 1 "$member1" '[]')" "$reject"

# HTTP stub ----------------------------------------------------------------

cat >"$work/stub.py" <<'PY'
# Minimal PostgREST-like stub. Behaviour is switched by files in argv[1].
import json, os, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

D = sys.argv[1]
MiB = 1024 * 1024


def rd(name, default=None):
    try:
        with open(os.path.join(D, name)) as f:
            return f.read().strip()
    except OSError:
        return default


class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    daemon_threads = True

    def log_message(self, *a):
        pass

    def reply(self, status, body, headers=None):
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        try:
            self.wfile.write(body)
        except OSError:
            pass

    def do_GET(self):
        u = urlparse(self.path)
        q = parse_qs(u.query)
        need = rd("need_key")
        k = self.headers.get("apikey")
        a = self.headers.get("Authorization")
        auth = "none"
        if k is not None or a is not None:
            auth = "ok" if (k == need and a == "Bearer " + str(need)) else "bad"
        with open(os.path.join(D, "log"), "a") as f:
            f.write("%s limit=%s offset=%s auth=%s\n" % (
                u.path, q.get("limit", ["-"])[0], q.get("offset", ["-"])[0], auth))
        if need is not None and auth != "ok":
            return self.reply(401, b'{"message":"no key"}')
        if rd("down") is not None:
            return self.reply(500, b'{"message":"source down"}')
        rows = json.loads(rd("rows.json", "[]"))
        if u.path in ("/rows", "/slow"):
            if u.path == "/slow":
                time.sleep(float(rd("slow_seconds", "2")))
            cap = int(rd("cap", "1000"))
            limit = int(q.get("limit", [cap])[0])
            offset = 0 if rd("ignore_offset") is not None else int(q.get("offset", [0])[0])
            page = rows[offset:offset + min(limit, cap)]
            hdr = {}
            if rd("nototal") is None:
                total = int(rd("lie_total", str(len(rows))))
                hdr["Content-Range"] = ("%d-%d/%d" % (offset, offset + len(page) - 1, total)
                                        if page else "*/%d" % total)
            body = json.dumps([{"pubkey": r} for r in page]).encode()
            return self.reply(206 if offset + len(page) < len(rows) else 200, body, hdr)
        if u.path == "/obj":
            return self.reply(200, json.dumps({"pubkeys": rows}).encode())
        if u.path == "/raw":
            try:
                with open(os.path.join(D, "raw.body"), "rb") as f:
                    body = f.read()
            except OSError:
                body = b""
            hdr = {}
            loc = rd("raw.location")
            if loc:
                hdr["Location"] = loc
            return self.reply(int(rd("raw.status", "200")), body, hdr)
        if u.path == "/big":
            body = b'{"pubkeys":[' + b" " * (17 * MiB) + b"]}"
            return self.reply(200, body)
        if u.path == "/bigchunk":
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Transfer-Encoding", "chunked")
            self.end_headers()
            try:
                def chunk(b):
                    self.wfile.write(b"%x\r\n" % len(b) + b + b"\r\n")
                chunk(b'{"pubkeys":[')
                for _ in range(17):
                    chunk(b" " * MiB)
                chunk(b"]}")
                self.wfile.write(b"0\r\n\r\n")
            except OSError:
                pass
            return
        self.reply(404, b'{"message":"not found"}')


srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
with open(os.path.join(D, "port"), "w") as f:
    f.write(str(srv.server_address[1]))
srv.serve_forever()
PY

stub_dir="$work/stub"
mkdir -p "$stub_dir"
python3 "$work/stub.py" "$stub_dir" >"$work/stub.out" 2>&1 &
stub_pid=$!
wait_until 10 test -s "$stub_dir/port" || { echo "FAIL stub did not start"; cat "$work/stub.out"; exit 1; }
stub="http://127.0.0.1:$(<"$stub_dir/port")"

stub_reset() {
  rm -f "$stub_dir"/{down,need_key,cap,nototal,lie_total,ignore_offset,raw.body,raw.status,raw.location,log,slow_seconds}
  printf '[]' >"$stub_dir/rows.json"
  : >"$stub_dir/log"
}
set_rows() { jq -nc '$ARGS.positional' --args "$@" >"$stub_dir/rows.json"; }
gen_rows() { # n -> n distinct 64-hex keys
  jq -nc --argjson n "$1" '[range(0; $n) | tostring | . as $s | ("0" * (64 - ($s | length))) + $s]' \
    >"$stub_dir/rows.json"
}
stub_requests() { wc -l <"$stub_dir/log" | tr -d ' '; }

# http(s) sources get paged and keep their errors out of the list
stub_reset
set_rows "$member1" "$member2"
rm -f "$cache"
want_refresh "HTTP PostgREST source is read" "$stub/rows?select=pubkey"
eq "HTTP source: keys" "$(cache_keys)" "$(sorted "$member1" "$member2")"
want_refresh "HTTP {pubkeys} source is read" "$stub/obj"
eq "HTTP object source: keys" "$(cache_keys)" "$(sorted "$member1" "$member2")"

good_sum="$(cache_sum)"
for code in 500 401 404 204 302; do
  stub_reset
  set_rows "$member1"
  printf '[{"pubkey":"%s"}]' "$member3" >"$stub_dir/raw.body"
  printf '%s' "$code" >"$stub_dir/raw.status"
  printf '%s/rows' "$stub" >"$stub_dir/raw.location"
  refresh_keeps "HTTP $code with a valid-looking body keeps the last good list" "$stub/raw"
done
eq "no redirect was followed" "$(count '^/rows' "$stub_dir/log")" "0"

stub_reset
refresh_keeps "an oversized body (Content-Length) is refused" "$stub/big"
refresh_keeps "an oversized chunked body is refused" "$stub/bigchunk"
printf '%s' 3 >"$stub_dir/slow_seconds"
refresh_keeps "a slow source times out" "$stub/slow" STRFRY_MEMBERS_FETCH_TIMEOUT_SECONDS=1
eq "the good list survived the HTTP failures" "$(cache_sum)" "$good_sum"

# paging
stub_reset
gen_rows 2500
rm -f "$cache"
want_refresh "paging: 2500 rows behind a 1000-row cap" "$stub/rows?select=pubkey"
eq "paging: every row arrived" "$(tail -n +2 "$cache" | jq 'length')" "2500"
eq "paging: three pages were asked for" "$(count '^/rows limit=1000' "$stub_dir/log")" "3"
grep -q 'offset=2000' "$stub_dir/log" && echo "ok   paging: offsets advance" || { echo "FAIL paging: offsets advance"; fail=1; }

stub_reset
gen_rows 2500
printf 1000 >"$stub_dir/cap"
printf 1 >"$stub_dir/nototal"
rm -f "$cache"
want_refresh "paging without a total: short page ends it" "$stub/rows"
eq "paging without a total: every row arrived" "$(tail -n +2 "$cache" | jq 'length')" "2500"

stub_reset
gen_rows 1200
printf 500 >"$stub_dir/cap"
rm -f "$cache"
want_refresh "a cap below the page size is caught by the reported total" "$stub/rows"
eq "cap below page size: every row arrived" "$(tail -n +2 "$cache" | jq 'length')" "1200"

stub_reset
gen_rows 1000
printf 1000 >"$stub_dir/cap"
rm -f "$cache"
want_refresh "exactly one full page, then an empty one" "$stub/rows"
eq "exact page boundary: every row arrived" "$(tail -n +2 "$cache" | jq 'length')" "1000"

good_sum="$(cache_sum)"
stub_reset
gen_rows 2500
printf 3000 >"$stub_dir/lie_total"
refresh_keeps "a read that ends before the reported total is not the whole list" "$stub/rows"
stub_reset
gen_rows 2500
printf 1 >"$stub_dir/ignore_offset"
refresh_keeps "a server that ignores offset is refused, not half-read" "$stub/rows"
stub_reset
gen_rows 2500
printf 1 >"$stub_dir/ignore_offset"
printf 1 >"$stub_dir/nototal"
refresh_keeps "a server that ignores offset and reports no total is refused" "$stub/rows"
eq "the good list survived the paging failures" "$(cache_sum)" "$good_sum"

# api key: both headers, never in argv
stub_reset
set_rows "$member2"
printf 'secretkey123' >"$stub_dir/need_key"
rm -f "$cache"
if refresh "$stub/rows" ; then echo "FAIL a source that needs a key refuses a request without one"; fail=1; else echo "ok   a source that needs a key refuses a request without one"; fi
want_refresh "STRFRY_MEMBERS_APIKEY is accepted as apikey + Bearer" "$stub/rows" STRFRY_MEMBERS_APIKEY=secretkey123
eq "apikey request carried both headers" "$(count 'auth=ok' "$stub_dir/log")" "1"
eq "keyed fetch stored the key" "$(cache_keys)" "$(sorted "$member2")"
refresh_keeps "a wrong key keeps the last good list" "$stub/rows" STRFRY_MEMBERS_APIKEY=wrong
: >"$stub_dir/log"
printf '%s' 2 >"$stub_dir/slow_seconds"
( export STRFRY_MEMBERS_URL="$stub/slow" STRFRY_MEMBERS_CACHE_FILE="$cache" STRFRY_MEMBERS_APIKEY=secretkey123
  run_plugin --refresh-once ) </dev/null >"$work/key.out" 2>"$work/key.err" &
key_pid=$!
seen_curl=0 leaked=0
for _ in 1 2 3 4 5 6 7 8; do
  snapshot="$(ps -axww -o args= 2>/dev/null || true)"
  case "$snapshot" in *curl*) seen_curl=1 ;; esac
  case "$snapshot" in *secretkey123*) leaked=1 ;; esac
  sleep 0.2
done
wait "$key_pid" || true
eq "the key never shows up in a process argument list" "$leaked" "0"
eq "the check above looked while curl was running" "$seen_curl" "1"
eq "the key never shows up in the plugin's output" \
  "$(grep -l secretkey123 "$work/key.out" "$work/key.err" 2>/dev/null | wc -l | tr -d ' ')" "0"

# a list that outlives max-stale is dropped when the source stays down
stub_reset
set_rows "$member1"
rm -f "$cache"
want_refresh "stale: initial fetch" "$stub/rows"
sleep 2
rc=0
refresh "$dead_url" STRFRY_MEMBERS_MAX_STALE_SECONDS=1 || rc=$?
eq "stale: a failed refresh still reports failure" "$rc" "1"
eq "stale: the list older than max-stale is dropped" "$(cache_keys)" "[]"
mcheck "stale: the dropped member is refused" "$(ev new 1 "$member1" '[]')" "$reject"
want_refresh "stale: a good fetch brings the list back" "$stub/rows"
eq "stale: list restored" "$(cache_keys)" "$(sorted "$member1")"

# the refresher is for http(s)/file sources only and never reads stdin
rc=0
( unset STRFRY_MEMBERS_URL; run_plugin --refresh-once ) </dev/null >/dev/null 2>&1 || rc=$?
eq "--refresh-once without a URL is an error" "$rc" "2"

# -- live plugin: one long-lived process, a refresher beside it --------------

live_start() { # slot VAR=val...   (fds: a -> 7/8, b -> 5/6)
  local slot=$1 kv
  shift
  mkfifo "$work/$slot.in" "$work/$slot.out"
  (
    for kv in "$@"; do export "$kv"; done
    ${LIVE_PRE:-:}
    exec_plugin
  ) <"$work/$slot.in" >"$work/$slot.out" 2>"$work/$slot.err" &
  case $slot in
    a) live_pid_a=$! ; exec 7>"$work/a.in" 8<"$work/a.out" ;;
    b) live_pid_b=$! ; exec 5>"$work/b.in" 6<"$work/b.out" ;;
  esac
}
live_ask() { # slot jsonl -> one response line, or TIMEOUT
  local slot=$1 infd outfd resp
  case $slot in a) infd=7 outfd=8 ;; b) infd=5 outfd=6 ;; esac
  printf '%s\n' "$2" >&"$infd"
  if read -r -t 8 -u "$outfd" resp; then printf '%s' "$resp"; else printf 'TIMEOUT'; fi
}
live_close() { # slot: close stdin (EOF) and wait for the plugin to exit
  local slot=$1 pid
  case $slot in
    a) pid=$live_pid_a; exec 7>&- ;;
    b) pid=$live_pid_b; exec 5>&- ;;
  esac
  wait_until 6 not_alive "$pid" || kill -9 "$pid" 2>/dev/null || true
  case $slot in a) exec 8<&- ;; b) exec 6<&- ;; esac
  rm -f "$work/$slot.in" "$work/$slot.out"
}
not_alive() { ! kill -0 "$1" 2>/dev/null; }
alive() { kill -0 "$1" 2>/dev/null; }
refresher_pid() { # plugin-pid -> pid of its refresher
  local f="$cache.refresher.$1" p=""
  if [ -r "$f" ]; then read -r p <"$f" || true; fi
  printf '%s' "$p"
}
have_refresher() { [ -n "$(refresher_pid "$1")" ]; }
lock_owner() { local o=""; if [ -r "$cache.lock/pid" ]; then read -r o <"$cache.lock/pid" || true; fi; printf '%s' "$o"; }
lock_owned_by() { [ "$(lock_owner)" = "$1" ]; }
fetches() { count '^/rows' "$stub_dir/log"; }
fetch_count_at_least() { [ "$(fetches)" -ge "$1" ]; }

fast="STRFRY_MEMBERS_TICK_SECONDS=0.2"

# a member added to the source is admitted after a refresh, no restart
stub_reset
set_rows "$member1"
rm -rf "$cache" "$cache".*
live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 "$fast"
wait_until 8 cache_has "$member1" || true
eq "live: a member present at start is admitted" "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$accept"
eq "live: a not-yet-member is refused" "$(live_ask a "$(ev new 1 "$member2" '[]')")" "$reject"
set_rows "$member1" "$member2"
wait_until 8 cache_has "$member2" || true
eq "live: the new member is admitted by the same process, no restart" \
  "$(live_ask a "$(ev new 1 "$member2" '[]')")" "$accept"
assert "live: the plugin process is the one that started" alive "$live_pid_a"
set_rows "$member1"
wait_until 8 sh -c "! tail -n +2 '$cache' | jq -e --arg k '$member2' 'index(\$k) != null' >/dev/null"
eq "live: a member removed from the source is refused again" \
  "$(live_ask a "$(ev new 1 "$member2" '[]')")" "$reject"
live_close a

# nothing the refresher does may reach stdout
stub_reset
rm -rf "$cache" "$cache".*
live_start a "STRFRY_MEMBERS_URL=$dead_url" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=1 "$fast"
sleep 2.5
stray=""
if read -r -t 1 -u 8 stray; then :; else stray=""; fi
eq "stdout stays silent while the refresher keeps failing" "$stray" ""
eq "stdout carries exactly one line per event" \
  "$(live_ask a "$(ev new 1 "$allowed" '[]')")" "$accept"
live_close a

# a miss triggers one bounded refresh and never blocks the event
stub_reset
set_rows "$member1"
rm -rf "$cache" "$cache".*
live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=3600 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=2 "$fast"
wait_until 8 cache_has "$member1" || true
eq "miss: the periodic refresh did not fire again by itself" "$(fetches)" "1"
set_rows "$member1" "$member2"
eq "miss: the event that caused the miss is refused" \
  "$(live_ask a "$(ev new 1 "$member2" '[]')")" "$reject"
wait_until 6 cache_has "$member2" || true
eq "miss: the retry succeeds" "$(live_ask a "$(ev new 1 "$member2" '[]')")" "$accept"
eq "miss: that took exactly one extra fetch" "$(fetches)" "2"
before_burst="$(fetches)"
end=$(($(now) + 5))
n=0
while [ "$(now)" -lt "$end" ]; do
  n=$((n + 1))
  k="$(printf '%064x' "$((n + 100000))")"
  live_ask a "$(ev new 1 "$k" '[]')" >/dev/null
  sleep 0.1
done
sleep 1
burst_fetches=$(($(fetches) - before_burst))
echo "     ($n events from fresh keys caused $burst_fetches refreshes in ~6s)"
assert "miss: a burst of fresh keys caused at least one refresh" test "$burst_fetches" -ge 1
assert "miss: and no more than one per 2s window (3 in ~6s)" test "$burst_fetches" -le 3
live_close a

# the refresher belongs to the plugin: EOF, SIGTERM, SIGKILL, restart
stub_reset
set_rows "$member1"
start_live_a() {
  rm -rf "$cache".lock "$cache".work.* "$cache".miss
  live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
    STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 "$fast"
}

start_live_a
wait_until 5 have_refresher "$live_pid_a" || true
rpa="$(refresher_pid "$live_pid_a")"
assert "refresher: one is running beside the plugin" alive "${rpa:-0}"
assert "refresher: it holds the lock for this plugin" lock_owned_by "$live_pid_a"
live_close a
assert "refresher: gone after EOF on stdin" wait_until 3 not_alive "${rpa:-0}"
assert "refresher: lock released after EOF" test ! -e "$cache.lock"
assert "refresher: pid file removed after EOF" test ! -e "$cache.refresher.$live_pid_a"

start_live_a
wait_until 5 have_refresher "$live_pid_a" || true
live_ask a "$(ev new 1 "$member1" '[]')" >/dev/null
rpa="$(refresher_pid "$live_pid_a")"
kill -TERM "$live_pid_a"
assert "refresher: the plugin exits on SIGTERM" wait_until 3 not_alive "$live_pid_a"
assert "refresher: gone after SIGTERM" wait_until 3 not_alive "${rpa:-0}"
exec 7>&- 8<&-
rm -f "$work/a.in" "$work/a.out"

start_live_a
wait_until 5 have_refresher "$live_pid_a" || true
rpa="$(refresher_pid "$live_pid_a")"
kill -KILL "$live_pid_a"
assert "refresher: an orphan notices its plugin died (SIGKILL) and exits" wait_until 4 not_alive "${rpa:-0}"
exec 7>&- 8<&-
rm -f "$work/a.in" "$work/a.out"

# restart: the new plugin's refresher is the only one left
start_live_a
wait_until 5 have_refresher "$live_pid_a" || true
rpa="$(refresher_pid "$live_pid_a")"
old_pid="$live_pid_a"
kill -TERM "$old_pid"
wait_until 3 not_alive "$old_pid" || true
exec 7>&- 8<&-
rm -f "$work/a.in" "$work/a.out"
live_start b "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 "$fast"
wait_until 6 lock_owned_by "$live_pid_b" || true
assert "restart: the new plugin owns the refresher lock" lock_owned_by "$live_pid_b"
wait_until 5 have_refresher "$live_pid_b" || true
rpb="$(refresher_pid "$live_pid_b")"
assert "restart: the old refresher is gone" wait_until 3 not_alive "${rpa:-0}"
assert "restart: the new refresher is running" alive "${rpb:-0}"
eq "restart: the new plugin answers from the shared cache" \
  "$(live_ask b "$(ev new 1 "$member1" '[]')")" "$accept"

# a second live plugin on the same cache does not start a second fetcher
live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 "$fast"
sleep 1
assert "two plugins: the lock stays with the first one" lock_owned_by "$live_pid_b"
eq "two plugins: the second one still answers from the shared cache" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$accept"
live_close a
live_close b

# -- a stale refresher lock must not disable the feature ---------------------
# /tmp can survive a container restart, so a lock left behind by a killed
# plugin may name a pid that is now the new plugin itself, or any other live
# process. Neither may keep the refresher from fetching.

plant_self_lock() { # runs inside the subshell that becomes the plugin
  mkdir "$cache.lock"
  # $BASHPID needs bash 4; the parent of a child shell is this subshell
  sh -c 'printf "%s\n" "$PPID"' >"$cache.lock/pid"
}
plant_foreign_lock() { # $foreign_pid is a live process that is not a refresher
  mkdir "$cache.lock"
  printf '%s\n' "$foreign_pid" >"$cache.lock/pid"
}

stub_reset
set_rows "$member1"
rm -rf "$cache" "$cache".*
LIVE_PRE=plant_self_lock live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 "$fast"
assert "stale lock naming the plugin's own pid: the source is fetched" wait_until 6 fetch_count_at_least 1
wait_until 6 cache_has "$member1" || true
eq "stale lock naming the plugin's own pid: a listed member is admitted" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$accept"
assert "stale lock naming the plugin's own pid: the plugin owns the lock now" lock_owned_by "$live_pid_a"
live_close a

stub_reset
set_rows "$member1"
rm -rf "$cache" "$cache".*
sleep 60 &
foreign_pid=$!
LIVE_PRE=plant_foreign_lock live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 \
  STRFRY_MEMBERS_FETCH_TIMEOUT_SECONDS=1 STRFRY_MEMBERS_LOCK_STALE_SECONDS=2 "$fast"
assert "stale lock naming an unrelated live process: the source is fetched" wait_until 8 fetch_count_at_least 1
wait_until 6 cache_has "$member1" || true
eq "stale lock naming an unrelated live process: a listed member is admitted" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$accept"
live_close a
kill "$foreign_pid" 2>/dev/null || true

# ...while a live, heartbeating owner keeps its lock for as long as it lives
stub_reset
set_rows "$member1"
rm -rf "$cache" "$cache".*
live_start b "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 \
  STRFRY_MEMBERS_LOCK_STALE_SECONDS=2 "$fast"
wait_until 6 lock_owned_by "$live_pid_b" || true
live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=600 \
  STRFRY_MEMBERS_LOCK_STALE_SECONDS=2 "$fast"
sleep 5
assert "a heartbeating owner keeps the lock past the stale window" lock_owned_by "$live_pid_b"
live_close a
live_close b

# -- the max-stale drop must not depend on one process staying alive ----------

stub_reset
set_rows "$member1"
rm -rf "$cache" "$cache".*
live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=1 \
  STRFRY_MEMBERS_MAX_STALE_SECONDS=3 "$fast"
wait_until 6 have_refresher "$live_pid_a" || true
wait_until 6 cache_has "$member1" || true
eq "stale: the member is admitted while the source is up" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$accept"
rp_old="$(refresher_pid "$live_pid_a")"
kill -KILL "$rp_old" 2>/dev/null || true
touch "$stub_dir/down"
sleep 8
eq "stale: after the refresher is killed and the source is down, the old list is dropped" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$reject"
eq "stale: a static key is still admitted" \
  "$(live_ask a "$(ev new 1 "$allowed" '[]')")" "$accept"
rp_new="$(refresher_pid "$live_pid_a")"
assert "stale: the killed refresher was replaced by a live one" alive "${rp_new:-0}"
assert "stale: the replacement is a different process" test "$rp_new" != "$rp_old"
rm -f "$stub_dir/down"
wait_until 6 cache_has "$member1" || true
eq "stale: when the source comes back the member is admitted again" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$accept"
live_close a

# a refresher that is alive but wedged (stopped) cannot keep an old list in force
stub_reset
set_rows "$member1"
rm -rf "$cache" "$cache".*
live_start a "STRFRY_MEMBERS_URL=$stub/rows" "STRFRY_MEMBERS_CACHE_FILE=$cache" \
  STRFRY_MEMBERS_REFRESH_SECONDS=1 STRFRY_MEMBERS_MISS_REFRESH_SECONDS=1 \
  STRFRY_MEMBERS_MAX_STALE_SECONDS=3 "$fast"
wait_until 6 have_refresher "$live_pid_a" || true
wait_until 6 cache_has "$member1" || true
eq "wedged: the member is admitted while the refresher works" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$accept"
rp_wedged="$(refresher_pid "$live_pid_a")"
kill -STOP "$rp_wedged" 2>/dev/null || true
sleep 6
eq "wedged: a list older than max-stale is refused" \
  "$(live_ask a "$(ev new 1 "$member1" '[]')")" "$reject"
eq "wedged: a static key is still admitted" \
  "$(live_ask a "$(ev new 1 "$allowed" '[]')")" "$accept"
kill -CONT "$rp_wedged" 2>/dev/null || true
live_close a
assert "wedged: the stopped refresher is gone once the plugin ends" wait_until 3 not_alive "${rp_wedged:-0}"

# -- feature off: the same final command as before, no state at all ----------

for off in unset empty; do
  rm -rf "$work/off" && mkdir "$work/off"
  if [ "$off" = empty ]; then offenv="STRFRY_MEMBERS_URL="; else offenv="STRFRY_UNRELATED=1"; fi
  live_start a "$offenv" "STRFRY_MEMBERS_CACHE_FILE=$work/off/cache.json"
  eq "off($off): answers like today" "$(live_ask a "$(ev new 1 "$random" '[]')")" "$reject"
  comm="$(ps -o comm= -p "$live_pid_a" | tr -d ' ')"
  eq "off($off): the plugin process is jq itself" "${comm##*/}" "jq"
  live_close a
  assert "off($off): no members state was created" test -z "$(find "$work/off" -mindepth 1 | head -n 1)"
done

exit "$fail"
