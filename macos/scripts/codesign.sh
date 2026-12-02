#!/bin/bash
# Shared signing helper; sourced after ROOT is set.
#
# codesign_retry ARGS...: runs codesign, retrying a few times when Apple's
# timestamp service can't be reached, which is passing but would otherwise
# fail a release that already took most of an hour to build and notarize.
codesign_retry() {
    local attempt output
    for attempt in 1 2 3 4 5; do
        if output="$(codesign "$@" 2>&1)"; then
            if [ -n "$output" ]; then printf '%s\n' "$output" >&2; fi
            return 0
        fi
        printf '%s\n' "$output" >&2
        case "$output" in
            *[Tt]imestamp*) ;;
            *) return 1 ;;
        esac
        if [ "$attempt" = 5 ]; then return 1; fi
        echo "==> codesign could not reach Apple's timestamp service; retrying in $((attempt * 15))s" >&2
        sleep "$((attempt * 15))"
    done
}
