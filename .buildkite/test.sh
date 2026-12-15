#!/usr/bin/env bash
# Run only the public contract. A failed checkout or test fails the job.
set -euo pipefail
cd "$(dirname "$0")/.."

unset NMC_CONFIG AF_SOURCE_MD_DATA_ROOT
export BUNDLE_FROZEN=true
export GIT_TERMINAL_PROMPT=0
scratch="$(mktemp -d "${TMPDIR:-/tmp}/mf-pipeline-ci.XXXXXXXX")"
trap 'rm -rf "$scratch"' EXIT
export TMPDIR="$scratch"
export AF_SOURCE_MD_ROOT="$scratch/af-source-md"

# The reader is public Ruby code. All source and catalog data are synthetic.
reader_revision=073e9e62252961eafadb78e19022b14182a6965a
git clone --quiet --no-checkout https://github.com/dtnorris/af-source-md.git "$AF_SOURCE_MD_ROOT"
git -C "$AF_SOURCE_MD_ROOT" checkout --quiet --detach "$reader_revision"

ruby --version
bundle --version
bundle check || bundle install
bundle exec rake test:contract
