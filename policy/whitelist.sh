#!/bin/sh
# strfry write-policy plugin: accept events only from whitelisted pubkeys.
#
# Replaces nostr-rs-relay's `restricted_writes` / "Event publishing restricted
# to N pubkey(s)" setting, which strfry has no equivalent for in config.
#
# STRFRY_ALLOWED_PUBKEYS is a comma-separated list of hex pubkeys (64 chars,
# not npub). An empty list rejects everything, which fails closed on purpose:
# a misconfigured relay should refuse writes rather than accept the world.
#
# Exemption: kind 1059 (NIP-59 gift wrap) is accepted from ANY author provided
# it has EXACTLY ONE `p` tag and that tag names a whitelisted pubkey (64 hex
# chars). NIP-59 signs every gift wrap with a fresh one-time key, so an author
# whitelist can never admit them; scoping on the single recipient keeps the
# relay an inbox for members only (extra `p` tags cannot piggyback on a
# member), while still letting external NIP-17 clients write to a member.
# Reads of kinds 4 and 1059 stay NIP-42 gated in strfry.conf.
#
# Exemption: kind 24133 (NIP-46 remote signer request or response) is accepted
# from ANY author provided it has EXACTLY ONE `p` tag holding a 64-hex pubkey
# (the other party). NIP-46 clients sign with a throwaway client key and the
# remote signer may use a key that is not the member's own, so neither author
# nor recipient can be checked against the whitelist; the shape check is all
# the protocol allows. Kind 24133 is ephemeral: strfry relays it to live
# subscribers and keeps it only for ephemeralEventsLifetimeSeconds
# (strfry.conf), serving it to matching REQs in that window, then deletes
# it. Size is bounded by strfry.conf
# (maxEventSize, maxNumTags, maxTagValSize), as for gift wraps. Reads of 24133
# are NOT NIP-42 gated unless strfry.conf lists it in restrictedReadKinds; the
# content is NIP-44 encrypted to the recipient. Every other kind still goes
# through the author whitelist.
#
# Implemented as a single streaming jq process rather than a shell read loop.
# strfry waits for a response before sending the next event, so per-event
# process spawns would become the relay's write throughput ceiling.
#
# Optional members source (off unless STRFRY_MEMBERS_URL is set): an author, or
# a gift-wrap recipient, is also admitted when it is in a list of pubkeys the
# plugin fetches over HTTPS in the background. See FORK.md for the variables,
# the response shapes and the failure behaviour. With the variable unset this
# script ends in the very `exec jq` at the bottom, exactly as before; the
# members code below is function definitions that are never called.
#
# How a list that changes reaches a streaming jq: jq cannot reload anything,
# so in members mode a thin shell reader sits in front of it. Per event it does
# one tiny read (the first line of the cache file, a generation stamp). Only
# when that stamp changed does it hand jq a control line carrying the new list,
# validated first; jq keeps the list as state between events (`foreach`). No
# process is spawned per event and no network call is made on the event path.
# A stamp, not the file's mtime: mtime has one-second resolution on some
# filesystems and would miss two refreshes inside the same second.
#
# The refresher is a background child of the plugin, run by a small supervisor
# that restarts it if it dies. Neither writes to stdout (that is strfry's
# answer channel); both are stopped when the plugin ends (EOF or SIGTERM) and
# exit by themselves within one tick if the plugin dies without cleanup
# (SIGKILL). The refresher takes a lock so a restart never leaves two of them
# fetching. The lock records the plugin pid and a heartbeat the owner renews
# every tick; a lock is taken over when its owner is dead, when it names the
# very plugin that wants it (a leftover from an earlier life whose pid was
# reused), or when its heartbeat has not changed for a while (a wedged owner, or
# a pid that now belongs to some unrelated process).
#
# The max-stale rule does not depend on the refresher either: the supervisor
# raises a flag file when the cache is older than max-stale, and the stage-1
# reader, which already looks at the cache per event, treats the flag as an
# empty list. A refresher that is dead, stopped or stuck therefore cannot keep
# an old list in force.
set -eu

