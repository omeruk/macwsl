#!/bin/sh
# The measurements of Rosetta (prompts/10-rosetta.md, "Speed targets"): the cold start to a
# prompt with Rosetta's share and entry against `mawd serve --without-rosetta` (target: adds under
# 20 ms to the median), the hand-written x86_64 fixture against its arm64 counterpart from
# `execve` to its exit status, first run after a boot and warm, `availability`, and a clean
# shutdown with and without the share. For the owner's official run, under the conditions of
# docs/decisions/0020-distribution-figures.md, "Official measurements": restart the Mac, connect
# it to AC power, turn Low Power Mode off, leave only Terminal open, and run:
#
#   caffeinate -dims scripts/measure-rosetta.sh
#
# The script prints the load averages (sysctl -n vm.loadavg) at the start; the integration
# script's last lines carry the time at the end.
#
# The measurements are the RosettaMeasurements suite in Tests/mawdTests. This script runs them
# through scripts/integration-test.sh, so they use the same arrangement as the integration
# tests: the test daemon under the label dev.maw.mawd.integration-test, never dev.maw.mawd; its
# logs in a temporary directory; the test distribution installed from the cached image and
# removed on exit; state.json restored; and the same check on exit that nothing is left behind.
# The programs are the fixtures of Tests/Fixtures/rosetta, checked against SHA256SUMS and copied
# into the run's own directory; nothing is downloaded. The suite runs only here, never with the
# other integration tests. Each measurement prints its runs, median, and slowest on lines that
# start with "measurement:".
#
# Usage: scripts/measure-rosetta.sh [<measurement>]
#
# With <measurement>, the name of one test of the suite, such as measuresColdStartToAPrompt, it
# runs only that test.

set -eu

cd "$(dirname "$0")/.."

suite=RosettaMeasurements
filter=$suite
only=""
if [ $# -gt 1 ]; then
    echo "usage: scripts/measure-rosetta.sh [<measurement>]" >&2
    exit 64
elif [ $# -eq 1 ]; then
    # A Swift name, and a test of the suite: an @Test function, not a helper or a comment.
    case "$1" in
        *[!A-Za-z0-9_]* | [!A-Za-z_]*) known=false ;;
        *) known=true ;;
    esac
    if [ "$known" = false ] ||
        ! grep -Eq "^[[:space:]]*@Test func $1\(\)" "Tests/mawdTests/$suite.swift"; then
        echo "measure-rosetta.sh: no measurement is named $1" >&2
        exit 64
    fi
    # The suite's whole name and the parentheses, so that no other test whose name starts or
    # ends the same way runs.
    filter="(^|\.)$suite/$1\(\)"
    only=", only $1"
fi

load=$(sysctl -n vm.loadavg)
manifest="$HOME/Library/Application Support/maw/kernel/manifest.json"
guest=$(plutil -extract guestVersion raw -o - "$manifest" 2> /dev/null || echo unknown)
echo "measure-rosetta.sh: $(date -u +%Y-%m-%dT%H:%M:%SZ), commit $(git rev-parse --short=12 HEAD)," \
    "guest files $guest, load average $load$only"
# vm.loadavg prints "{ 1.23 1.45 1.67 }"; the first number is the one-minute average.
one_minute=$(echo "$load" | awk '{ print $2 }')
if ! awk -v load="$one_minute" 'BEGIN { exit !(load < 2) }'; then
    echo "measure-rosetta.sh: the one-minute load average is $one_minute, not under 2; this run" \
        "does not meet the rule for the official measurements." >&2
fi
MAW_MEASURE=1 exec scripts/integration-test.sh --filter "$filter"
