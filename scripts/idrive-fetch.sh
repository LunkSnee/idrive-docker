#!/bin/sh
# idrive-fetch.sh <url> <file> <pattern>: download <url> from IDrive's servers to <file>, and
# check that its first 4 KB match the grep pattern <pattern> (the installer starts with "#!",
# the version file names linuxScriptVersion).
#
# curl retries network errors and HTTP 408/429/5xx a few seconds apart. Answers that come and go
# (those, HTTP 403, or a web page instead of the file, which IDrive sometimes serves GitHub's
# runners with HTTP 200) are tried again, at most 3 times, 60 s apart (gently, in case of a rate
# limit), and then exit 2. Any other answer (such as HTTP 404, or a file without <pattern>) means
# IDrive moved or changed the file: exit 1 at once. Every miss is reported with the HTTP status,
# the address it ended up at and the page's title. Requests name this project in their User-Agent.
# Used by the Dockerfile (plain sh), scripts/version.sh and the Build and Publish workflow.
set -eu
url=$1
out=$2
pattern=$3
ua="idrive-docker-build (+${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY:-LunkSnee/idrive-docker})"

for attempt in 1 2 3; do
    rc=0
    : > "$out"
    # No --fail: HTTP errors are judged below, so that --retry-all-errors retries only network
    # errors (and the transient HTTP codes --retry always covers), not a 403 or a 404.
    meta=$(curl -sSL --connect-timeout 20 --retry 3 --retry-all-errors -A "$ua" \
        -w '%{http_code} %{url_effective}' -o "$out" "$url") || rc=$?
    code=${meta%% *}
    if [ "$rc" = 0 ] && [ "$code" -lt 400 ] && head -c 4096 "$out" | grep -q -- "$pattern"; then
        exit 0
    fi
    title=$(head -c 65536 "$out" 2>/dev/null | tr -d '\r\n' |
        sed -n 's:.*<[Tt][Ii][Tt][Ll][Ee][^>]*>\([^<]*\)<.*:\1:p' | head -c 200)
    echo "Attempt $attempt: $url did not return the expected file" \
        "(curl exit $rc, HTTP ${code:-000} from ${meta#* }${title:+, page title \"$title\"})." >&2
    status=2                                       # may pass: try again
    case "$rc:$code" in
        0:403|0:408|0:429|0:5??) ;;                # refused or overloaded
        0:[45]??) status=1 ;;                      # moved or gone
        0:*) if [ -s "$out" ] && ! head -c 4096 "$out" | grep -qi '<html\|<!doctype html'; then
                 status=1                          # a file, but not the expected one
             fi ;;                                 # else a web page (or nothing)
    esac                                           # rc != 0: a network error
    if [ "$status" = 1 ] || [ "$attempt" = 3 ]; then
        echo "It starts: $(head -c 160 "$out" 2>/dev/null | tr -cd '[:print:]')" >&2
        exit "$status"
    fi
    echo "Trying again in 60 s." >&2
    sleep 60
done
