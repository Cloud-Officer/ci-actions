#!/usr/bin/env bash
# Usage: pr-body.sh <body-file> <template-file> <changed-files-file>
set -euo pipefail

LABEL_RE='^[[:space:]]*([-*+][[:space:]]+)?(\*\*|__)?([A-Za-z][A-Za-z0-9 /()&,.'"'"'-]{0,120}[A-Za-z0-9)])(\*\*|__)?:(\*\*|__)?[[:space:]]*(.*)$'
CHECKBOX_RE='^[[:space:]]*[-*+][[:space:]]+\[[ xX]\]'
CHECKED_RE='^[[:space:]]*[-*+][[:space:]]+\[[xX]\]'
PLACEHOLDER_RE='\[[^][]{2,}\]|<[^<>=/]*[[:space:]][^<>=/]*>'
TICKET_PLACEHOLDER_RE='[A-Z][A-Z0-9]+-XX+'
PATH_RE='^[A-Za-z0-9_.][A-Za-z0-9_./-]*\.[A-Za-z0-9]+$'

ERRORS=0

error() {
  printf '::error title=PR body::%s\n' "$1"
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    printf -- '- %s\n' "$1" >>"${GITHUB_STEP_SUMMARY}"
  fi
  ERRORS=$((ERRORS + 1))
}

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

normalize() {
  printf '%s' "$1" | tr -s '[:space:]' ' ' | sed -e 's/^ //' -e 's/ $//'
}

strip_comments() {
  tr -d '\r' <"$1" | awk '
    {
      line = $0; out = ""
      while (1) {
        if (incomment) {
          i = index(line, "-->")
          if (i == 0) { line = ""; break }
          line = substr(line, i + 3); incomment = 0
        }
        i = index(line, "<!--")
        if (i == 0) { out = out line; break }
        out = out substr(line, 1, i - 1); line = substr(line, i + 4); incomment = 1
      }
      print out
    }'
}

headings() {
  awk '
    /^[ \t]*```/ { fence = !fence; next }
    !fence && /^##?[ \t]+[^#]/ { sub(/^##?[ \t]+/, ""); sub(/[ \t#]+$/, ""); print }
  ' "$1"
}

section() {
  awk -v name="$(lower "$2")" '
    /^[ \t]*```/ { fence = !fence }
    !fence && /^##?[ \t]+[^#]/ {
      h = $0; sub(/^##?[ \t]+/, "", h); sub(/[ \t#]+$/, "", h)
      inside = (tolower(h) == name); next
    }
    inside { print }
  ' "$1"
}

without_code() {
  awk '
    /^[ \t]*```/ { fence = !fence; next }
    !fence { gsub(/`[^`]*`/, ""); print }
  ' <<<"$1"
}

placeholders_in() {
  {
    without_code "$1" | sed -E -e '/^ {0,3}\[[^][]+\]:[[:space:]]*[^[:space:]]+/d' -e 's/\[[^][]*\]\([^)]*\)//g' -e 's/([A-Za-z0-9_])\[[^][]*\]/\1/g' | grep -Eo "${PLACEHOLDER_RE}" || true
    grep -Eo "${TICKET_PLACEHOLDER_RE}" <<<"$1" || true
  } | sort -u | paste -sd ',' -
}

content_lines() {
  grep -Ev '^[[:space:]]*$' <<<"$1" | grep -Ev "${CHECKBOX_RE}" || true
}

alt_labels() {
  local part
  local IFS='|'
  for part in $1; do
    part="$(normalize "${part}")"
    if [[ "${part}" =~ ^([A-Za-z][^:]{0,60}): ]]; then
      lower "${BASH_REMATCH[1]}"
      printf '\n'
    fi
  done
}

nested_lines() {
  awk -v n="$2" '
    NR == n { match($0, /^[ \t]*/); indent = RLENGTH; next }
    NR > n {
      if ($0 ~ /^[ \t]*$/) next
      match($0, /^[ \t]*/)
      if (RLENGTH <= indent) exit
      print
    }
  ' <<<"$1"
}

nested_value() {
  nested_lines "$1" "$2" | sed -E 's/^[[:space:]]*([-*+][[:space:]]+)?//' | grep -Ev '^[[:space:]]*$' || true
}

label_filled() {
  local body_section="$1" label="$2" template_value="$3" line found_label value number=0
  local wanted
  wanted="$(lower "${label}")"$'\n'"$(alt_labels "${template_value}")"
  while IFS= read -r line; do
    number=$((number + 1))
    [[ "${line}" =~ ${CHECKBOX_RE} ]] && continue
    [[ "${line}" =~ ${LABEL_RE} ]] || continue
    found_label="$(lower "${BASH_REMATCH[3]}")"
    value="$(normalize "${BASH_REMATCH[6]%\*\*}")"
    grep -Fxq -- "${found_label}" <<<"${wanted}" || continue
    if [[ -z "${value}" ]]; then
      [[ -n "$(nested_value "${body_section}" "${number}")" ]] && return 0
      continue
    fi
    [[ "${value}" == "$(normalize "${template_value}")" ]] && continue
    return 0
  done <<<"${body_section}"
  return 1
}