# ---------------------------------------------------------------------------
# Members source. Nothing below runs unless STRFRY_MEMBERS_URL is set (or the
# script is called with --refresh-once); see the dispatch right above the
# final exec.
#
# Files, all derived from STRFRY_MEMBERS_CACHE_FILE ($CACHE):
#   $CACHE                 line 1: "<epoch of last good fetch> <generation> <count>"
#                          line 2: JSON array of lowercase hex pubkeys
#   $CACHE.lock/pid        pid of the plugin whose refresher owns the lock
#   $CACHE.lock/hb         heartbeat: changes every tick while the owner lives
#   $CACHE.stale           exists while the cache is older than max-stale
#   $CACHE.miss            exists when an event was refused and a refresh may help
#   $CACHE.refresher.<pid> pid of that plugin's refresher (for diagnostics)
#   $CACHE.work.<pid>      scratch for one fetch, removed when it ends
# ---------------------------------------------------------------------------

m_log() { printf 'whitelist: %s\n' "$*" >&2; }

# m_int <value> <default> <min>: a plain non-negative integer, else the default.
m_int() {
    mi_v=$1
    case $mi_v in ''|*[!0-9]*) printf '%s' "$2"; return 0 ;; esac
    while [ "${#mi_v}" -gt 1 ] && [ "${mi_v#0}" != "$mi_v" ]; do mi_v=${mi_v#0}; done
    if [ "$mi_v" -ge "$3" ]; then printf '%s' "$mi_v"; else printf '%s' "$2"; fi
}

m_setup() {
    URL=${STRFRY_MEMBERS_URL:-}
    APIKEY=${STRFRY_MEMBERS_APIKEY:-}
    REFRESH=$(m_int "${STRFRY_MEMBERS_REFRESH_SECONDS:-}" 60 1)
    MISS=$(m_int "${STRFRY_MEMBERS_MISS_REFRESH_SECONDS:-}" 10 1)
    TIMEOUT=$(m_int "${STRFRY_MEMBERS_FETCH_TIMEOUT_SECONDS:-}" 3 1)
    MAXSTALE=$(m_int "${STRFRY_MEMBERS_MAX_STALE_SECONDS:-}" 21600 1)
    PAGE=$(m_int "${STRFRY_MEMBERS_PAGE_SIZE:-}" 1000 1)
    # How long a lock heartbeat may stand still before the lock counts as
    # abandoned. One fetch can take up to TIMEOUT seconds per page and the owner
    # beats between pages, so twice that plus a margin never trips on a live one.
    HBSTALE=$(m_int "${STRFRY_MEMBERS_LOCK_STALE_SECONDS:-}" $((2 * TIMEOUT + 5)) 1)
    CACHE=${STRFRY_MEMBERS_CACHE_FILE:-/tmp/strfry-members.json}
    # Seconds between refresher wake-ups. Whole seconds in production; the test
    # suite sets a fraction to keep itself fast.
    TICK=${STRFRY_MEMBERS_TICK_SECONDS:-1}
    case $TICK in ''|0|0.0|0.00|*[!0-9.]*|.*|*.*.*|*.) TICK=1 ;; esac
    MAXBYTES=16777216   # per response
    MAXPAGES=500
    nl='
