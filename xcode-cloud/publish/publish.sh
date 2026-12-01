#!/usr/bin/env bash

API_URL="https://api.appstoreconnect.apple.com"
ARTIFACT_TYPE="STAPLED_NOTARIZED_ARCHIVE"
POLL_INTERVAL="${POLL_INTERVAL:-30}"
MAX_PAGES=10

function fail()
{
  echo "::error::$*" >&2
  return 1
}

function base64url()
{
  openssl base64 -A | tr '+/' '-_' | tr -d '='
}

# Converts a DER ECDSA P-256 signature to the 64 byte form JWT uses.
function der_to_raw()
{
  local integers
  local hex=""
  local value

  integers=$(openssl asn1parse -inform DER | sed -n 's/.*INTEGER *:\([0-9A-F]*\)$/\1/p') || return 1
  [ "$(wc -l <<<"${integers}")" -eq 2 ] || return 1

  while IFS= read -r value; do
    while [ "${#value}" -lt 64 ]; do value="0${value}"; done
    [ "${#value}" -eq 64 ] || return 1
    hex+="${value}"
  done <<<"${integers}"

  xxd -r -p <<<"${hex}"
}

# App Store Connect rejects tokens that live longer than 20 minutes, so every poll signs a new one.
function create_token()
{
  local now
  local key
  local message
  local signature

  now=$(date +%s)
  message="$(jq -cjn --arg kid "${ASC_KEY_ID}" '{alg: "ES256", kid: $kid, typ: "JWT"}' | base64url)"
  message+=".$(jq -cjn --arg iss "${ASC_ISSUER_ID}" --argjson now "${now}" '{iss: $iss, iat: $now, exp: ($now + 900), aud: "appstoreconnect-v1"}' | base64url)"
  key="${WORK}/key.p8"
  (umask 077 && printf '%s\n' "${ASC_PRIVATE_KEY}" >"${key}")
  signature=$(printf '%s' "${message}" | openssl dgst -sha256 -sign "${key}" 2>/dev/null | der_to_raw | base64url) || signature=""
  rm -f "${key}"
  [ -n "${signature}" ] || { fail "asc-private-key cannot sign"; return 1; }
  printf '%s.%s' "${message}" "${signature}"
}

