#!/usr/bin/env bash

set -euo pipefail

if [[ "${GITHUB_REF_TYPE:-}" == "tag" && "${GITHUB_REF_NAME:-}" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]]; then
  printf 'publish=true\ntag=%s\n' "${GITHUB_REF_NAME}" >>"${GITHUB_OUTPUT}"
else
  echo "::notice::not a version tag; nothing to publish"
  echo "publish=false" >>"${GITHUB_OUTPUT}"
fi
