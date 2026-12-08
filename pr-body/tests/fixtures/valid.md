## Summary

Add a pagination cursor to the patient list endpoint so the iOS app can load more than 100 rows.

Closes #12

## Types of changes

- [ ] Bugfix (fixes an issue)
- [x] New feature (adds functionality)
- [ ] Other (please describe):

## Design

- **Chosen:** Opaque cursor encoding the last id, returned as `next_cursor`.
- **Why:** Stable under inserts and matches the web client.
- **Considered:** Offset pagination (simple, but skips rows on insert).
- **Decided by:** Jane Doe
- **AI calls:** Cursor is base64 of the id; page size stays 100. Generic `Map<String, [Int]>` kept.

## Impact

- **Interfaces / API / message format:** adds `cursor` query parameter and `next_cursor` field
- **Database / migration:** none
- **SOUP (dependencies):** none
- **Risk controls / effectiveness, risk or safety of the medical device:** none
- **PII / ePHI / privacy (CCPA/GDPR/HIPAA/PIPEDA) / security / CIS benchmarks:** none

## Tests

- **Planned:** request spec for first, middle and last page
- **Done:** request spec for first, middle and last page

## Docs

- **Planned:** docs/api.md, README.md
- **Updated:** `docs/api.md`, README.md

## Differences from plan

none

## Jira Tickets

- [IN-1234](https://innodemneurosciences.atlassian.net/browse/IN-1234)
