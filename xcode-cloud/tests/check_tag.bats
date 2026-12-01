#!/usr/bin/env bats

run_check() {
  export GITHUB_OUTPUT="${BATS_TEST_TMPDIR}/output"
  : >"${GITHUB_OUTPUT}"
  run env GITHUB_REF_TYPE="$1" GITHUB_REF_NAME="$2" bash "${BATS_TEST_DIRNAME}/../publish/check_tag.sh"
}

@test "publishes version tags" {
  for tag in 3.13 3.13.1 1.2.3.4; do
    run_check tag "${tag}"
    [ "$status" -eq 0 ]
    [ "$(cat "${GITHUB_OUTPUT}")" = $'publish=true\ntag='"${tag}" ]
  done
}

@test "does nothing for other tags and for branches" {
  for ref in "tag v3.13" "tag 3" "tag 3.13-rc1" "tag latest" "branch 3.13" "branch master"; do
    # shellcheck disable=SC2086
    run_check ${ref}
    [ "$status" -eq 0 ]
    [ "$(cat "${GITHUB_OUTPUT}")" = "publish=false" ]
  done
}
