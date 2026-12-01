#!/usr/bin/env bats

setup() {
  export ASC_KEY_ID=KEY123 ASC_ISSUER_ID=issuer-1 TEAM_ID=ABCDE12345 WORKFLOW_NAME=Deploy BUCKET=releases PREFIX=in-app TIMEOUT_MINUTES=1 TAG=3.13
  export GITHUB_REPOSITORY=acme/in-app GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 POLL_INTERVAL=0
  BIN="${BATS_TEST_TMPDIR}/bin"
  API="${BATS_TEST_TMPDIR}/api"
  CALLS="${BATS_TEST_TMPDIR}/calls"
  mkdir -p "${BIN}" "${API}"
  : >"${CALLS}"
  openssl ecparam -name prime256v1 -genkey -noout -out "${BATS_TEST_TMPDIR}/ec.pem"
  openssl ec -in "${BATS_TEST_TMPDIR}/ec.pem" -pubout -out "${BATS_TEST_TMPDIR}/public.pem" 2>/dev/null
  ASC_PRIVATE_KEY="$(openssl pkcs8 -topk8 -nocrypt -in "${BATS_TEST_TMPDIR}/ec.pem")"
  export API CALLS ASC_PRIVATE_KEY

  cat >"${API}/products" <<'J'
{"data":[{"id":"other","relationships":{"primaryRepositories":{"data":[{"id":"r2"}]}}},{"id":"p1","relationships":{"primaryRepositories":{"data":[{"id":"r1"}]}}}],
 "included":[{"type":"scmRepositories","id":"r1","attributes":{"ownerName":"Acme","repositoryName":"in-app"}},{"type":"scmRepositories","id":"r2","attributes":{"ownerName":"acme","repositoryName":"in-other"}}]}
J
  runs SUCCEEDED
  echo '{"data":[{"id":"a1"},{"id":"a2"}]}' >"${API}/actions"
  echo '{"data":[{"attributes":{"fileType":"LOG_BUNDLE","downloadUrl":"https://cdn.example/log"}}]}' >"${API}/artifacts-a1"
  echo '{"data":[{"attributes":{"fileType":"STAPLED_NOTARIZED_ARCHIVE","downloadUrl":"https://cdn.example/app.zip"}}]}' >"${API}/artifacts-a2"

  cat >"${BIN}/curl" <<'C'
#!/usr/bin/env bash
out="" header=""
while [ $# -gt 1 ]; do
  case "$1" in
    --output) out="$2"; shift ;;
    --header) header="$(cat "${2#@}")"; shift ;;
  esac
  shift
done
printf 'curl %s\n' "$1" >>"${CALLS}"
[ -z "${header}" ] || printf '%s\n' "${header}" >>"${CALLS}.headers"
case "$1" in
  */v1/ciProducts\?*) cat "${API}/products" ;;
  */buildRuns\?*page=2*) cat "${API}/runs-2" ;;
  */buildRuns\?*) if [ -s "${API}/runs-next" ] && [ -e "${API}/polled" ]; then cat "${API}/runs-next"; else touch "${API}/polled"; cat "${API}/runs"; fi ;;
  */actions\?*) cat "${API}/actions" ;;
  */ciBuildActions/*) id="${1#*/ciBuildActions/}"; cat "${API}/artifacts-${id%%/*}" ;;
  https://cdn.example/*) echo archive >"${out}" ;;
  *) exit 22 ;;
esac
C
  cat >"${BIN}/ditto" <<'C'
#!/usr/bin/env bash
if [ "$1" = "-x" ]; then
  for app in ${STUB_APPS-Predictor.app}; do mkdir -p "$4/Products/Applications/${app}/Contents/Helper.app"; done
  mkdir -p "$4"
else
  echo zipped >"${@: -1}"
fi
C
  cat >"${BIN}/codesign" <<'C'
#!/usr/bin/env bash
if [ "$1" = "--verify" ]; then exit "${STUB_CODESIGN:-0}"; fi
printf 'Identifier=com.acme.app\n%s\nTeamIdentifier=%s\n' "${STUB_AUTHORITY:-Authority=Developer ID Application: Acme (ABCDE12345)}" "${STUB_TEAM:-ABCDE12345}" >&2
C
  printf '#!/usr/bin/env bash\nexit "${STUB_STAPLER:-0}"\n' >"${BIN}/xcrun"
  printf '#!/usr/bin/env bash\necho "source=${STUB_SOURCE:-Notarized Developer ID}" >&2\nexit "${STUB_SPCTL:-0}"\n' >"${BIN}/spctl"
  printf '#!/usr/bin/env bash\necho "${STUB_BUILD:-413}"\n' >"${BIN}/plutil"
  cat >"${BIN}/aws" <<'C'
#!/usr/bin/env bash
printf 'aws %s\n' "$*" >>"${CALLS}"
case "$2" in
  put-object) exit "${STUB_PUT:-0}" ;;
  head-object) [ -n "${STUB_EXISTING:-}" ] || exit 254; if [ "${STUB_EXISTING}" = same ]; then grep -- "put-object.*--key $(sed -n 's/.*--key \([^ ]*\).*/\1/p' <<<"$*") " "${CALLS}" | tail -n 1 | sed 's/.*--checksum-sha256 \([^ ]*\) .*/\1/'; else echo "${STUB_EXISTING}"; fi ;;
esac
C
  chmod +x "${BIN}"/*
}

runs() {
  cat >"${API}/${2:-runs}" <<J
{"data":[
 {"id":"b1","attributes":{"number":${3:-413},"executionProgress":"${4:-COMPLETE}","completionStatus":"$1","sourceCommit":{"commitSha":"${GITHUB_SHA}"}},"relationships":{"workflow":{"data":{"id":"w1"}},"sourceBranchOrTag":{"data":{"id":"t1"}}}},
 {"id":"unit","attributes":{"number":999,"executionProgress":"COMPLETE","completionStatus":"SUCCEEDED","sourceCommit":{"commitSha":"${GITHUB_SHA}"}},"relationships":{"workflow":{"data":{"id":"w2"}},"sourceBranchOrTag":{"data":{"id":"t1"}}}},
 {"id":"branch","attributes":{"number":998,"executionProgress":"COMPLETE","completionStatus":"SUCCEEDED","sourceCommit":{"commitSha":"${GITHUB_SHA}"}},"relationships":{"workflow":{"data":{"id":"w1"}},"sourceBranchOrTag":{"data":{"id":"t2"}}}},
 {"id":"moved","attributes":{"number":997,"executionProgress":"COMPLETE","completionStatus":"SUCCEEDED","sourceCommit":{"commitSha":"ffff"}},"relationships":{"workflow":{"data":{"id":"w1"}},"sourceBranchOrTag":{"data":{"id":"t1"}}}}],
 "included":[{"type":"ciWorkflows","id":"w1","attributes":{"name":"Deploy"}},{"type":"ciWorkflows","id":"w2","attributes":{"name":"UnitTest"}},
 {"type":"scmGitReferences","id":"t1","attributes":{"kind":"TAG","name":"3.13"}},{"type":"scmGitReferences","id":"t2","attributes":{"kind":"BRANCH","name":"3.13"}}]}
J
}

run_publish() {
  run env PATH="${BIN}:${PATH}" bash "${BATS_TEST_DIRNAME}/../publish/publish.sh"
}

refuses() {
  [ "$status" -eq 1 ]
  [[ "$output" == *"$1"* ]]
  ! grep -q '^aws ' "${CALLS}"
}

@test "publishes the application and its checksum" {
  run_publish
  [ "$status" -eq 0 ]
  [ "$(grep -c 'put-object --bucket releases --key in-app/3.13/Predictor.app.zip --body .* --checksum-sha256 .* --if-none-match \*' "${CALLS}")" -eq 1 ]
  [ "$(grep -c 'put-object --bucket releases --key in-app/3.13/Predictor.app.zip.sha256 ' "${CALLS}")" -eq 1 ]
  grep -q '/v1/ciProducts/p1/buildRuns' "${CALLS}"
  grep -q '/v1/ciBuildRuns/b1/actions' "${CALLS}"
}

@test "never prints or passes the key and the token as arguments" {
  run_publish
  [ "$status" -eq 0 ]
  [[ "$output" != *"PRIVATE KEY"* ]]
  [[ "$output" != *"Bearer"* ]]
  ! grep -q 'Bearer' "${CALLS}"
}

@test "signs a token App Store Connect can verify" {
  run_publish
  token="$(sed -n '1s/^Authorization: Bearer //p' "${CALLS}.headers")"
  IFS=. read -r header payload signature <<<"${token}"
  decode() { local v; v="$(tr -- '-_' '+/' <<<"$1")"; while [ $(( ${#v} % 4 )) -ne 0 ]; do v="${v}="; done; openssl base64 -d -A <<<"${v}"; }
  [ "$(decode "${header}")" = '{"alg":"ES256","kid":"KEY123","typ":"JWT"}' ]
  [ "$(decode "${payload}" | jq -r '[.iss, .aud, (.exp - .iat)] | join(" ")')" = "issuer-1 appstoreconnect-v1 900" ]
  raw="$(decode "${signature}" | xxd -p | tr -d '\n')"
  [ "${#raw}" -eq 128 ]
  printf 'asn1=SEQUENCE:s\n[s]\nr=INTEGER:0x%s\ns=INTEGER:0x%s\n' "${raw:0:64}" "${raw:64}" >"${BATS_TEST_TMPDIR}/asn1.cnf"
  openssl asn1parse -genconf "${BATS_TEST_TMPDIR}/asn1.cnf" -noout -out "${BATS_TEST_TMPDIR}/signature.der"
  printf '%s.%s' "${header}" "${payload}" | openssl dgst -sha256 -verify "${BATS_TEST_TMPDIR}/public.pem" -signature "${BATS_TEST_TMPDIR}/signature.der"
}

@test "pads the short integers of a signature" {
  printf 'asn1=SEQUENCE:s\n[s]\nr=INTEGER:0x01\ns=INTEGER:0xff\n' >"${BATS_TEST_TMPDIR}/asn1.cnf"
  openssl asn1parse -genconf "${BATS_TEST_TMPDIR}/asn1.cnf" -noout -out "${BATS_TEST_TMPDIR}/signature.der"
  source "${BATS_TEST_DIRNAME}/../publish/publish.sh"
  [ "$(der_to_raw <"${BATS_TEST_TMPDIR}/signature.der" | xxd -p | tr -d '\n')" = "$(printf '%064x%064x' 1 255)" ]
}

@test "refuses a key that cannot sign" {
  export ASC_PRIVATE_KEY="not a key"
  run_publish
  refuses "asc-private-key cannot sign"
}

@test "waits for the build to end" {
  runs NONE runs 413 RUNNING
  runs SUCCEEDED runs-next
  run_publish
  [ "$status" -eq 0 ]
  [[ "$output" == *"Waiting: Deploy build 413 is RUNNING"* ]]
}

@test "looks for the build on the next page" {
  jq '.data |= [.[1]] | .links.next = "https://api.appstoreconnect.apple.com/v1/ciProducts/p1/buildRuns?page=2"' "${API}/runs" >"${API}/first"
  mv "${API}/runs" "${API}/runs-2"
  mv "${API}/first" "${API}/runs"
  run_publish
  [ "$status" -eq 0 ]
}

@test "never sends the token to another host" {
  jq '.data = [] | .links.next = "https://api.appstoreconnect.apple.com.evil.example/v1"' "${API}/runs" >"${API}/first"
  mv "${API}/first" "${API}/runs"
  run_publish
  refuses "unexpected App Store Connect URL"
  ! grep -q evil "${CALLS}"
}

@test "fails at once when the build failed" {
  runs FAILED
  run_publish
  refuses "Deploy build 413 ended with FAILED"
}

@test "gives up after the timeout" {
  jq '.data = []' "${API}/runs" >"${API}/first"
  mv "${API}/first" "${API}/runs"
  run bash -c "source '${BATS_TEST_DIRNAME}/../publish/publish.sh'; set -uo pipefail; PATH='${BIN}:${PATH}'; WORK='${BATS_TEST_TMPDIR}'; TIMEOUT_MINUTES=0; wait_for_artifact"
  refuses "no Deploy build for tag 3.13 after 0 minutes"
}

@test "refuses a product it cannot identify" {
  export GITHUB_REPOSITORY=acme/unknown
  run_publish
  refuses "no Xcode Cloud product builds acme/unknown"
}

@test "refuses several notarized archives" {
  cp "${API}/artifacts-a2" "${API}/artifacts-a1"
  run_publish
  refuses "several STAPLED_NOTARIZED_ARCHIVE artifacts"
}

@test "refuses an artifact that is not https" {
  sed -i.bak 's#https://cdn#http://cdn#' "${API}/artifacts-a2"
  run_publish
  refuses "no https download URL"
}

@test "fails when App Store Connect rejects the request" {
  rm "${API}/products"
  run_publish
  [ "$status" -eq 1 ]
  ! grep -q '^aws ' "${CALLS}"
}

@test "refuses an archive without exactly one application" {
  STUB_APPS="" run_publish
  refuses "no application"
  STUB_APPS="A.app B.app" run_publish
  refuses "several applications"
}

@test "refuses an application that fails verification" {
  STUB_CODESIGN=1 run_publish
  refuses "code signature is invalid"
  STUB_TEAM=OTHERTEAM1 run_publish
  refuses "not signed by team ABCDE12345"
  STUB_AUTHORITY="Authority=Apple Development: Acme" run_publish
  refuses "not signed with Developer ID"
  STUB_STAPLER=65 run_publish
  refuses "no notarization ticket"
  STUB_SPCTL=3 run_publish
  refuses "Gatekeeper rejects"
  STUB_SOURCE="Developer ID" run_publish
  refuses "does not see a notarized application"
  STUB_BUILD=412 run_publish
  refuses "build 412, expected 413"
}

@test "accepts a version that is already published with the same content" {
  STUB_PUT=254 STUB_EXISTING=same run_publish
  [ "$status" -eq 0 ]
  [[ "$output" == *"Predictor.app.zip.sha256 is already uploaded"* ]]
}

@test "never overwrites a published version" {
  STUB_PUT=254 STUB_EXISTING=other run_publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"already exists with other content"* ]]
}

@test "fails when the upload is refused" {
  STUB_PUT=254 run_publish
  [ "$status" -eq 1 ]
  [[ "$output" == *"cannot upload s3://releases/in-app/3.13/Predictor.app.zip"* ]]
}

@test "refuses invalid inputs before any call" {
  while read -r name value message; do
    run env "${name}=${value}" PATH="${BIN}:${PATH}" bash "${BATS_TEST_DIRNAME}/../publish/publish.sh"
    refuses "${message}"
    [ ! -s "${CALLS}" ]
  done <<'T'
TEAM_ID short team-id
BUCKET Bad_Bucket s3-bucket
PREFIX a$b s3-prefix
TIMEOUT_MINUTES 0 timeout-minutes
TAG v3.13 version tag
GITHUB_SHA abc commit is unknown
T
}
