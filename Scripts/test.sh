#!/bin/zsh
# Runs Minnow's tests without wasting CPU on cold builds, simulator clones or hung runs.
#
#   Scripts/test.sh                    unit tests (the default while iterating)
#   Scripts/test.sh ui                 the whole UI suite; run it once, before review
#   Scripts/test.sh all                unit tests, then the UI suite
#   Scripts/test.sh ui MinnowUITests/MinnowUITests/testRenamingAChatKeepsItsPlaceInTheSidebar
#   Scripts/test.sh unit 'MinnowTests/MinnowTests/someTest()'
#
# Extra arguments are -only-testing identifiers. Environment:
#   SIMULATOR_ID   simulator to use (default: a dedicated "Minnow Tests" iPhone, created once;
#                  UI tests reset the app's data, so don't point this at one you use by hand)
#   TEST_TIMEOUT   seconds before a run counts as hung (default: unit 600, UI 2400,
#                  600 when specific tests are named)
set -u

root=${0:A:h:h}
suite=${1:-unit}
(( $# )) && shift

case $suite in
    unit) targets=(MinnowTests); limit=600 ;;
    ui) targets=(MinnowUITests); limit=2400 ;;
    all) "$0" unit && exec "$0" ui; exit $? ;;
    *) sed -n '2,17p' "$0"; exit 64 ;;
esac
if (( $# )); then
    targets=("$@")
    limit=600
fi
limit=${TEST_TIMEOUT:-$limit}

# One build folder per checkout: an unchanged rebuild takes seconds, while a fresh
# folder recompiles all of MLX.
derived_data=$root/DerivedData/Tests
mkdir -p "$derived_data"
log=$derived_data/test-$suite.log

simulator=${SIMULATOR_ID:-}
if [[ -z $simulator ]]; then
    simulator=$(xcrun simctl list devices available | sed -nE 's/^ *Minnow Tests \(([0-9A-F-]{36})\).*/\1/p' | head -1)
fi
if [[ -z $simulator ]]; then
    device_type=$(xcrun simctl list devicetypes | sed -nE 's/^iPhone [0-9]+ Pro \((.*)\)$/\1/p' | tail -1)
    simulator=$(xcrun simctl create "Minnow Tests" "$device_type") || exit 1
fi

# Parallel testing stays off: it boots simulator clones, and nearly every UI test is in
# one class, which Xcode never splits between them.
xcodebuild test \
    -project "$root/Minnow.xcodeproj" -scheme Minnow \
    -destination "platform=iOS Simulator,id=$simulator" \
    -derivedDataPath "$derived_data" \
    -parallel-testing-enabled NO \
    "${targets[@]/#/-only-testing:}" > "$log" 2>&1 &
build=$!
trap 'kill $build 2>/dev/null; exit 130' INT TERM

print "Running $suite tests; full log: $log"
start=$SECONDS
while kill -0 $build 2>/dev/null; do
    if (( SECONDS - start >= limit )); then
        # Only this run's process: other checkouts may be testing at the same time.
        kill $build 2>/dev/null
        sleep 5
        kill -9 $build 2>/dev/null
        tail -20 "$log"
        print "HUNG: stopped after ${limit}s"
        exit 124
    fi
    sleep 1
done
wait $build
result=$?

# The app's own log lines start with a timestamp; tests provoke errors on purpose.
grep -vE '^[0-9]{4}-[0-9]{2}-[0-9]{2} ' "$log" |
    grep -E 'error:|✘|Test run with|Executed [1-9][0-9]* test|^\*\* TEST' | sort -u | tail -40
print "Exit $result after $(( SECONDS - start ))s"
exit $result