function api_get()
{
  local url="$1"

  [[ "${url}" == /* ]] && url="${API_URL}${url}"
  [[ "${url}" == "${API_URL}/"* ]] || { fail "unexpected App Store Connect URL"; return 1; }
  curl --fail --silent --show-error --globoff --proto '=https' --connect-timeout 15 --max-time 60 --retry 3 --header @<(printf 'Authorization: Bearer %s\n' "${TOKEN}") "${url}"
}

# Prints the id of the Xcode Cloud product built from the repository.
function find_product()
{
  local document
  local ids

  document=$(api_get "/v1/ciProducts?limit=200&include=primaryRepositories") || return 1
  ids=$(jq -r --arg repository "${GITHUB_REPOSITORY}" '
    [.included[]? | select(.type == "scmRepositories" and ((.attributes.ownerName + "/" + .attributes.repositoryName) | ascii_downcase) == ($repository | ascii_downcase)) | .id] as $repositories
    | .data[] | select([.relationships.primaryRepositories.data[]?.id] | any(. as $id | $repositories | index($id))) | .id' <<<"${document}") || return 1
  [ -n "${ids}" ] || { fail "no Xcode Cloud product builds ${GITHUB_REPOSITORY}"; return 1; }
  [ "$(wc -l <<<"${ids}")" -eq 1 ] || { fail "several Xcode Cloud products build ${GITHUB_REPOSITORY}"; return 1; }
  echo "${ids}"
}

# Prints "<id> <number> <progress> <status>" for the newest run of the workflow on the tag, or nothing.
function find_run()
{
  local document
  local run
  local page
  local url="/v1/ciProducts/${PRODUCT}/buildRuns?limit=200&sort=-number&include=workflow,sourceBranchOrTag"

  for (( page = 1; page <= MAX_PAGES; page++ )); do
    document=$(api_get "${url}") || return 1
    run=$(jq -r --arg workflow "${WORKFLOW_NAME}" --arg tag "${TAG}" --arg commit "${GITHUB_SHA}" '
      ([.included[]? | select(.type == "ciWorkflows" and .attributes.name == $workflow) | .id]) as $workflows
      | ([.included[]? | select(.type == "scmGitReferences" and .attributes.kind == "TAG" and .attributes.name == $tag) | .id]) as $references
      | [.data[]
        | select((.relationships.workflow.data.id // "") as $id | $workflows | index($id))
        | select((.relationships.sourceBranchOrTag.data.id // "") as $id | $references | index($id))
        | select(.attributes.sourceCommit.commitSha == $commit)]
      | max_by(.attributes.number) // empty
      | "\(.id) \(.attributes.number) \(.attributes.executionProgress) \(.attributes.completionStatus // "NONE")"' <<<"${document}") || return 1
    [ -z "${run}" ] || { echo "${run}"; return 0; }
    url=$(jq -r '.links.next // empty' <<<"${document}") || return 1
    [ -n "${url}" ] || return 0
  done
}

# Prints the download URL of the notarized archive of a run, or nothing.
function find_artifact()
{
  local run="$1"
  local action
  local actions
  local artifacts
  local urls=""

  actions=$(api_get "/v1/ciBuildRuns/${run}/actions?limit=200" | jq -r '.data[].id') || return 1

  for action in ${actions}; do
    artifacts=$(api_get "/v1/ciBuildActions/${action}/artifacts?limit=200" | jq -r --arg type "${ARTIFACT_TYPE}" '.data[] | select(.attributes.fileType == $type) | .attributes.downloadUrl // empty') || return 1
    [ -z "${artifacts}" ] || urls+="${artifacts}"$'\n'
  done

  [ "$(grep -c . <<<"${urls}")" -le 1 ] || { fail "the build has several ${ARTIFACT_TYPE} artifacts"; return 1; }
  printf '%s' "${urls%$'\n'}"
}

# Sets BUILD and ARTIFACT_URL once the Xcode Cloud build of the tag has its notarized archive.
function wait_for_artifact()
{
  local deadline=$(( SECONDS + TIMEOUT_MINUTES * 60 ))
  local reason
  local found
  local run
  local progress
  local status

  PRODUCT=""

  while true; do
    TOKEN=$(create_token) || return 1
    [ -n "${PRODUCT}" ] || PRODUCT=$(find_product) || return 1
    found=$(find_run) || { fail "cannot read the Xcode Cloud builds"; return 1; }
    read -r run BUILD progress status <<<"${found}"

    if [ -z "${run:-}" ]; then
      reason="no ${WORKFLOW_NAME} build for tag ${TAG}"
    elif [ "${progress}" != "COMPLETE" ]; then
      reason="${WORKFLOW_NAME} build ${BUILD} is ${progress}"
    elif [ "${status}" != "SUCCEEDED" ]; then
      fail "${WORKFLOW_NAME} build ${BUILD} ended with ${status}"
      return 1
    else
      ARTIFACT_URL=$(find_artifact "${run}") || return 1
      [ -z "${ARTIFACT_URL}" ] || return 0
      reason="${WORKFLOW_NAME} build ${BUILD} has no ${ARTIFACT_TYPE} artifact"
    fi

    [ "${SECONDS}" -lt "${deadline}" ] || { fail "${reason} after ${TIMEOUT_MINUTES} minutes"; return 1; }
    echo "Waiting: ${reason}"
    sleep "${POLL_INTERVAL}"
  done
}

function download()
{
  [[ "${ARTIFACT_URL}" == https://* ]] || { fail "the artifact has no https download URL"; return 1; }
  curl --fail --silent --show-error --location --globoff --proto '=https' --connect-timeout 15 --max-time 900 --retry 3 --output "${WORK}/archive.zip" "${ARTIFACT_URL}" || { fail "cannot download the artifact"; return 1; }
}

# Sets APP to the only application of the archive.
function extract_app()
{
  local apps

  ditto -x -k "${WORK}/archive.zip" "${WORK}/archive" || { fail "cannot extract the archive"; return 1; }
  apps=$(find "${WORK}/archive" -type d -name '*.app' -prune)
  [ -n "${apps}" ] || { fail "the archive holds no application"; return 1; }
  [ "$(wc -l <<<"${apps}")" -eq 1 ] || { fail "the archive holds several applications"; return 1; }
  APP="${apps}"
  [[ "${APP##*/}" =~ ^[A-Za-z0-9._-]+$ ]] || { fail "the application name is not supported"; return 1; }
}

function verify_app()
{
  local signature
  local assessment
  local build

  codesign --verify --deep --strict "${APP}" || { fail "the code signature is invalid"; return 1; }
  signature=$(codesign --display --verbose=2 "${APP}" 2>&1) || { fail "cannot read the code signature"; return 1; }
  grep -qxF "TeamIdentifier=${TEAM_ID}" <<<"${signature}" || { fail "the application is not signed by team ${TEAM_ID}"; return 1; }
  grep -q '^Authority=Developer ID Application: ' <<<"${signature}" || { fail "the application is not signed with Developer ID"; return 1; }
  xcrun stapler validate "${APP}" >/dev/null || { fail "no notarization ticket is stapled"; return 1; }
  assessment=$(spctl --assess --type execute --verbose=2 "${APP}" 2>&1) || { fail "Gatekeeper rejects the application: ${assessment}"; return 1; }
  grep -qxF 'source=Notarized Developer ID' <<<"${assessment}" || { fail "Gatekeeper does not see a notarized application"; return 1; }
  build=$(plutil -extract CFBundleVersion raw "${APP}/Contents/Info.plist") || { fail "cannot read the build number"; return 1; }
  [ "${build}" == "${BUILD}" ] || { fail "the application is build ${build}, expected ${BUILD}"; return 1; }
}

function upload_file()
{
  local file="$1"
  local key="${PREFIX%/}/${TAG}/${file}"
  local checksum
  local existing

  checksum=$(openssl dgst -sha256 -binary "${WORK}/${file}" | openssl base64 -A) || return 1

  if aws s3api put-object --bucket "${BUCKET}" --key "${key}" --body "${WORK}/${file}" --checksum-sha256 "${checksum}" --if-none-match '*' >/dev/null; then
    echo "Uploaded s3://${BUCKET}/${key}"
    return 0
  fi

  existing=$(aws s3api head-object --bucket "${BUCKET}" --key "${key}" --checksum-mode ENABLED --query ChecksumSHA256 --output text) || { fail "cannot upload s3://${BUCKET}/${key}"; return 1; }
  [ "${existing}" == "${checksum}" ] || { fail "s3://${BUCKET}/${key} already exists with other content"; return 1; }
  echo "s3://${BUCKET}/${key} is already uploaded"
}

function upload()
{
  local name="${APP##*/}"

  ditto -c -k --sequesterRsrc --keepParent "${APP}" "${WORK}/${name}.zip" || { fail "cannot archive the application"; return 1; }
  (cd "${WORK}" && shasum -a 256 "${name}.zip" >"${name}.zip.sha256") || return 1
  upload_file "${name}.zip" && upload_file "${name}.zip.sha256"
}

function validate_inputs()
{
  [[ "${TEAM_ID:-}" =~ ^[A-Z0-9]{10}$ ]] || { fail "team-id '${TEAM_ID:-}' is not an Apple team"; return 1; }
  [[ "${BUCKET:-}" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || { fail "s3-bucket '${BUCKET:-}' is not a bucket name"; return 1; }
  [[ "${PREFIX:-}" =~ ^[A-Za-z0-9._/-]+$ ]] || { fail "s3-prefix '${PREFIX:-}' is not supported"; return 1; }
  [[ "${TIMEOUT_MINUTES:-}" =~ ^[1-9][0-9]*$ ]] || { fail "timeout-minutes must be a positive integer, got '${TIMEOUT_MINUTES:-}'"; return 1; }
  [[ "${TAG:-}" =~ ^[0-9]+(\.[0-9]+){1,3}$ ]] || { fail "'${TAG:-}' is not a version tag"; return 1; }
  [[ "${GITHUB_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || { fail "the commit is unknown"; return 1; }
}

function main()
{
  set -euo pipefail

  validate_inputs || exit 1
  WORK=$(mktemp -d)
  trap 'rm -rf "${WORK}"' EXIT
  wait_for_artifact || exit 1
  download || exit 1
  extract_app || exit 1
  verify_app || exit 1
  echo "Verified ${APP##*/} build ${BUILD}"
  upload || exit 1
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main
fi
