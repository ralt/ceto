#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-only
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p artifacts/.docs-container-gems artifacts/docs-site artifacts/docs-preview
ln -sfn ../docs-site artifacts/docs-preview/ceto
printf '%s\n' '<meta http-equiv="refresh" content="0;url=/ceto/"><a href="/ceto/">Ceto documentation</a>' > artifacts/docs-preview/index.html
exec docker run --rm -w /source/docs \
  -e BUNDLE_GEMFILE=/source/docs/Gemfile -e BUNDLE_PATH=/gems -e BUNDLE_FROZEN=true \
  -v "$PWD:/source:ro" -v "$PWD/artifacts/.docs-container-gems:/gems" \
  -v "$PWD/artifacts/docs-site:/output" \
  ruby:3.3.4@sha256:d4233f4242ea25346f157709bb8417c615e7478468e2699c8e86a4e1f0156de8 \
  bash -c 'bundle install && bundle exec jekyll build --source /source/docs --destination /output --trace && chmod -R a+rX /output'
