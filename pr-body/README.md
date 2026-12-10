# GitHub Action: PR body

This action fails a pull request whose description does not fill the repository's PR template. It runs no AI: it compares
the description with the template, section by section.

The template is read from the pull request's base commit, so a pull request cannot weaken the check by editing the
template it is checked against. A repository with no PR template, or with a template that has no `Design` section, passes
with a notice, so the action can be added before the new templates are rolled out.

## Checks

The check fails, with one error per problem, when the description:

* is missing a section (`#` or `##` heading) of the template
* leaves a section empty, or holding only the template's own text or HTML comment
* leaves a placeholder in a section: `[text]` that is not a checkbox or a link, `<text with spaces>`, or a ticket key such
  as `IN-XXXX`
* has no box ticked in a section whose template holds checkboxes (`Types of changes`)
* misses or leaves unfilled a labelled line of the template (`**Decided by:**`, every `Impact` line, `Planned`, `Done`,
  `Updated`), where unfilled means empty or identical to the template; a label whose value is a list indented under it
  (one sub-bullet per issue in a combined pull request, for example) is filled
* lists under `Docs` `Updated`, on the line or in a sub-bullet, a file that the pull request does not change (a value
  starting with `none`, after an optional `#123:` prefix, is not checked)

Code spans and fenced code blocks are ignored, so `Map<String, Int>` or a `## heading` inside code is not flagged. Brackets
right after a word, such as `document[state]`, are an index, not a placeholder. A link reference definition on its own line
(`[IN-1234]: https://...`, as the Jira GitHub app appends) is not a placeholder either.

## Inputs

```yml
inputs:
  github-token:
    description: 'github token with read access to the repository contents and pull requests'
    required: false
    default: ${{ github.token }}
```

## Example usage

Run it on `edited` as well, so fixing the description reruns the check without a new commit.

```yml
name: Build
'on':
  pull_request:
    types:
      - opened
      - edited
      - reopened
      - synchronize
jobs:
  pr_body:
    name: PR Body
    runs-on: ubuntu-latest
    steps:
      - name: PR body
        uses: cloud-officer/ci-actions/pr-body@v3
```

## Tests

`pr-body/tests/pr-body.bats` drives `pr-body.sh` with a filled description, the template pasted unchanged and one
problem at a time. Run it with `cd pr-body && bats tests/`.
