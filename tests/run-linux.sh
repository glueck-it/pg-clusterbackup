#!/usr/bin/env bash
# Runs tests/cases.sh against the Bash and the PHP port, each in a fresh container.
#
#   tests/run-linux.sh                                  # Debian, both ports
#   BASE_IMAGE=debian:bookworm tests/run-linux.sh       # another release
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")"
base="${BASE_IMAGE:-debian:trixie}"
image="pg-clusterbackup-test:${base//[:\/]/-}"
# Git Bash on Windows: Docker needs the drive path, and /repo must not be rewritten.
repo="$(cd .. && { pwd -W 2>/dev/null || pwd; })"
export MSYS_NO_PATHCONV=1

[[ $# -gt 0 ]] || set -- bash php
docker build -q --build-arg "BASE_IMAGE=${base}" -t "$image" . >/dev/null
result=0
for port in "$@"; do
  # SYS_ADMIN: some cases mount small filesystems inside the container.
  docker run --rm --cap-add SYS_ADMIN --security-opt apparmor=unconfined -v "${repo}:/repo:ro" "$image" bash /repo/tests/cases.sh "$port" || result=1
done
exit "$result"
