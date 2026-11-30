#!/bin/sh
# The measurements of Mac programs from Linux (prompts/09-interop.md, "Speed targets", pull
# request A): a warm `mac /usr/bin/true` in pipe mode and in terminal mode, a copy of
# `/usr/bin/true` under /mnt/mac through the binfmt_misc entry against `mac`, 1 GiB through a Mac
# /bin/cat against `maw -e cat`, the agent's CPU time per minute on an idle machine, and the cold
# start to a prompt, the last two against `mawd serve --without-interop`. For the owner's official
# run, restart the Mac, connect it to AC power, turn Low Power Mode off, leave only Terminal open,
# wait until the one-minute load average is under 2, and run:
#
#   caffeinate -dims scripts/measure-interop.sh
#
# The measurements are the InteropMeasurements suite in Tests/mawdTests. This script runs them
# through scripts/integration-test.sh, so they use the same arrangement as the integration
# tests: the test daemon under the label dev.maw.mawd.integration-test, never dev.maw.mawd; its
# logs in a temporary directory; the test distribution installed from the cached image and
# removed on exit; state.json restored; and the same check on exit that nothing is left behind.
# The Mac programs are Apple's /usr/bin/true and /bin/cat, and a copy of /usr/bin/true in the
# run's own directory under the test's cache directory; nothing reads a protected folder. The
# suite runs only here, never with the other integration tests. Each measurement runs 5 times
# and prints its median and its slowest run on lines that start with "measurement:".
#
# Usage: scripts/measure-interop.sh [<measurement>]
#
# With <measurement>, the name of one test of the suite, such as measuresAWarmMacTrue, it runs
# only that test.

set -eu

cd "$(dirname "$0")/.."

suite=InteropMeasurements
filter=$suite
only=""
if [ $# -gt 1 ]; then
    echo "usage: scripts/measure-interop.sh [<measurement>]" >&2
    exit 64
elif [ $# -eq 1 ]; then
    # A Swift name, and a test of the suite: an @Test function, not a helper or a comment.
    case "$1" in
        *[!A-Za-z0-9_]* | [!A-Za-z_]*) known=false ;;
        *) known=true ;;
    esac
    if [ "$known" = false ] ||
        ! grep -Eq "^[[:space:]]*@Test func $1\(\)" "Tests/mawdTests/$suite.swift"; then
        echo "measure-interop.sh: no measurement is named $1" >&2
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
echo "measure-interop.sh: $(date -u +%Y-%m-%dT%H:%M:%SZ), commit $(git rev-parse --short=12 HEAD)," \
    "guest files $guest, load average $load$only"
# vm.loadavg prints "{ 1.23 1.45 1.67 }"; the first number is the one-minute average.
one_minute=$(echo "$load" | awk '{ print $2 }')
if ! awk -v load="$one_minute" 'BEGIN { exit !(load < 2) }'; then
    echo "measure-interop.sh: the one-minute load average is $one_minute, not under 2; this run" \
        "does not meet the rule for the official measurements." >&2
fi
MAW_MEASURE=1 exec scripts/integration-test.sh --filter "$filter"
