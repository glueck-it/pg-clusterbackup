# Test host for tests/run-linux.sh: Debian with PostgreSQL, PHP and a mail client.
# BASE_IMAGE lets the same cases run on another release, e.g. debian:bookworm (PHP 8.2).
ARG BASE_IMAGE=debian:trixie
FROM ${BASE_IMAGE}
RUN apt-get update -qq \
 && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends \
      postgresql postgresql-common sudo jq curl php-cli python3 procps >/dev/null \
 && rm -rf /var/lib/apt/lists/*
