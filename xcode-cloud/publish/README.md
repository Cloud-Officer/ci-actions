# GitHub Action: Xcode Cloud publish

This action publishes the notarized macOS application Xcode Cloud built for a version tag. It waits for the Xcode Cloud
build of the tag, downloads its stapled notarized archive from App Store Connect, verifies the application and uploads
`<application>.app.zip` and its SHA-256 to `s3://<s3-bucket>/<s3-prefix>/<tag>/`. Use it on a macOS runner, in a
workflow triggered by a tag push; on any ref that is not a version tag (`3.13`, `3.13.1`) it does nothing.

## Inputs

```yml
inputs:
  asc-key-id:
    description: 'App Store Connect API key id; the key must be able to read Xcode Cloud builds'
    required: true
  asc-issuer-id:
    description: 'App Store Connect API issuer id'
    required: true
  asc-private-key:
    description: 'App Store Connect API private key (content of the .p8 file)'
    required: true
  team-id:
    description: 'Apple team that must have signed the application'
    required: true
  workflow-name:
    description: 'Xcode Cloud workflow that builds and notarizes the application'
    required: false
    default: 'Deploy'
  aws-access-key-id:
    description: 'aws access key id; leave empty when aws-role-to-assume is set'
    required: false
  aws-secret-access-key:
    description: 'aws secret access key; leave empty when aws-role-to-assume is set'
    required: false
  aws-region:
    description: 'aws region of the bucket'
    required: true
  aws-role-to-assume:
    description: 'ARN of the IAM role to assume with GitHub OIDC instead of access keys; the job needs permissions: id-token: write'
    required: false
  aws-audience:
    description: 'audience of the GitHub OIDC token'
    required: false
    default: 'sts.amazonaws.com'
  aws-role-session-name:
    description: 'session name recorded in CloudTrail for the assumed role'
    required: false
    default: 'GitHubActions'
  aws-role-duration-seconds:
    description: 'lifetime of the assumed role credentials, in seconds; cover timeout-minutes and the upload'
    required: false
    default: '3600'
  s3-bucket:
    description: 'bucket the application is uploaded to'
    required: true
  s3-prefix:
    description: 'prefix of the version folders'
    required: false
    default: ${{ github.event.repository.name }}
  timeout-minutes:
    description: 'how long to wait for the Xcode Cloud build'
    required: false
    default: '45'
```

## Behaviour

- The Xcode Cloud product is the one whose primary repository is the repository of the workflow. The newest build of
  `workflow-name` for the tag and commit is used; a failed build fails the step at once.
- The application must have a valid signature from `team-id` with a Developer ID certificate, a stapled notarization
  ticket, the approval of Gatekeeper, and the build number of the Xcode Cloud build. Nothing is uploaded otherwise.
- A published version is never overwritten. Publishing the same file again succeeds, other content fails.
- `s3-prefix` defaults to the repository name.

## Authentication

- **App Store Connect:** an API key that can read Xcode Cloud builds.
- **AWS:** set `aws-role-to-assume` (GitHub OIDC, recommended, with `id-token: write` on the job) or the access keys.
  The role needs `s3:PutObject` and `s3:GetObject` on the prefix. Keep `aws-role-duration-seconds` longer than
  `timeout-minutes`.

```yml
  macos_publish:
    runs-on: macos-latest
    if: github.ref_type == 'tag'
    permissions:
      contents: read
      id-token: write
    steps:
      - name: Publish
        uses: cloud-officer/ci-actions/xcode-cloud/publish@v3
        with:
          asc-key-id: "${{secrets.ASC_KEY_ID}}"
          asc-issuer-id: "${{secrets.ASC_ISSUER_ID}}"
          asc-private-key: "${{secrets.ASC_PRIVATE_KEY}}"
          team-id: "${{vars.APPLE_TEAM_ID}}"
          aws-role-to-assume: "${{vars.AWS_ROLE_TO_ASSUME}}"
          aws-region: "${{secrets.AWS_DEFAULT_REGION}}"
          s3-bucket: "${{vars.XCODE_CLOUD_BUCKET}}"
```