check_labels() {
  local name="$1" template_section="$2" body_section="$3" line label value
  while IFS= read -r line; do
    [[ "${line}" =~ ${CHECKBOX_RE} ]] && continue
    [[ "${line}" =~ ${LABEL_RE} ]] || continue
    label="${BASH_REMATCH[3]}"
    value="${BASH_REMATCH[6]%\*\*}"
    if ! label_filled "${body_section}" "${label}" "${value}"; then
      error "'${label}' in section '${name}' is missing or not filled."
    fi
  done <<<"${template_section}"
}

REF_PREFIX_RE='^(\*\*|__)?(#[0-9]+|[A-Z][A-Z0-9]*-[0-9]+)(\*\*|__)?:(\*\*|__)?[[:space:]]*'

check_updated_value() {
  local value="$1" files_file="$2" token
  local -a tokens
  value="$(normalize "$(sed -E -e 's/^[[:space:]]*([-*+][[:space:]]+)?//' -e "s/${REF_PREFIX_RE}//" <<<"${value}")")"
  [[ -z "${value}" || "$(lower "${value}")" == none* ]] && return 0
  read -ra tokens <<<"$(printf '%s' "${value}" | sed 's/[][`,;()]/ /g')"
  for token in "${tokens[@]}"; do
    token="${token%[.:]}"
    [[ "${token}" =~ ${PATH_RE} ]] || continue
    if grep -Fxq -- "${token}" "${files_file}"; then
      continue
    fi
    if [[ "${token}" != */* ]] && grep -Fixq -- "${token}" <<<"$(sed 's#.*/##' "${files_file}")"; then
      continue
    fi
    error "Docs lists '${token}' as updated but this pull request does not change it."
  done
}

check_docs_updated() {
  local body_section="$1" files_file="$2" line nested number=0
  while IFS= read -r line; do
    number=$((number + 1))
    [[ "${line}" =~ ${LABEL_RE} ]] || continue
    [[ "$(lower "${BASH_REMATCH[3]}")" == "updated" ]] || continue
    check_updated_value "${BASH_REMATCH[6]%\*\*}" "${files_file}"
    while IFS= read -r nested; do
      check_updated_value "${nested}" "${files_file}"
    done < <(nested_lines "${body_section}" "${number}")
  done <<<"${body_section}"
}

check_section() {
  local name="$1" body="$2" template="$3" files_file="$4"
  local template_section body_section placeholders

  if ! grep -Fxq -- "$(lower "${name}")" <<<"$(lower "$(headings "${body}")")"; then
    error "Section '${name}' is missing."
    return
  fi

  template_section="$(section "${template}" "${name}")"
  body_section="$(section "${body}" "${name}")"

  if grep -Eq "${CHECKBOX_RE}" <<<"${template_section}"; then
    if ! grep -Eq "${CHECKED_RE}" <<<"${body_section}"; then
      error "Section '${name}' has no box ticked."
    fi
  elif [[ -z "$(content_lines "${body_section}")" ]]; then
    error "Section '${name}' is empty."
    return
  elif [[ -n "$(content_lines "${template_section}")" && "$(normalize "$(content_lines "${body_section}")")" == "$(normalize "$(content_lines "${template_section}")")" ]]; then
    error "Section '${name}' still holds the template text."
    return
  fi

  placeholders="$(placeholders_in "${body_section}")"
  if [[ -n "${placeholders}" ]]; then
    error "Section '${name}' still has placeholders: ${placeholders}"
  fi

  check_labels "${name}" "${template_section}" "${body_section}"

  if [[ "$(lower "${name}")" == "docs" ]]; then
    check_docs_updated "${body_section}" "${files_file}"
  fi
}

main() {
  local body_file="$1" template_file="$2" files_file="$3"
  local work body template name

  work="$(mktemp -d)"
  body="${work}/body.md"
  template="${work}/template.md"
  strip_comments "${body_file}" >"${body}"
  strip_comments "${template_file}" >"${template}"

  if ! grep -Fxq 'design' <<<"$(lower "$(headings "${template}")")"; then
    echo "::notice title=PR body::The PR template has no Design section; nothing to check."
    rm -rf "${work}"
    return 0
  fi

  while IFS= read -r name; do
    check_section "${name}" "${body}" "${template}" "${files_file}"
  done < <(headings "${template}" | awk '!seen[tolower($0)]++')

  rm -rf "${work}"

  if ((ERRORS > 0)); then
    echo "PR body check failed with ${ERRORS} problem(s). Fill every section of the PR template, then edit the pull request description."
    return 1
  fi
  echo "PR body check passed."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  if [[ $# -ne 3 ]]; then
    echo "Usage: $0 <body-file> <template-file> <changed-files-file>" >&2
    exit 2
  fi
  main "$@"
fi