'
    PAGE_JQ='
        def valid: type == "string" and test("^[0-9a-fA-F]{64}$");
        if length != 1 then empty else .[0] end
        | if type == "object" and ((.pubkeys // null) | type) == "array"
              and (.pubkeys | all(.[]; valid))
          then "object \(.pubkeys | length)", (.pubkeys[] | ascii_downcase)
          elif type == "array" and all(.[]; type == "object" and (.pubkey | valid))
          then "array \(length)", (.[].pubkey | ascii_downcase)
          else empty end'
    case $CACHE in
        */*) cdir=${CACHE%/*}; [ -n "$cdir" ] || cdir=/ ;;
        *) cdir=. ;;
    esac
    [ -d "$cdir" ] || mkdir -p "$cdir" 2>/dev/null || m_log "cannot create $cdir"
    m_gen=0
    m_last_count=""
    HB_ON=""
    m_hbn=0
}

# m_alive <pid>: running, and not a zombie that nobody has waited for.
m_alive() {
    kill -0 "$1" 2>/dev/null || return 1
    if [ -r "/proc/$1/stat" ]; then
        mal_st=""
        { read -r mal_st <"/proc/$1/stat"; } 2>/dev/null || :
        mal_st=${mal_st##*) }
        case $mal_st in Z*) return 1 ;; esac
    fi
    return 0
}

# m_hb: renew the lock heartbeat. Only the lock owner does it (HB_ON), and the
# value only has to differ from the previous one.
m_hb() {
    [ -n "$HB_ON" ] || return 0
    m_hbn=$((m_hbn + 1))
    { printf '%s\n' "$m_hbn" >"$CACHE.lock/hb"; } 2>/dev/null || :
}

# m_get <url>: one GET into $W/body and $W/hdr. Succeeds only for a 2xx answer
# (or a readable file:// URL). Nothing is followed: a redirect is a failure.
# The API key travels on curl's stdin as a header file, so it is never in a
# process argument list and never on disk.
m_get() {
    rm -f "$W/body" "$W/hdr"
    set -- -q -sS --connect-timeout "$TIMEOUT" --max-time "$TIMEOUT" --max-redirs 0 \
        --proto '=http,https,file' --max-filesize "$MAXBYTES" \
        -H 'Accept: application/json' -H 'Prefer: count=exact' \
        -D "$W/hdr" -o "$W/body" -w '%{http_code}' "$1"
    if [ -n "$APIKEY" ]; then
        mg_code=$(printf 'apikey: %s\nAuthorization: Bearer %s\n' "$APIKEY" "$APIKEY" \
            | curl "$@" -H @-) || { m_log "members request failed"; return 1; }
    else
        mg_code=$(curl "$@" </dev/null) || { m_log "members request failed"; return 1; }
    fi
    # --max-filesize does not always bite on a response of unknown length.
    if [ -f "$W/body" ] && [ "$(wc -c <"$W/body")" -gt "$MAXBYTES" ]; then
        m_log "members response larger than $MAXBYTES bytes"
        return 1
    fi
    case $mg_code in
        2??) return 0 ;;
        000) case $URL in file://*) return 0 ;; esac ;;
    esac
    m_log "members source answered HTTP $mg_code"
    return 1
}

# Total row count from "Content-Range: 0-999/2500", empty when not reported.
m_total() {
    tr -d '\r' <"$W/hdr" 2>/dev/null \
        | sed -n 's|^[Cc][Oo][Nn][Tt][Ee][Nn][Tt]-[Rr][Aa][Nn][Gg][Ee]:.*/\([0-9][0-9]*\)[[:space:]]*$|\1|p' \
        | tail -n 1
}

# m_fetch: the whole list into $W/keys (one lowercase key per line), or failure.
# A {"pubkeys":[...]} answer is the whole list by definition. A PostgREST array
# is paged with limit/offset until the reported total is reached; when the
# server reports no total, a short page ends it. A partial read is a failure.
m_fetch() {
    W="$CACHE.work.$$"
    rm -rf "$W"
    mkdir -p "$W" 2>/dev/null || { m_log "cannot create $W"; return 1; }
    : >"$W/keys"
    mf_offset=0
    mf_pages=0
    while :; do
        mf_pages=$((mf_pages + 1))
        m_hb
        if [ "$mf_pages" -gt "$MAXPAGES" ]; then m_log "members list longer than $MAXPAGES pages"; return 1; fi
        mf_url=$URL
        case $URL in
            http://*|https://*)
                case $URL in *\?*) mf_sep='&' ;; *) mf_sep='?' ;; esac
                mf_url="${URL}${mf_sep}limit=${PAGE}&offset=${mf_offset}" ;;
        esac
        m_get "$mf_url" || return 1
        jq -rs "$PAGE_JQ" "$W/body" >"$W/page" 2>/dev/null || :
        mf_shape=""
        mf_n=""
        { read -r mf_shape mf_n <"$W/page"; } 2>/dev/null || :
        case $mf_shape in
            object|array) ;;
            *) m_log "members response is not a list of 64-hex pubkeys"; return 1 ;;
        esac
        case $mf_n in ''|*[!0-9]*) return 1 ;; esac
        if [ -f "$W/prev" ] && cmp -s "$W/body" "$W/prev"; then
            m_log "members source ignores offset; refusing a partial read"
            return 1
        fi
        tail -n +2 "$W/page" >>"$W/keys"
        [ "$mf_shape" = object ] && return 0
        case $URL in http://*|https://*) ;; *) return 0 ;; esac
        mf_offset=$((mf_offset + mf_n))
        mf_total=$(m_total)
        if [ -n "$mf_total" ]; then
            [ "$mf_offset" -ge "$mf_total" ] && return 0
            if [ "$mf_n" -eq 0 ]; then
                m_log "members source stopped at $mf_offset of $mf_total; refusing a partial read"
                return 1
            fi
        else
            [ "$mf_n" -ge "$PAGE" ] || return 0
        fi
        mv -f "$W/body" "$W/prev"
    done
}

