#!/usr/bin/env bats

setup() {
  export TEST_DIR="$(mktemp -d)"
  FIXTURES="${BATS_TEST_DIRNAME}/fixtures"
  SCRIPT="${BATS_TEST_DIRNAME}/../pr-body.sh"
  cp "${FIXTURES}/valid.md" "${TEST_DIR}/body.md"
  cp "${FIXTURES}/files.txt" "${TEST_DIR}/files.txt"
  unset GITHUB_STEP_SUMMARY
}

teardown() {
  rm -rf "${TEST_DIR}"
}

run_check() {
  run "${SCRIPT}" "${TEST_DIR}/body.md" "${1:-${FIXTURES}/template.md}" "${TEST_DIR}/files.txt"
}

edit_body() {
  local tmp="${TEST_DIR}/edit.tmp"
  sed "$1" "${TEST_DIR}/body.md" >"${tmp}"
  mv "${tmp}" "${TEST_DIR}/body.md"
}

@test "a fully filled body passes" {
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" == *"PR body check passed."* ]]
}

@test "a body with Windows line endings passes" {
  sed 's/$/\r/' "${FIXTURES}/valid.md" >"${TEST_DIR}/body.md"
  run_check
  [ "$status" -eq 0 ]
}

@test "a template without a Design section is not checked" {
  : >"${TEST_DIR}/body.md"
  run_check "${FIXTURES}/old_template.md"
  [ "$status" -eq 0 ]
  [[ "$output" == *"no Design section"* ]]
}

@test "an empty body fails on every section" {
  : >"${TEST_DIR}/body.md"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Section 'Summary' is missing."* ]]
  [[ "$output" == *"Section 'Design' is missing."* ]]
  [[ "$output" == *"Section 'Jira Tickets' is missing."* ]]
}

@test "the template pasted unchanged fails" {
  cp "${FIXTURES}/template.md" "${TEST_DIR}/body.md"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Section 'Summary' still holds the template text."* ]]
  [[ "$output" == *"Section 'Types of changes' has no box ticked."* ]]
  [[ "$output" == *"Section 'Design' still holds the template text."* ]]
  [[ "$output" == *"Section 'Impact' still holds the template text."* ]]
  [[ "$output" == *"Section 'Jira Tickets' still holds the template text."* ]]
}

@test "the Jira placeholder key fails" {
  printf -- '- [IN-XXXX](https://innodemneurosciences.atlassian.net/browse/IN-XXXX)\n' >>"${TEST_DIR}/body.md"
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Section 'Jira Tickets' still has placeholders: IN-XXXX"* ]]
}

@test "a missing section fails" {
  edit_body '/^## Differences from plan/,/^none$/d'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Section 'Differences from plan' is missing."* ]]
}

@test "a section holding only a comment is empty" {
  edit_body 's/^none$/<!-- nothing -->/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Section 'Differences from plan' is empty."* ]]
}

@test "a placeholder left in a section fails" {
  edit_body 's/^- \*\*Why:\*\* .*/- **Why:** [why it wins]/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Section 'Design' still has placeholders: [why it wins]"* ]]
}

@test "angle brackets inside code are not placeholders" {
  run_check
  [ "$status" -eq 0 ]
  [[ "$output" != *"placeholders"* ]]
}

@test "Decided by without a value fails" {
  edit_body 's/^- \*\*Decided by:\*\* .*/- **Decided by:**/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"'Decided by' in section 'Design' is missing or not filled."* ]]
}

@test "an Impact line removed fails" {
  edit_body '/^- \*\*SOUP (dependencies):/d'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"'SOUP (dependencies)' in section 'Impact' is missing or not filled."* ]]
}

@test "an Impact line left as the template text fails" {
  edit_body 's/^- \*\*Database \/ migration:\*\* none$/- **Database \/ migration:** [none or what, including downtime or reprocessing of existing data]/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"'Database / migration' in section 'Impact' is missing or not filled."* ]]
}

