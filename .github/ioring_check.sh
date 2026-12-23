#!/usr/bin/env bash
#
# Temporary check that runs 'ntcf_test.t' three ways:
#
#   1. The default Linux driver (EPOLL, a reactor), with the change.
#   2. The io_uring driver (a proactor), with the change.
#   3. The io_uring driver, without the change. This run must fail on the byte
#      counters, which shows that run 2 exercises the proactor.

set -uo pipefail

cd /workspace/ntf-core || exit 1

jobs=$(getconf _NPROCESSORS_ONLN)
system_source=groups/ntc/ntcf/ntcf_system.cpp
logs=/tmp/logs
mkdir -p "${logs}"

unset DISTRIBUTION_REFROOT
unset PREFIX

build_test_driver() {
    cmake --build build --target ntcf_test.t --parallel "${jobs}"
    local rc=${?}
    if [ ${rc} -ne 0 ]; then
        echo "RESULT: build failed: rc = ${rc}"
        exit 1
    fi
    binary=$(find "$(pwd)/build" -name ntcf_test.t -type f -perm -u+x | head -n 1)
    if [ -z "${binary}" ]; then
        echo "RESULT: test driver not found"
        exit 1
    fi
}

run_test_driver() {
    local log="${logs}/${1}.log"
    timeout 120 "${binary}" -v 5 > "${log}" 2>&1
    local rc=${?}
    echo "::group::Log: ${1} (last 150 lines)"
    tail -n 150 "${log}"
    echo "::endgroup::"
    return ${rc}
}

describe_driver() {
    local log="${logs}/${1}.log"
    echo "  epoll log lines:    $(grep -c 'Epoll' "${log}")"
    echo "  io_uring log lines: $(grep -c 'I/O ring' "${log}")"
}

echo "=== Configure ==="
./configure --prefix /opt/bb \
            --output /workspace/ntf-core/build \
            --jobs "${jobs}" \
            --standalone \
            --debug \
            --with-ioring \
            --without-warnings \
            --without-warnings-as-errors
if [ ${?} -ne 0 ]; then
    echo "RESULT: configure failed"
    exit 1
fi

echo "=== Run 1: default driver (EPOLL), with the change ==="
build_test_driver
run_test_driver run1
rc1=${?}

echo "=== Run 2: io_uring driver, with the change ==="
sed -i '0,/return "EPOLL";/s//return "IORING";/' "${system_source}"
grep -n -m 1 'return "IORING";' "${system_source}" || exit 1
build_test_driver
run_test_driver run2
rc2=${?}

repeat_failures=0
for i in $(seq 1 25); do
    timeout 120 "${binary}" > "${logs}/repeat.log" 2>&1
    rc=${?}
    if [ ${rc} -ne 0 ]; then
        repeat_failures=$((repeat_failures + 1))
        echo "Repeat ${i} failed: rc = ${rc}"
        tail -n 20 "${logs}/repeat.log"
    fi
done

echo "=== Run 3: io_uring driver, without the change ==="
cp .baseline/ntcp_streamsocket.cpp groups/ntc/ntcp/ntcp_streamsocket.cpp
cp .baseline/ntcp_streamsocket.h groups/ntc/ntcp/ntcp_streamsocket.h
build_test_driver
run_test_driver run3
rc3=${?}

echo
echo "=================== SUMMARY ==================="
echo "Run 1: EPOLL, with the change:       rc = ${rc1} (expect 0)"
describe_driver run1
echo "Run 2: io_uring, with the change:    rc = ${rc2} (expect 0)"
describe_driver run2
echo "       repeated 25 times, failures:  ${repeat_failures} (expect 0)"
echo "Run 3: io_uring, without the change: rc = ${rc3} (expect nonzero)"
describe_driver run3
echo "       assertion that failed:"
grep -A 2 'Assertion failed' "${logs}/run3.log" | sed 's/^/         /'
echo "==============================================="

if [ ${rc1} -eq 0 ] &&
   [ ${rc2} -eq 0 ] &&
   [ ${repeat_failures} -eq 0 ] &&
   [ ${rc3} -ne 0 ] &&
   grep -q 'Assertion failed.*totalBytes' "${logs}/run3.log"; then
    echo "RESULT: all three runs behaved as expected"
    exit 0
fi

echo "RESULT: at least one run did not behave as expected"
exit 1