# m_write_cache <epoch> <keys-file>: atomically replace the cache.
m_write_cache() {
    m_gen=$((m_gen + 1))
    mw_out=$(jq -Rnc '[inputs | select(length > 0)] | unique | (length, .)' "$2") || return 1
    mw_count=${mw_out%%"$nl"*}
    mw_list=${mw_out#*"$nl"}
    mw_tmp="$CACHE.tmp.$$"
    printf '%s %s.%s.%s %s\n%s\n' "$1" "$(date +%s)" "$$" "$m_gen" "$mw_count" "$mw_list" >"$mw_tmp" \
        || { rm -f "$mw_tmp"; return 1; }
    mv -f "$mw_tmp" "$CACHE"
}

# Sets H_EPOCH and H_COUNT from the cache header (empty when absent or garbled).
m_read_header() {
    mh_h=""
    { read -r mh_h <"$CACHE"; } 2>/dev/null || :
    mh_e=${mh_h%% *}
    mh_r=${mh_h#"$mh_e"}
    mh_r=${mh_r# }
    mh_g=${mh_r%% *}
    mh_c=${mh_r#"$mh_g"}
    mh_c=${mh_c# }
    case $mh_e in ''|*[!0-9]*) mh_e="" ;; esac
    case $mh_c in ''|*[!0-9]*) mh_c="" ;; esac
    H_EPOCH=$mh_e
    H_COUNT=$mh_c
}

# m_refresh: one fetch. A good list replaces the cache. A failed fetch leaves
# the last good list in place, unless that list is older than max-stale, in
# which case it is replaced by an empty one.
m_refresh() {
    mr_now=$(date +%s)
    if m_fetch; then
        mr_rc=0
        m_write_cache "$mr_now" "$W/keys" || mr_rc=1
        rm -rf "$W"
        if [ "$mr_rc" -ne 0 ]; then m_log "could not write $CACHE"; return 1; fi
        if [ "$mw_count" != "$m_last_count" ]; then
            m_log "members list updated: $mw_count keys"
            m_last_count=$mw_count
        fi
        return 0
    fi
    rm -rf "$W"
    m_read_header
    if [ -n "$H_EPOCH" ] && [ "${H_COUNT:-0}" != 0 ] && [ $((mr_now - H_EPOCH)) -gt "$MAXSTALE" ]; then
        m_write_cache "$H_EPOCH" /dev/null || :
        m_last_count=0
        m_log "members list older than ${MAXSTALE}s and the source is unreachable: dropped"
    fi
    return 1
}

# The cache list as a JSON array, or [] when the cache is missing, garbled or
# older than max-stale. Run when the generation stamp changes, never per event.
m_load_list() {
    ml_h=""
    ml_raw=""
    { { IFS= read -r ml_h; IFS= read -r ml_raw; } <"$CACHE"; } 2>/dev/null || :
    ml_e=${ml_h%% *}
    case $ml_e in ''|*[!0-9]*) printf '[]'; return 0 ;; esac
    ml_now=$(date +%s)
    if [ $((ml_now - ml_e)) -gt "$MAXSTALE" ]; then printf '[]'; return 0; fi
    ml_list=$(printf '%s\n' "$ml_raw" | jq -ce \
        'select(type == "array" and all(.[]; type == "string" and test("^[0-9a-f]{64}$")))' 2>/dev/null) || ml_list=""
    if [ -n "$ml_list" ]; then printf '%s' "$ml_list"; else printf '[]'; fi
}

# Stage 1: forward strfry's lines to jq, preceded by a control line whenever the
# cache generation stamp or the stale flag changed since the last one. While the
# stale flag is up the list jq holds is empty.
m_stage1() {
    s1_seen=""
    s1_state=""
    while IFS= read -r s1_line || [ -n "$s1_line" ]; do
        s1_cur=""
        { read -r s1_cur <"$CACHE"; } 2>/dev/null || :
        if [ -e "$CACHE.stale" ]; then s1_flag=stale; else s1_flag=ok; fi
        if [ "$s1_cur" != "$s1_seen" ] || [ "$s1_flag" != "$s1_state" ]; then
            s1_seen=$s1_cur
            s1_state=$s1_flag
            if [ "$s1_flag" = stale ]; then s1_list='[]'; else s1_list=$(m_load_list); fi
            printf '{"type":"members","list":%s}\n' "$s1_list"
        fi
        printf '%s\n' "$s1_line"
    done
}

# Stage 3: forward jq's answers to strfry untouched. A refusal flags a miss for
# the refresher: this is a file touch, so the answer is never held up.
m_stage3() {
    while IFS= read -r s3_out || [ -n "$s3_out" ]; do
        printf '%s\n' "$s3_out"
        case $s3_out in
            *'"action":"reject","msg":"blocked: not on write whitelist"}')
                [ -e "$CACHE.miss" ] || { : >"$CACHE.miss"; } 2>/dev/null || : ;;
        esac
    done
}

# The decision, kept equal to the filter at the bottom of this file: the static
# list plus the members the control lines deliver. Any change to one of the two
# filters must be made to both; the tests run the same cases through each.
m_jq() {
    exec jq -nc --unbuffered --arg allowed "${STRFRY_ALLOWED_PUBKEYS:-}" '
        (
            $allowed
            | ascii_downcase
            | split(",")
            | map(gsub("^\\s+|\\s+$"; ""))
            | map(select(length > 0))
        ) as $static
        | (reduce $static[] as $k ({}; .[$k] = true)) as $staticset
        | foreach inputs as $req (
            { members: {}, out: null };
            if $req.type == "members" then
                { members: (reduce ($req.list // [])[] as $k ({}; .[$k] = true)), out: null }
            elif $req.type == "new" then
                .members as $m
                | .out = (
                    def ok($k): ($staticset[$k] // false) or ($m[$k] // false);
                    if (
                          $req.event.kind == 1059
                          and (
                              [ ($req.event.tags // [])[]
                                | select(type == "array" and .[0] == "p") ] as $ptags
                              | ($ptags | length) == 1
                                and ($ptags[0][1] | type == "string")
                                and ($ptags[0][1] | ascii_downcase | . as $recipient
                                     | ($recipient | test("^[0-9a-f]{64}$"))
                                       and ok($recipient))
                          )
                      ) or (
                          $req.event.kind == 24133
                          and (
                              [ ($req.event.tags // [])[]
                                | select(type == "array" and .[0] == "p") ] as $ptags
                              | ($ptags | length) == 1
                                and ($ptags[0][1] | type == "string")
                                and ($ptags[0][1] | ascii_downcase | test("^[0-9a-f]{64}$"))
                          )
                      ) or ok($req.event.pubkey | ascii_downcase) then
                        { id: $req.event.id, action: "accept" }
                    else
                        { id: $req.event.id, action: "reject",
                          msg: "blocked: not on write whitelist" }
                    end
                )
            else
                .out = null
            end;
            .out | select(. != null)
        )
    '
}

# m_acquire <plugin-pid>: take the refresher lock, or wait until it is free. A
# lock is abandoned, and taken over at once, when its owner is dead or when it
# names this very plugin (a leftover of an earlier life: this plugin has not
# taken it yet, so it cannot be the live owner). Otherwise it is abandoned once
# neither its owner nor its heartbeat has changed for HBSTALE seconds, which
# covers a pid that now belongs to an unrelated process and an owner that hangs.
m_acquire() {
    ma_pp=$1
    ma_seen=""
    ma_since=$(date +%s)
    while :; do
        kill -0 "$ma_pp" 2>/dev/null || return 1
        if mkdir "$CACHE.lock" 2>/dev/null; then
            printf '%s\n' "$ma_pp" >"$CACHE.lock/pid" 2>/dev/null || return 1
            HB_ON=1
            m_hb
            return 0
        fi
        ma_owner=""
        ma_hb=""
        { read -r ma_owner <"$CACHE.lock/pid"; } 2>/dev/null || :
        { read -r ma_hb <"$CACHE.lock/hb"; } 2>/dev/null || :
        ma_now=$(date +%s)
        if [ "$ma_owner|$ma_hb" != "$ma_seen" ]; then
            ma_seen="$ma_owner|$ma_hb"
            ma_since=$ma_now
        fi
        ma_stale=0
        if [ "$ma_owner" = "$ma_pp" ]; then
            ma_stale=1
        elif [ -n "$ma_owner" ] && ! m_alive "$ma_owner"; then
            ma_stale=1
        elif [ $((ma_now - ma_since)) -ge "$HBSTALE" ]; then
            ma_stale=1
        fi
        if [ "$ma_stale" = 1 ]; then
            if mv "$CACHE.lock" "$CACHE.lock.old.$ma_pp" 2>/dev/null; then
                rm -rf "$CACHE.lock.old.$ma_pp"
                ma_seen=""
                continue
            fi
        fi
        sleep "$TICK"
    done
}

# The background refresher. Its stdout is /dev/null (see m_main). It fetches at
# once, then every REFRESH seconds, and sooner when a refusal flagged a miss,
# but no more often than once per MISS seconds. The window is strictly greater
# than MISS whole seconds, which with one-second clock resolution guarantees
# more than MISS real seconds between two fetches. After a failed fetch it
# retries after MISS seconds instead of waiting a full interval.
m_refresher() {
    mf2_pp=$1
    m_acquire "$mf2_pp" || exit 0
    mf2_last=0
    while :; do
        kill -0 "$mf2_pp" 2>/dev/null || break
        mf2_owner=""
        { read -r mf2_owner <"$CACHE.lock/pid"; } 2>/dev/null || :
        [ "$mf2_owner" = "$mf2_pp" ] || exit 0
        m_hb
        mf2_now=$(date +%s)
        mf2_since=$((mf2_now - mf2_last))
        mf2_due=0
        if [ "$mf2_since" -ge "$REFRESH" ]; then
            mf2_due=1
        elif [ -e "$CACHE.miss" ] && [ "$mf2_since" -gt "$MISS" ]; then
            mf2_due=1
        fi
        if [ "$mf2_due" = 1 ]; then
            rm -f "$CACHE.miss"
            if m_refresh; then
                mf2_last=$mf2_now
            else
                mf2_last=$((mf2_now - REFRESH + MISS))
            fi
        fi
        sleep "$TICK"
    done
    [ "$mf2_owner" = "$mf2_pp" ] && rm -rf "$CACHE.lock" || :
}

# Raise or lower the stale flag by the age of the cache (see the header).
m_watch_stale() {
    m_read_header
    mws_now=$(date +%s)
    if [ -n "$H_EPOCH" ] && [ $((mws_now - H_EPOCH)) -gt "$MAXSTALE" ]; then
        [ -e "$CACHE.stale" ] || { : >"$CACHE.stale"; } 2>/dev/null || :
    else
        rm -f "$CACHE.stale"
    fi
}

# What the supervisor does when it ends: stop the refresher (a stopped one needs
# the CONT to see the TERM) and release what the plugin owned.
m_sv_end() {
    trap '' TERM INT HUP
    if [ -n "$sv_rp" ]; then
        kill "$sv_rp" 2>/dev/null || :
        kill -CONT "$sv_rp" 2>/dev/null || :
        wait "$sv_rp" 2>/dev/null || :
    fi
    sv_owner=""
    { read -r sv_owner <"$CACHE.lock/pid"; } 2>/dev/null || :
    [ "$sv_owner" = "$sv_pp" ] && rm -rf "$CACHE.lock" || :
    rm -f "$CACHE.refresher.$sv_pp"
}

# The supervisor: a background child of the plugin that keeps one refresher
# alive and watches the age of the cache. Like the refresher it never writes to
# stdout and ends by itself, within one tick, when the plugin is gone.
m_supervisor() {
    sv_pp=$1
    sv_rp=""
    trap 'm_sv_end; exit 0' TERM INT HUP
    while kill -0 "$sv_pp" 2>/dev/null; do
        if [ -z "$sv_rp" ] || ! m_alive "$sv_rp"; then
            if [ -n "$sv_rp" ]; then
                wait "$sv_rp" 2>/dev/null || :
                m_log "members refresher ended; restarting it"
            fi
            ( m_refresher "$sv_pp" ) >/dev/null 3<&- </dev/null &
            sv_rp=$!
            printf '%s\n' "$sv_rp" >"$CACHE.refresher.$sv_pp" 2>/dev/null || :
        fi
        m_watch_stale
        sleep "$TICK" & wait $! || :
    done
    m_sv_end
}

m_cleanup() {
    trap '' TERM INT HUP
    if [ -n "${SPID:-}" ]; then
        kill "$SPID" 2>/dev/null || :
        wait "$SPID" 2>/dev/null || :
    fi
    if [ -n "${GPID:-}" ]; then kill "$GPID" 2>/dev/null || :; fi
    mc_owner=""
    { read -r mc_owner <"$CACHE.lock/pid"; } 2>/dev/null || :
    [ "$mc_owner" = "$$" ] && rm -rf "$CACHE.lock" || :
    rm -rf "$CACHE.work.$$" "$CACHE.refresher.$$" "$CACHE.tmp.$$"
}

m_main() {
    m_setup
    exec 3<&0
    trap 'm_cleanup; exit 143' TERM INT HUP
    ( m_supervisor "$$" ) >/dev/null 3<&- </dev/null &
    SPID=$!
    { m_stage1 | m_jq | m_stage3; } <&3 &
    GPID=$!
    exec 3<&-
    mm_rc=0
    wait "$GPID" || mm_rc=$?
    m_cleanup
    exit "$mm_rc"
}

# --refresh-once: one synchronous fetch, for the operator ("does the source
# work from inside this container?") and for the tests.
m_refresh_once() {
    m_setup
    if [ -z "$URL" ]; then m_log "STRFRY_MEMBERS_URL is not set"; exit 2; fi
    if m_refresh; then
        printf 'members: %s keys cached in %s\n' "$(tail -n +2 "$CACHE" | jq 'length')" "$CACHE"
        exit 0
    fi
    exit 1
}

if [ "${1:-}" = "--refresh-once" ]; then m_refresh_once; fi
if [ -n "${STRFRY_MEMBERS_URL:-}" ]; then m_main; fi

exec jq -c --unbuffered --arg allowed "${STRFRY_ALLOWED_PUBKEYS:-}" '
    # Anything other than a "new" request needs no response.
    select(.type == "new")
    | . as $req
    | (
        $allowed
        | ascii_downcase
        | split(",")
        | map(gsub("^\\s+|\\s+$"; ""))
        | map(select(length > 0))
      ) as $whitelist
    | if (
          $req.event.kind == 1059
          and (
              [ ($req.event.tags // [])[]
                | select(type == "array" and .[0] == "p") ] as $ptags
              | ($ptags | length) == 1
                and ($ptags[0][1] | type == "string")
                and ($ptags[0][1] | ascii_downcase | . as $recipient
                     | ($recipient | test("^[0-9a-f]{64}$"))
                       and ($whitelist | index($recipient)))
          )
      ) or (
          $req.event.kind == 24133
          and (
              [ ($req.event.tags // [])[]
                | select(type == "array" and .[0] == "p") ] as $ptags
              | ($ptags | length) == 1
                and ($ptags[0][1] | type == "string")
                and ($ptags[0][1] | ascii_downcase | test("^[0-9a-f]{64}$"))
          )
      ) or ($whitelist | index($req.event.pubkey | ascii_downcase)) then
          { id: $req.event.id, action: "accept" }
      else
          { id: $req.event.id, action: "reject",
            msg: "blocked: not on write whitelist" }
      end
'