@test "the long Impact labels of the template are checked" {
  edit_body '/^- \*\*PII \/ ePHI/d'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"'PII / ePHI / privacy (CCPA/GDPR/HIPAA/PIPEDA) / security / CIS benchmarks' in section 'Impact' is missing or not filled."* ]]
}

@test "a test line that says why nothing was automated is accepted" {
  edit_body 's/^- \*\*Done:\*\* .*/- **Done:** not automated because: config-only change/'
  run_check
  [ "$status" -eq 0 ]
}

@test "markdown links and checkboxes are not placeholders" {
  edit_body 's/^none$/none, see [the ADR](https:\/\/example.com\/adr) and [x] done/'
  run_check
  [ "$status" -eq 0 ]
}

@test "a label whose value is a nested list is filled" {
  edit_body 's/^- \*\*AI calls:\*\* .*/- **AI calls:**\n  - **#12:** cursor is base64 of the id\n  - **#13:** none/'
  run_check
  [ "$status" -eq 0 ]
}

@test "a label followed only by a sibling bullet is not filled" {
  edit_body 's/^- \*\*Decided by:\*\* .*/- **Decided by:**/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"'Decided by' in section 'Design' is missing or not filled."* ]]
}

@test "an index access is not a placeholder" {
  edit_body 's/^- \*\*Why:\*\* .*/- **Why:** a PATCH with document[state]=approved can no longer skip review/'
  run_check
  [ "$status" -eq 0 ]
}

@test "a link reference definition is not a placeholder" {
  printf '\n[IN-1234]: https://innodemneurosciences.atlassian.net/browse/IN-1234?atlOrigin=abc\n' >>"${TEST_DIR}/body.md"
  run_check
  [ "$status" -eq 0 ]
}

@test "unticked boxes fail" {
  edit_body 's/^- \[x\] New feature/- [ ] New feature/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Section 'Types of changes' has no box ticked."* ]]
}

@test "a doc listed as updated but not changed fails" {
  edit_body 's/^- \*\*Updated:\*\* .*/- **Updated:** docs\/api.md, docs\/architecture.md/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Docs lists 'docs/architecture.md' as updated but this pull request does not change it."* ]]
}

@test "a doc named without its folder matches the changed file" {
  printf 'docs/user-guide.md\n' >>"${TEST_DIR}/files.txt"
  edit_body 's/^- \*\*Updated:\*\* .*/- **Updated:** user-guide.md, readme.md/'
  run_check
  [ "$status" -eq 0 ]
}

@test "none needed is not checked against the diff" {
  edit_body 's/^- \*\*Updated:\*\* .*/- **Updated:** none needed because: README.md does not describe paging/'
  run_check
  [ "$status" -eq 0 ]
}

@test "a nested doc listed as updated but not changed fails" {
  edit_body 's/^- \*\*Updated:\*\* .*/- **Updated:**\n  - **#12:** docs\/api.md\n  - **#13:** docs\/architecture.md/'
  run_check
  [ "$status" -eq 1 ]
  [[ "$output" == *"Docs lists 'docs/architecture.md' as updated but this pull request does not change it."* ]]
}

@test "a nested none needed is not checked against the diff" {
  edit_body 's/^- \*\*Updated:\*\* .*/- **Updated:**\n  - **#12:** docs\/api.md\n  - **#13:** none needed because: README.md does not describe paging/'
  run_check
  [ "$status" -eq 0 ]
}

@test "a heading inside a code block does not split sections" {
  edit_body 's/^none$/none\n```bash\n## Impact\n```/'
  run_check
  [ "$status" -eq 0 ]
}

@test "problems are written to the step summary" {
  export GITHUB_STEP_SUMMARY="${TEST_DIR}/summary.md"
  : >"${TEST_DIR}/body.md"
  run_check
  [ "$status" -eq 1 ]
  grep -q "Section 'Design' is missing." "${GITHUB_STEP_SUMMARY}"
}

@test "wrong argument count is a usage error" {
  run "${SCRIPT}" "${TEST_DIR}/body.md"
  [ "$status" -eq 2 ]
}
