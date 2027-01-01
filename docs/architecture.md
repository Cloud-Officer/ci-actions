# Architecture Design

## Table of Contents

- [Architecture diagram](#architecture-diagram)
- [Software units](#software-units)
- [Software of Unknown Provenance](#software-of-unknown-provenance)
- [Critical algorithms](#critical-algorithms)
- [Risk controls](#risk-controls)

## Architecture diagram

```text
+------------------+     +------------------+     +------------------+
|    variables     |---->|     linters      |---->|      slack       |
|  (prepare vars)  |     | (code analysis)  |     |  (notification)  |
+------------------+     +------------------+     +------------------+
         |                        |
         v                        v
+------------------+     +------------------+     +------------------+
|      setup       |     |       soup       |     |     pr-body      |
| (env setup)      |     | (license check)  |     | (PR description) |
+------------------+     +------------------+     +------------------+
         |
         v
+------------------+     +------------------+     +------------------+
|       aws        |     |   codedeploy     |     |      docker      |
| (AWS commands)   |     | (AWS deployment) |     | (Docker publish) |
+------------------+     +------------------+     +------------------+

+------------------+
|   xcode-cloud    |
| (macOS publish)  |
+------------------+

Maintenance utility (out of band, weekly cron — not part of the build pipeline):

+----------------------------------------------------------------+
|                          bump-actions                          |
| (scan YAML for external action refs, bump to latest upstream)  |
+----------------------------------------------------------------+

Verification harness (runs against this repository's own actions):

+----------------------------------------------------------------+
|                    tests + .github/workflows                   |
| (action.yml contract checks, bats suites, smoke workflow)      |
+----------------------------------------------------------------+

Static resource (consumed by a benchmark, not by any action):

+----------------------------------------------------------------+
|                              cis                               |
| (PolicyBanner.rtf -- CIS login banner)                         |
+----------------------------------------------------------------+
```

### Component Overview

This repository provides a collection of reusable GitHub Actions for continuous
integration workflows. The actions are organized as composite actions (YAML-based)
and JavaScript actions, designed to be referenced from other repositories'
workflows.

### Component Interactions

1. **variables** prepares build variables and detects enabled linters based on
   configuration files present in the target repository
2. **linters** run in parallel after variables, each checking if it should
   execute based on the LINTERS output
3. **setup** configures the build environment with required language runtimes
   and services
4. **aws**, **codedeploy**, **docker** and **xcode-cloud** handle deployment tasks
5. **soup** validates open source licenses, and **pr-body** checks on pull
   request events that the description fills every section of the PR template
6. **slack** sends build status notifications at workflow completion
7. **bump-actions** runs out of band on a weekly cron (not part of the build
   pipeline) to keep external GitHub Action references up to date
8. **tests** and the hand-maintained smoke workflow validate this repository's
   own actions; they are not consumed by downstream repositories

## Software units

### aws

**Purpose:** Execute AWS CLI or shell commands with configured credentials.

**Location:** `aws/action.yml`

**Key Components:**

- Checkout repository with LFS and submodules
- Configure AWS credentials via `aws-actions/configure-aws-credentials`
- Execute arbitrary shell commands with AWS access

**Inputs:**

- `github-token`: GitHub token for checkout
- `ssh-key`: SSH key for private repository access
- `aws-region`: AWS region
- `aws-role-to-assume` (GitHub OIDC, with `aws-audience`, `aws-role-session-name`, `aws-role-duration-seconds`), or
  `aws-access-key-id` and `aws-secret-access-key`: AWS credentials; the first step fails unless one of the two is
  supplied
- `shell-commands`: Commands to execute

### bump-actions

**Purpose:** Keep external GitHub Action references current by scanning
hand-maintained YAML and bumping each `uses: org/repo@ref` to its latest
upstream version. Powers the weekly external-actions bump cron (issue #212).

**Location:** `bump-actions/bump-actions.sh`

**Key Components:**

- `target_files`: list candidate YAML, skipping vendor dirs and
  github-build-generated files
- `extract_refs`: emit unique external refs, excluding `./` local and
  `cloud-officer/*` refs
- `resolve_bump`: resolve the new ref for a current ref (floating major,
  exact semver, or no-op)
- `main`: dry-run report by default; `--apply` rewrites refs in place and
  `--pr-body-file` writes a bump table with upstream release notes

**Invocation:** Run out of band by `.github/workflows/external-actions-bump.yml`
(weekly cron); unit-tested via `bump-actions/tests/bump-actions.bats`. Requires
an authenticated `gh` on PATH and bash 4 or newer: `main` uses `mapfile`, so on
direct execution the script re-execs under the first bash 4+ found in
`/opt/homebrew/bin`, `/usr/local/bin` or `/usr/bin` (and fails loudly if none
exists) rather than silently scanning an empty file list under macOS bash 3.2.
The guard is skipped when the file is sourced, so the bats suite is unaffected.

### cis

**Purpose:** CIS (Center for Internet Security) benchmark compliance resource.

**Location:** `cis/`

**Key Components:**

- `PolicyBanner.rtf`: Login policy banner for CIS benchmark compliance

### codedeploy

**Purpose:** AWS CodeDeploy operations including checkout, S3 copy, and deployment.

**Location:** `codedeploy/`

**Sub-actions:**

- `codedeploy/checkout/action.yml`: Repository checkout with LFS support
- `codedeploy/s3copy/action.yml`: Sync files to/from S3
- `codedeploy/deploy/action.yml`: Create and monitor CodeDeploy deployments
  (polling logic extracted to `codedeploy/deploy/deploy.sh`)
- `codedeploy/asg-rollout/action.yml`: Start the account's `deploy-runner` CodeBuild project (`deploy.rb` with
  automatic rollback) to build the standalone AMIs and roll the auto scaling groups out, and follow it to the end
  (logic in `codedeploy/asg-rollout/rollout.sh`)

**Key Components:**

- AWS credential configuration, from an IAM role assumed through GitHub OIDC (`aws-role-to-assume`) or from an
  access key pair
- S3 sync operations
- Deployment creation with status polling (5-second intervals; monitoring
  window configurable via the `monitor-timeout-minutes` input, default 30)
- ASG rollout: inputs validated against the `deploy-runner` patterns and flag allow-list before any AWS call, a build
  started with only the `DEPLOY_ENVIRONMENT`, `DEPLOY_INSTANCES` and `DEPLOY_FLAGS` overrides, new CloudWatch log lines
  printed on each 15-second poll, and success only on `SUCCEEDED` (monitoring window `monitor-timeout-minutes`,
  default 180)

**Tests:** `codedeploy/tests/deploy.bats` sources `deploy.sh` and exercises
`create_deployment`/`poll_deployment` against a stubbed AWS CLI; `codedeploy/tests/asg-rollout.bats` drives
`rollout.sh` against a fake AWS CLI that plays back build statuses and log pages.

### docker

**Purpose:** Build Docker images and optionally publish them to DockerHub.

**Location:** `docker/action.yml`

**Key Components:**

- Input validation: `push` must be `true` or `false`, `platforms` must be non-empty, and `username`/`password` must be non-empty when `push` is `true`
- Multi-platform builds (linux/amd64, linux/arm64 by default); `docker/setup-qemu-action` registers QEMU binfmt
  handlers before Buildx so emulated platforms build on runners that do not register them (#372)
- Docker Buildx setup with BuildKit and a GitHub Actions cache scoped per `platforms` value
- Registry login, metadata extraction for tags and labels, and build provenance attestation, only when `push` is `true`

**Inputs:**

- `username`, `password`: DockerHub credentials, required when `push` is `true`
- `push`: `true` (default) publishes the image, `false` only builds it
- `platforms`: target platforms (default `linux/amd64,linux/arm64`)
- `context`, `file`: build context (default `.`) and Dockerfile path (default `./Dockerfile`)
- `github-token`: GitHub token
- `ssh-key`: SSH key passed to checkout for private submodule access

**Tests:** the `docker-smoke` job in `.github/workflows/smoke.yml` builds `tests/docker/Dockerfile` with `push: 'false'`, builds `tests/docker-env-shebang/Dockerfile` for an emulated `linux/arm64` (with and without cache) as the #372 regression, and asserts that an invalid `push` value and a publish without credentials both fail.

### linters

**Purpose:** Collection of code quality and security linters.

**Location:** `linters/`

**Available Linters:**

| Linter | Language/Purpose | Detection File |
| :--- | :--- | :--- |
| actionlint | GitHub Actions workflows | `.github/workflows/` |
| bandit | Python security | `.bandit` |
| brakeman | Ruby on Rails security | `config/brakeman.yml` |
| cfnlint | AWS CloudFormation | `.cfnlintrc` |
| eslint | JavaScript/TypeScript | `.eslintrc.json` |
| flake8 | Python style | `.flake8` |
| golangci | Go | `.golangci.yml` |
| hadolint | Dockerfile | `.hadolint.yaml` |
| ktlint | Kotlin | `.editorconfig` |
| markdownlint | Markdown | `.markdownlint-cli2.yaml` or `.markdownlint.yml` |
| phpcs | PHP coding standards | `.php-cs-fixer.php` or `.php-cs-fixer.dist.php` |
| phpstan | PHP static analysis | `phpstan.neon`, `phpstan.neon.dist` or `phpstan.dist.neon` |
| pmd | Java/multi-language | `.pmd.xml` |
| protolint | Protocol Buffers | `.protolint.yaml` |
| rubocop | Ruby | `.rubocop.yml` |
| semgrep | Security scanning | `.semgrepignore` |
| shellcheck | Shell scripts | `.shellcheckrc` |
| swiftlint | Swift | `.swiftlint.yml` |
| trivy | Container & IaC vulnerability scanning | IaC or package manager files |
| yamllint | YAML | `.yamllint.yml` |

**Pattern:** Each linter action checks if it should run based on the `LINTERS`
input variable, which is populated by the variables action.

**Split tokens:** the 13 linter actions that report through reviewdog
(actionlint, eslint, flake8, golangci, hadolint, ktlint, markdownlint, pmd,
protolint, rubocop, shellcheck, swiftlint, yamllint) take a `reviewdog-token`
input separate from `github-token`, both defaulting to `${{ github.token }}`.
`github-token` is the checkout and toolchain token: it authenticates
`actions/checkout` (including private submodules), `actions/setup-*` downloads
and the package installs. `reviewdog-token` is handed to the third-party
reviewdog action and needs only `pull-requests: write` on the repository being
linted. Keeping them apart means a consumer that has to widen `github-token` —
a broader-scoped token for a private submodule, say — never hands that token to
third-party code. The org-wide `GH_PAT` that used to fill that role is retired:
github-build rewrites `${{ secrets.GH_PAT }}` to `${{ github.token }}`, so the
generated workflows now pass the run's own ephemeral token to both inputs. Some
`reviewdog-token` input descriptions in the linter `action.yml` files still
phrase the rationale in terms of that PAT. The remaining seven linters (bandit,
brakeman, cfnlint, phpcs, phpstan, semgrep, trivy) do not use reviewdog and take
no such input.

**Shared Trivy suppression policy:** two root-level files split the suppression
surface, and neither may take the other's content.

- `.trivyignore` holds repo-wide check IDs — CVE, secret and misconfiguration
  IDs are all accepted — that are wrong or unfixable for *every* repository.
  Each entry carries a comment stating why (for example `AWS-0079`, because
  Trivy cannot resolve an `Fn::If`-guarded `StorageEncrypted`). An ID here
  suppresses its check repo-wide, so repo-specific exclusions do not belong in
  it
- `trivy.yaml` holds `scan.skip-dirs`. The block between the
  `ghb:excluded-dirs:start` / `ghb:excluded-dirs:end` sentinels is generated by
  github-build from `config/languages.yaml` and must not be hand-edited;
  project-specific directories go outside the sentinels so they survive a
  rebuild. Vulnerability IDs never go here

**Shared helpers (`linters/_lib/`):**

- `check_enabled.sh`: invoked by every linter action via
  `${GITHUB_ACTION_PATH}/../_lib/check_enabled.sh <NAME>` to gate execution on
  whether `<NAME>` appears (as a whole word) in the `LINTERS` list
- `lock_files.sh`: single source of truth for the package-manager lock/manifest
  files (`TRIVY_LOCK_FILES`) that mark a project for a Trivy vulnerability scan.
  Sourced by both `variables/variables.sh` (`detect_trivy`) and
  `detect_trivy_scanners.sh` so the list never drifts;
  `tests/lock_file_contract.py` asserts neither consumer re-introduces a
  hardcoded copy
- `detect_trivy_scanners.sh`: invoked by `linters/trivy/action.yml` to pick
  Trivy's scanners and write `scanners=<list>` to `GITHUB_OUTPUT`. `secret` is
  always on; `misconfig` is added when `LINTERS` holds `CFNLINT` or `HADOLINT`
  or a `*.tf`/`Dockerfile*` exists anywhere in the tree, and `vuln` when a
  `TRIVY_LOCK_FILES` entry does. Both walks cover the whole tree and prune
  submodules, matching `detect_trivy` in `variables.sh`, so IaC nested deeper
  than three directories is not skipped. Unit-tested by
  `linters/tests/detect_trivy_scanners.bats`
- `submodule_paths.sh`: the only `.gitmodules` parser. Sourced by
  `clean_workspace.sh`, `detect_trivy_scanners.sh` and `variables/variables.sh`
  (`detect_trivy`); its `submodule_paths` function prints each declared path
  via `git config --file .gitmodules -z --get-regexp '^submodule\..*\.path$'`,
  so entries match on the real key whatever their spacing, a `path =` string
  inside a url or submodule name is never mistaken for one, and names or paths
  containing spaces come through intact. Unit-tested by
  `linters/tests/submodule_paths.bats`; `tests/submodule_paths_contract.py`
  asserts no other script parses `.gitmodules` itself
- `clean_workspace.sh`: workspace cleanup for the two linters that lint the
  whole checkout (markdownlint, yamllint). Deletes the submodule checkouts
  listed in `.gitmodules` plus any extra directory names passed as arguments
  (markdownlint passes `vendor node_modules Libraries`). The `scripts`
  submodule is deliberately kept: github-build symlinks the root linter config
  files to `<scripts>/linters/<config>`, so removing it would leave those
  symlinks dangling and the linter would run unconfigured. Covered by
  `linters/tests/clean_workspace.bats`
- `recv_gpg_key.sh`: fetches a GPG public key with retries and keyserver
  fallback (used by phpcs and pmd before signature verification)
- `detect_php_cs_fixer_source.sh`: invoked by `linters/phpcs/action.yml` to
  write `use-composer=true|false` to `GITHUB_OUTPUT` from the
  `composer-command` input. `none` always selects the signed phar; `auto` (the
  default) selects Composer when `composer.lock` requires
  `friendsofphp/php-cs-fixer` or `php-cs-fixer/shim`, so the project's locked
  php-cs-fixer and custom fixers are used; any other value is run as the
  Composer command. On the Composer path phpcs starts the SSH agent and passes
  `github-token` through `COMPOSER_AUTH` so private dependencies install.
  Unit-tested by `linters/tests/detect_php_cs_fixer_source.bats`
- `require_aws_credentials.sh`: fails the first step of `aws`, `codedeploy/deploy`, `codedeploy/s3copy`,
  `codedeploy/asg-rollout` and `xcode-cloud/publish` unless
  `ROLE_TO_ASSUME` (GitHub OIDC) or both `ACCESS_KEY_ID` and `SECRET_ACCESS_KEY` are non-blank, and whenever only one
  half of the key pair is set, so a missing credential surfaces before any AWS call. Unit-tested by
  `linters/tests/require_aws_credentials.bats`
- `require_inputs.sh`: shared "required inputs are actually present" gate,
  invoked as `bash "${GITHUB_ACTION_PATH}/../linters/_lib/require_inputs.sh"
  "name=${VALUE}" …` with the values passed through `env:`. GitHub Actions does
  not enforce `required: true` for composite or local actions — an unset or
  misspelled `${{ secrets.X }}` interpolates to an empty string — so an action
  that hands that value to a nested interpreter runs nothing and still exits 0.
  The gate treats whitespace-only as empty, names every empty input at once and
  fails the step (CFG-002). Despite living under `linters/_lib/`, it is consumed
  by the deployment actions, all of which except `docker` also check `aws-region`:
  `aws` (`shell-commands`), `codedeploy/deploy`
  (`application-name`, `deployment-group-name`, `s3-bucket`, `s3-key`),
  `codedeploy/asg-rollout` (`environment`, `instances`),
  `codedeploy/s3copy` (`source`, `target`),
  `xcode-cloud/publish` (the App Store Connect key, `team-id`, `s3-bucket`) and `docker` (`platforms`, plus
  `username` and `password` when `push` is `true`). Unit-tested by
  `linters/tests/require_inputs.bats`
- `php_apt_install.sh`: the `php-packages` path of `setup`, `linters/phpstan` and
  `linters/phpcs`, used instead of setup-php. Installs `php<major.minor>-cli`, the
  listed packages and the coverage driver from the Ubuntu archive plus the signed S3
  repository in `php-apt-repository`, read through `apt-transport-s3` with the AWS
  credentials of the job written to a root-only `/etc/apt/s3auth.conf` (removed with
  the source on exit). Rejects package names that are not plain apt names, fails
  clearly without credentials or when the repository cannot be read, refuses a
  `php-cli` that is not an Ubuntu build, applies `php-ini-values` and installs
  Composer with the checksum-verified official installer. Unit-tested by
  `linters/tests/php_apt_install.bats`. When the repository has no `dists/<codename>/InRelease` for the runner,
  it warns and writes `installed=false` to the step output so the action falls back to setup-php.
- `apt_install.sh`: runs `apt-get update` then installs the space-separated
  `APT_PACKAGES` list, failing before the update when the variable is unset and
  doing nothing when dpkg reports every package installed. With `APT_CACHE_DIR`
  (set by `setup`) it uses that directory as apt's archive directory, so verified
  cached `.deb` files are not downloaded again, and installs without
  `apt-get update` first, updating and retrying only if that fails. After such an install it saves the files
  (`.list` entries), `/var/lib/dpkg/info` files, status stanzas and new alternatives of the newly installed packages
  to `installed.tar` and `installed.status` in that directory, together with every file and symlink under
  `APT_SNAPSHOT_SCAN_ROOTS` (default `/etc /usr /var`) that the install created or changed, so files generated by
  maintainer scripts and triggers (TeX formats, for example) are kept too. The scan prunes the dpkg admin dir, apt
  lists and caches, logs, the cache directory itself and the container runtime state in `APT_SNAPSHOT_RUNTIME_DIRS`
  (default `/var/lib/docker /var/lib/containerd`), which service containers write to during the install. No snapshot
  is taken when the install upgraded an installed package, when a new package's maintainer scripts add users or
  manage services, or when the install wrote a file that is not world-readable; when both files are there and dpkg knows none of
  their packages, it extracts the tarball onto `/`, appends the stanzas to the dpkg status file and runs `ldconfig`
  instead of `apt-get`, falling back to the `.deb` install with a warning when that fails. Called by the `Install APT Packages` step of
  `setup` and `linters/phpstan`; unit-tested by `linters/tests/apt_install.bats`
- `apt_cache_key.sh`: writes the apt cache `dir` and a `key` built from a format
  version (`v4`, bumped whenever the snapshot format changes), the runner image (`ImageOS`, `ImageVersion`, `RUNNER_ARCH`) and the sorted package
  list for the `Cache - APT` step of `setup`; unit-tested by
  `linters/tests/apt_cache_key.bats`
- `node_cache_dir.sh`: writes `dir=<npm, Yarn or pnpm cache directory>`, resolved as
  `actions/setup-node` does, for the `Cache - Node` step of `setup` (nothing for a
  Yarn 2+ project that commits `.yarn/cache`); unit-tested by
  `linters/tests/node_cache_dir.bats`
- `prune_empty_cache_dir.sh`: removes `CACHE_DIR` when it holds no files, so a job
  that misses the Node cache and installs nothing does not save an empty archive
  over the key; unit-tested by `linters/tests/prune_empty_cache_dir.bats`
- `python_tool_cache.sh`: writes the tool cache `path` and `key` for the `actions/cache` step that runs before
  `actions/setup-python` in `setup`, so an exact CPython version the runner image does not ship is restored instead
  of downloaded. Writes nothing on non-Linux runners, for version ranges, PyPy or free-threaded builds, or when every
  requested version is already in the tool cache; unit-tested by `linters/tests/python_tool_cache.bats`
- `python_venv_cache_key.sh`: writes the virtualenv `dir` and a `key` built from the runner image, the exact Python
  version and the dependency-file hash, for the venv cache step of `setup` (`python-venv-cache: 'true'`);
  unit-tested by `linters/tests/python_venv_cache_key.bats`
- `python_venv_activate.sh`: creates the virtualenv with the set-up interpreter unless a working one was restored,
  then puts it first on `PATH` with `VIRTUAL_ENV` for the later steps of the job, so a plain `pip3 install` installs
  into it; unit-tested by `linters/tests/python_venv_activate.bats`
- `background_launch.sh`: sourced library (`launch_in_background`, `wait_for_launch`) that runs a command detached
  from the current step, recording its log and exit status under `RUNNER_TEMP`, so a later step can wait for it with
  a timeout and fail with the log when it does not finish; unit-tested by `linters/tests/background_launch.bats`
- `start_mongodb.sh` / `start_rabbitmq.sh`: start the MongoDB (single node or one-member replica set) and RabbitMQ
  containers for `setup`. `launch` runs right after checkout through `background_launch.sh`, so the image pull
  overlaps the toolchain setup; `wait` runs as the last steps of `setup` and blocks until the service is ready.
  Unit-tested by `linters/tests/start_mongodb.bats` and `linters/tests/start_rabbitmq.bats`
- `composer_cache_dir.sh`: writes `dir=<composer cache-files-dir>` to
  `GITHUB_OUTPUT` for the following `actions/cache` step, failing with an error
  when composer is missing, fails or returns nothing. Called by the
  `Cache - Composer Location` step of `setup`, `linters/phpstan` and
  `linters/phpcs` (the latter only on its Composer path); unit-tested by
  `linters/tests/composer_cache_dir.bats`
- `install_swiftlint.sh`: resolves a realm/SwiftLint release (pinned via the
  `swiftlint-version` input, `latest` by default), downloads the matching
  `swiftlint_linux_{amd64,arm64}.zip`, refuses the archive unless its SHA-256
  matches the asset `digest` GitHub records for that release (read from
  `/releases/tags/<version>`; upstream publishes no checksums file for these
  assets), and installs the statically linked binary, so the swiftlint action needs no Swift toolchain and no third-party
  action. Replaced the unmaintained `norio-nomura/action-swiftlint@3.2.1`
  (last released 2020); unit-tested by `linters/tests/install_swiftlint.bats`
- `install_protolint.sh`: resolves a yoheimuta/protolint release (pinned via
  the `protolint-version` input, `latest` by default), downloads
  `protolint_<version>_linux_{amd64,arm64}.tar.gz` and the release
  `checksums.txt`, refuses the archive unless its SHA-256 matches, and installs
  the `protolint` binary to `/opt/protolint`. The protolint action pipes its
  output into reviewdog with `-fail-level=any`, like the other reviewdog
  linters. Replaced the unmaintained `yoheimuta/action-protolint@v1` Docker
  action, which pinned protolint 0.46.3 and never failed the job on findings;
  unit-tested by `linters/tests/install_protolint.bats`

### setup

**Purpose:** Unified setup action for multiple language runtimes and services.

**Location:** `setup/action.yml`

**Supported Languages:**

- Go (with version file detection: `.go-version`)
- Java (with version file detection: `.java-version`)
- Node.js (with version file detection: `.nvmrc`, `.node-version`)
- PHP (with version file detection: `.php-version`)
- Python (with version file detection: `.python-version`)
- Ruby (with version file detection: `.ruby-version`)
- Android SDK
- Xcode (macOS only)

**Supported Services:**

- OpenSearch
- MongoDB
- MySQL/MariaDB
- RabbitMQ
- Redis

**Features:**

- Automatic language version detection from version files
- Caching for Go, Gradle, Maven, Node.js, Composer, PIP, Bundler, Carthage,
  CocoaPods, SPM, Tuist, Android (Maven only when a `pom.xml` exists)
- AWS credential configuration, from an IAM role assumed through GitHub OIDC (`aws-role-to-assume`) or from an
  access key pair
- SSH agent setup
- APT package installation, cached as verified `.deb` files plus an installed-files snapshot
- Python interpreter tool cache for exact versions the runner image does not ship, and an opt-in cached virtualenv
  (`python-venv-cache`)
- MongoDB and RabbitMQ launched in the background right after checkout and awaited at the end of the action
- PHP from the Ubuntu archive and a signed S3 apt repository instead of setup-php when `php-packages` is set

### slack

**Purpose:** Send build status notifications to Slack.

**Location:** `slack/`

**Key Components:**

- `action.yml`: Action definition (`using: node24`, entry point `dist/index.js`)
- `index.js`: Notification logic using Slack webhook (`parseInputs`,
  `validateJobs`, `githubEnv`, `buildVariableFields`,
  `buildHeaderAttachment`, `buildJobAttachments`, `worstColor`,
  `sendWebhook`, `run`, `reportError`)
- `dist/index.js`: Committed `@vercel/ncc` bundle actually executed by the
  runner; the `pretest` script rebuilds it and fails on `git diff` so the
  bundle can never drift from the source
- `index.test.js`: Jest suite with coverage thresholds enforced in
  `package.json` (100% functions, 90% lines/statements, 80% branches)

**Features:**

- Displays build metadata (repository, branch, commit, actor)
- Shows enabled variable flags (DEPLOY_\*, SKIP_\*, UPDATE_\*)
- Color-coded job status (success, failure, cancelled, skipped)

### pr-body

**Purpose:** Fail a pull request whose description does not fill the
repository's PR template, without AI.

**Location:** `pr-body/`

**Key Components:**

- `action.yml`: on `pull_request` and `pull_request_target` events only, reads
  the description from the event payload, the PR template from the base commit
  through the contents API (so the pull request cannot edit the template it is
  checked against) and the changed files through the pulls API. A missing
  template passes with a notice; any API error other than a 404 fails the step
- `pr-body.sh`: compares the description with the template section by section
  after removing HTML comments and carriage returns. It reports a missing or
  empty section, a section that still holds the template text, a leftover
  placeholder (`[text]` that is not a checkbox or a link, `<text with spaces>`,
  `XXX-XXXX` ticket keys), a checkbox section with no box ticked, a labelled
  template line (`**Label:** value`) that is missing, empty or unchanged (a
  value given as a list indented under the label counts as filled,
  `nested_value`), and a file listed under `Docs` `Updated`, on the line or in a
  sub-bullet, that the pull request does not change (a value starting with
  `none`, after an optional `#123:` or Jira-key prefix, is skipped,
  `check_updated_value`). Code spans and fenced blocks are ignored, and so are
  brackets right after a word (`document[state]`, an index) and a link
  reference definition on its own line (`[IN-1234]: https://...`,
  `placeholders_in`). A template with no `Design` section
  passes with a notice, so the action can ship before the templates do

**Tests:** `pr-body/tests/pr-body.bats` runs the script against the Innodem
template from Cloud-Officer/aws, a filled description and one problem at a time.

### soup

**Purpose:** Software of Unknown Provenance (SOUP) license validation.

**Location:** `soup/action.yml`

**Key Components:**

- Downloads and runs the Cloud-Officer/soup Ruby tool
- Validates open source licenses against project dependencies
- Generates/checks SOUP list

### variables

**Purpose:** Prepare environment variables for workflow jobs.

**Location:** `variables/`

**Key Components:**

- `action.yml`: Action definition
- `variables.sh`: Shell script for variable computation

**Outputs:**

- `BUILD_NAME`, `BUILD_VERSION`: Computed build identifiers
- `COMMIT_MESSAGE`: First line of commit message
- `MODIFIED_GITHUB_RUN_NUMBER`: Run number + 15000 offset
- `DEPLOY_ON_BETA`, `DEPLOY_ON_RC`, `DEPLOY_ON_PROD`: Deployment flags
- `DEPLOY_MACOS`, `DEPLOY_TVOS`: Platform flags
- `DEPLOY_OPTIONS`: Custom deployment options
- `SKIP_LICENSES`, `SKIP_LINTERS`, `SKIP_TESTS`: Skip flags
- `UPDATE_PACKAGES`: Package update flag
- `LINTERS`: Space-separated list of enabled linters

**Commit Message Triggers:**

- `#beta-deploy`: Enable beta deployment
- `#rc-deploy`: Enable RC deployment
- `#prod-deploy`: Enable production deployment (tags only)
- `#macos`, `#tvos`: Enable platform builds
- `#skip-all`: Skip licenses, linters, and tests
- `#skip-licenses`, `#skip-linters`, `#skip-tests`: Individual skip flags
- `#update-packages`: Update packages
- `#deploy-options=<value>`: Custom deployment options

The keywords are spelled once, in the `TRIGGER_FLAGS` array (`OUTPUT_VARIABLE=keyword`) at the top of
`variables.sh`. The named predicates (`on_beta`, `skip_tests`, ...), the flag loop in `main` and the
`#deploy-options=` value parser all look keywords up with `trigger_keyword`, which fails for an undeclared
flag, and `has_trigger` never matches an empty keyword. `variables.bats` runs the real script with every
declared keyword in the commit message and asserts each output flag, and checks that the control-flag tables
in `README.md` and `variables/README.md` list exactly the declared keywords.

**Tests:** `variables/tests/variables.bats` sources `variables.sh` (guarded by
the `BASH_SOURCE`/`$0` check so `main` does not run) and covers the tag, PR-head
and branch paths plus the `detect_trivy`/`add_linter_if_*` predicates.

### tests

**Purpose:** Repository-level contract checks for actions that cannot be run
end-to-end in CI without secrets or side effects.

**Location:** `tests/`

**Key Components:**

- `_contract_lib.py`: the shared harness every contract script imports —
  `REPO_ROOT`, `read`, `load_yaml`, `action_paths` (sorted `action.yml` paths
  outside `node_modules`), `walk_files` (skipping `.git` and `node_modules`),
  `composite_steps`, and `fail`/`report`, which print violations to stderr and
  the summary to stdout and return the exit code. Each script keeps only its
  domain assertions; `contract_lib_selftest.py` unit-tests the harness itself
- `action_contracts.py`: parses every `action.yml` in the repository (32 as of
  writing) and asserts each is a well-formed composite/JS/Docker action —
  required top-level keys, input mappings with descriptions, a valid
  `runs.using`, and a `shell:` on every `run:` step
- `lock_file_contract.py`: asserts `variables/variables.sh` and
  `linters/_lib/detect_trivy_scanners.sh` both consume `linters/_lib/lock_files.sh` instead
  of re-introducing a hardcoded lock-file list
- `fail_fast_contract.py`: asserts every nested `bash … -c` call site in an
  `action.yml` carries `-e` and `-o pipefail`. A composite step's own shell
  options are not inherited by the inner interpreter, so a bare `bash -c`
  running a user-supplied multi-line command string reports only the last
  command's exit status (BUG-003)
- `linters_readme_template_contract.py`: asserts the "Common Structure"
  template and the `sed` bulk-update recipe in `linters/README.md` still match
  the real linter actions — the shared `check_enabled.sh` gate and the single
  `actions/checkout` version the 20 actions agree on. The version is read from
  the actions, never hardcoded, so a checkout bump keeps the doc honest
- `linters_readme_template_contract_selftest.py`: runs the contract above
  against synthetic repo fixtures, one per way the doc can go stale, so the
  guard cannot rot into a no-op that passes on everything
- `smoke_contract.py`: asserts the `linters-smoke` disabled-path job in
  `smoke.yml` covers every `linters/*/action.yml` and that each step of those
  actions is genuinely inert with `linters: ''` — either gated on
  `steps.check.outputs.continue == 'true'` or falsified by an input the job
  pins (`ssh-key: ''`, phpstan's `apt-packages`/`php-version`). It also
  asserts the `linters-enabled-smoke` job runs on pull requests with
  `pull-requests: write`, names each linter it invokes in `linters`, and
  brackets every invocation with the workspace-sentinel plant and assert steps
- `linter_gate_contract.py`: asserts every step of the 20 linter actions —
  other than the shared `check` step itself — carries
  `steps.check.outputs.continue == 'true'` in its `if:`, so nothing runs when
  the linter is disabled (self-checks its own detector against fixtures first)
- `token_contract.py`: asserts every token-accepting toolchain setup step
  (`actions/setup-go|java|node|python`) passes `token:` from one of the
  action's inputs, that every `pip`/`npm`/`gem`-style install step exports
  `GITHUB_TOKEN`, and that `linters/bandit` mirrors `linters/semgrep` step for
  step -- the two pip-installed Python linters must not drift apart again
- `required_inputs_contract.py`: asserts the actions whose empty inputs would
  fail silently (`aws`, `codedeploy/asg-rollout`, `codedeploy/deploy`, `codedeploy/s3copy`, `docker`, `xcode-cloud/publish`)
  each call the shared `linters/_lib/require_inputs.sh` gate and name every
  such input. Actions that already fail loudly on their own are deliberately
  not listed: `setup` errors on an unusable version, and `slack` validates
  `webhook-url` and the `jobs` payload in `index.js`
- `readme_version_contract.py`: derives the current major from the highest
  `Cloud-Officer/ci-actions/<path>@vN` reference in the root `README.md` and
  asserts every other `README.md` references that same major, so a major roll
  cannot leave per-action usage examples pinned to the previous line. Upgrade
  notes that mention older majors live in `UPGRADING.md`, which it does not scan
- `submodule_paths_contract.py`: asserts `variables/variables.sh`,
  `linters/_lib/detect_trivy_scanners.sh` and `linters/_lib/clean_workspace.sh`
  read submodule paths from `linters/_lib/submodule_paths.sh`, and that no other
  shell script or `action.yml` parses `.gitmodules` with grep/sed/awk or its own
  `git config --file .gitmodules`
- `aws_credentials_contract.py`: asserts `aws`, `codedeploy/asg-rollout`, `codedeploy/deploy`, `codedeploy/s3copy` and `xcode-cloud/publish`
  declare the GitHub OIDC
  inputs, no longer require the access key pair, run `require_aws_credentials.sh` in their first step with the role
  and keys bound from inputs, and pass role, keys and OIDC options to `configure-aws-credentials`; and that `setup`
  configures AWS credentials when only `aws-role-to-assume` is set
- `setup_cache_contract.py`: asserts `setup` runs version-file detection only when `detect-version-files` is `'true'` (the default),
  gates every detected-language step on that language's explicit version inputs, caches pip only through
  `actions/setup-python`, caches Node packages through its own `actions/cache` step (pruned when empty) rather than
  `actions/setup-node`, and installs apt packages through the cache-key helper and `APT_CACHE_DIR`
- `shared_snippets_contract.py`: asserts `setup/action.yml` and
  `linters/phpstan/action.yml` call `linters/_lib/apt_install.sh` and
  `linters/_lib/composer_cache_dir.sh`, and that no shell script or
  `action.yml` other than the helpers re-implements the `${APT_PACKAGES}`
  install or the `composer config cache-files-dir` lookup
- `setup_services_contract.py`: asserts `setup` launches MongoDB and RabbitMQ through `start_mongodb.sh` /
  `start_rabbitmq.sh` in gated `run:` steps right after checkout, passing each service input through `env:`, and
  waits for them in its last steps, without the third-party MongoDB and RabbitMQ Docker actions
- `allowed_actions_contract.py`: asserts every `uses:` in every `action.yml` is allowed in the consumer
  organizations — GitHub-owned (`actions/*`, `github/*`), this repository (local paths, `cloud-officer/*`) or a
  third-party pattern on the most restrictive consumer's allowlist. GitHub resolves every `uses:` of a composite
  action when the job starts, even for skipped steps, so one disallowed action fails every job that uses the action

### xcode-cloud

**Purpose:** Publish what Xcode Cloud builds.

**Location:** `xcode-cloud/`

**Sub-actions:**

- `xcode-cloud/publish/action.yml`: Publish the notarized macOS application of a version tag to S3 (tag check in
  `xcode-cloud/publish/check_tag.sh`, logic in `xcode-cloud/publish/publish.sh`)

**Key Components:**

- App Store Connect client in bash (`curl`, `jq`): a new ES256 token per 30-second poll, signed with `openssl` and
  passed to `curl` through a file descriptor; the product is found from the repository, the build from the workflow
  name, tag and commit
- Verification on macOS (`codesign`, `stapler`, `spctl`, `plutil`): signature, team, Developer ID, ticket, Gatekeeper
  and build number
- Upload of the application and its SHA-256 with `If-None-Match: *`, so a published version is never overwritten

**Tests:** `xcode-cloud/tests/publish.bats` drives `publish.sh` against fake `curl`, `aws` and macOS commands, and
verifies the token signature with a generated key; `xcode-cloud/tests/check_tag.bats` covers the tag check.

### .github/workflows

**Purpose:** CI for this repository itself.

**Location:** `.github/workflows/`

**Key Components:**

- `build.yml`: generated by github-build with `--skip_slack`, so it carries no
  Slack-notification job. It runs the detected linters, the `licenses` job (the
  `soup` action with `--no_prompt --gha`, see
  [Software of Unknown Provenance](#software-of-unknown-provenance)), the Slack
  Jest suite (`js_unit_tests`) and the bats
  suites of the five `.bats`-marked directories — `bump-actions`, `codedeploy`,
  `pr-body`, `variables` and `xcode-cloud` (`shell_script_unit_tests`). On
  `pull_request` events the `pr_body` job runs `cloud-officer/ci-actions/pr-body@v3`
  with `contents: read` and `pull-requests: read`. Edits belong in the generator,
  not this file
- `smoke.yml`: hand-maintained (explicitly not generated) smoke harness that
  runs the `tests/` contract checks, invokes every linter action on its
  disabled path to assert the `check_enabled.sh` gate, runs the local
  actionlint, shellcheck, yamllint and ktlint actions on their enabled path against
  the PR code (`linters-enabled-smoke`, pull requests only), asserting each
  one's gated checkout cleared an untracked sentinel file, runs the
  `linters/tests/` bats suite for `linters/_lib/` (linters/ carries no `.bats`
  marker, so the generated build.yml does not pick it up), runs the
  variables action asserting its outputs are populated, and builds
  `tests/docker/Dockerfile` through the docker action without pushing
  (`docker-smoke`). It also runs the setup action with Node, Python, the
  `.ruby-version` Ruby and Xcode on ubuntu-latest and macos-latest
  (`setup-smoke`), fills and then reuses the Python virtualenv cache across two
  jobs (`python-venv-smoke`, `python-venv-reuse-smoke`), runs the soup action with `--no_prompt --gha`
  (`soup-smoke`), runs the pr-body action against the pull request itself
  (`pr-body-smoke`), and asserts the aws action rejects missing credentials,
  a half key pair and empty `shell-commands` (`aws-smoke`)
- `external-actions-bump.yml`: hand-maintained (explicitly not generated)
  weekly cron (Monday 06:00 UTC) driving `bump-actions.sh`, opening a single
  PR for human review
- `auto-approve.yml`: generated by github-build (`auto_approve_manager.rb`), so
  edits belong in the generator, not this file. On non-draft same-repo pull
  requests it resolves the repo-wide code owners from the catch-all (`*`) line
  of `CODEOWNERS` — matching the PR author against individual handles and
  `org/team` memberships — and approves only when the author is an owner and
  the approving account is not the author itself (self-approval guard). It
  withholds the approval when the head commit subject carries `#skip-all`,
  `#skip-licenses`, `#skip-linters` or `#skip-tests`, since required checks may
  then have been skipped

## Software of Unknown Provenance

See [soup.md](soup.md) for the complete list of third-party dependencies: the Slack
action's npm packages, one Python test fixture and every GitHub Action referenced by
`uses:` in the composite actions and workflows.

`.soup.json` at the repository root is the source of truth; `soup.md` is generated
from it by the `soup` action and must never be hand-edited. Versions and licenses
are read from `slack/package-lock.json` for npm entries, from
`tests/python-venv/requirements.txt` for the Python entry and from the `uses:` refs
and the GitHub API for GitHub Action entries, so they are never duplicated here.

Each entry carries three review fields:

- **Risk Level** (per IEC 62304): Low — cannot lead to harm; Medium — reversible
  harm; High — irreversible harm. The Slack action's runtime dependencies
  (`@actions/core`, `axios`) are Low: they post a build notification to a webhook
  and touch no deployment credential or artifact. A GitHub Action is Medium when
  it receives a deployment credential (SSH key, AWS credentials, registry login)
  or builds, caches or attests a shipped artifact, and Low otherwise (linters,
  toolchain installers, test services)
- **Requirements** — why the dependency is needed, in terms of actual usage (for
  example "HTTP client for Slack webhook API calls"). Transitive packages pulled
  in by a direct dependency are marked `Dependency`
- **Verification Reasoning** — why this package over the alternatives (for
  example "Official GitHub Actions SDK"), not a popularity argument. A
  community-maintained action has no official-maintainer argument, so its entry
  records the control that applies instead: its ref is bumped and reviewed
  through the weekly `external-actions-bump` PR

**Scope:** `.soup.json` holds three entry classes:

- **npm (`JS`)** — the runtime dependency closure of the only npm manifest in the
  repository, `slack/package.json`: the two direct dependencies
  (`@actions/core`, `axios`) plus their transitives. Build-only
  `devDependencies` (`jest`, `@vercel/ncc`) and their transitives are
  deliberately excluded: they are never bundled into `dist/index.js` and never
  execute on a consumer's runner
- **Python** — `six`, the single package in `tests/python-venv/requirements.txt`.
  It is a fixture the smoke workflow installs to prove the cached virtualenv is
  reused, and never runs on a consumer's runner
- **GitHub Actions (`GHA`)** — every `owner/repo` referenced by `uses:` in an
  `action.yml` or `.github/workflows` file, found by soup's `--gha` scan, with
  all of its refs as the version. The external actions run on a consumer's
  runner in the same job as the SSH key, the `github-token` and AWS
  credentials, so they
  carry the same review fields as a library. `cloud-officer/ci-actions` is
  listed for the references the generated workflows make to this repository;
  local `./` references are not recorded

A new `uses:` repository without an entry fails the `licenses` job, because it
runs with `--no_prompt`. A bump that only changes a ref keeps the entry's review
fields; run `soup --gha` locally in the bump PR to refresh the recorded versions.

The list is validated on four axes: accuracy (Requirements match the real call
sites), completeness (every runtime package resolved in
`slack/package-lock.json` and every referenced action repository is present),
staleness (packages dropped from the runtime closure and actions no longer
referenced are removed), and Risk Level appropriateness.

## Critical algorithms

### Build Variable Computation

**Purpose:** Compute build identifiers and detect workflow configuration from
commit messages and repository state.

**Location:** `variables/variables.sh` in environment variable computation block

**Algorithm:**

1. Parse `GITHUB_REF` to determine if building a tag, PR, or branch
2. Compute `BUILD_NAME` with format:
   `{ref}-{short_commit}-{timestamp}-{modified_run_number}` and `BUILD_VERSION`
   with format: `{ref}-{modified_run_number}-{timestamp}`
3. Extract commit message (tag annotation or git log)
4. Parse commit message for the trigger keywords declared in `TRIGGER_FLAGS` (`#beta-deploy`, `#skip-linters`, etc.)
5. Detect enabled linters by checking for configuration files in the repository

**Complexity:** O(n) where n is the number of linter detection rules

### CodeDeploy Status Polling

**Purpose:** Monitor AWS CodeDeploy deployment until completion or timeout.

**Location:** `codedeploy/deploy/deploy.sh` (`create_deployment` and
`poll_deployment` functions, driven by `main`)

**Algorithm:**

1. Validate that `monitor-timeout-minutes` and `POLL_INTERVAL` are positive
   integers (`require_positive_integer`), failing before any deployment is
   created when either is empty, zero, negative, zero-padded or non-numeric
2. Create deployment via AWS CLI (`create_deployment`)
3. Poll deployment status every `POLL_INTERVAL` seconds (default 5),
   tolerating transient `get-deployment` API errors
4. Exit on terminal states: Succeeded (0), Failed/Stopped (1). `Ready` and
   other non-terminal states keep polling, since blue/green still has
   BlockTraffic/AllowTraffic/TerminateBlueInstances phases that can fail
5. Timeout after `ceil(monitor-timeout-minutes * 60 / POLL_INTERVAL)`
   iterations (default 30 minutes), so the full window is always polled, and
   return a failure rather than a false-green build

**Complexity:** O(1) bounded by the computed iteration limit

### ASG Rollout Polling

**Purpose:** Follow a `deploy-runner` CodeBuild build to its end and report its result.

**Location:** `codedeploy/asg-rollout/rollout.sh` (`validate_inputs`, `start_build` and `follow_build`, driven by
`main`)

**Algorithm:**

1. Validate the environment, instances, project name, timeout and flags before any AWS call
2. Start the build with the three `DEPLOY_*` overrides
3. Every `POLL_INTERVAL` seconds (default 15), read the build status, tolerating transient API errors, and print the new
   CloudWatch log lines
4. Exit on terminal states: `SUCCEEDED` (0), `FAILED`/`FAULT`/`STOPPED`/`TIMED_OUT` (1)
5. Fail after `ceil(monitor-timeout-minutes * 60 / POLL_INTERVAL)` iterations; the build itself keeps running in
   CodeBuild

**Complexity:** O(1) bounded by the computed iteration limit

### App Store Connect Token Signing

**Purpose:** Authenticate to the App Store Connect API with a short-lived ES256 JSON Web Token.

**Location:** `xcode-cloud/publish/publish.sh` (`create_token`, `der_to_raw` and `base64url`)

**Algorithm:**

1. Encode the header (`ES256`, key ID) and the claims (issuer, issue time, 15-minute expiry, `appstoreconnect-v1`
   audience) as base64url
2. Sign them with `openssl dgst -sha256 -sign` and the P-256 private key
3. Convert the DER signature to the 64-byte form JWT uses, left-padding both integers to 32 bytes

**Security Considerations:** the private key is written with `umask 077` to the temporary work directory and removed
right after signing; every poll signs a new token; the token reaches `curl` through a file descriptor rather than the
command line, and `api_get` refuses any URL outside the App Store Connect API.

### Slack Message Construction

**Purpose:** Build Slack Block Kit message with job statuses.

**Location:** `slack/index.js`

**Algorithm:**

1. Parse jobs JSON input
2. Extract deployment flags from variables output
3. Iterate jobs to determine overall status and color
4. Construct Block Kit message with attachments

**Complexity:** O(j) where j is the number of jobs

### External Action Reference Bumping

**Purpose:** Resolve whether an external GitHub Action reference can be bumped to
a newer upstream version, preserving the existing pin style.

**Location:** `bump-actions/bump-actions.sh` (`resolve_bump`, with the
`is_sha`/`is_floating_major`/`is_exact_semver`/`version_gt` helpers)

**Algorithm:**

1. Skip 40-char SHA pins and non-version refs (e.g. `@main`)
2. Resolve the latest upstream tag via the published release, falling back to
   the highest semver tag
3. Floating major (`vN` / `N`): bump only when the latest major increases,
   keeping the floating form (e.g. `v6` -> `v7`), verifying the tag exists
4. Exact pin (`vX.Y` / `X.Y.Z`): bump to the latest release when strictly newer
   (`version_gt` compares with `sort -V`, ignoring a leading `v`)

**Complexity:** O(r) where r is the number of distinct external references
(one upstream lookup per reference)

## Risk controls

### Security Measures

#### Credential Handling

- AWS credentials passed via action inputs, not hardcoded
- SSH keys for private repository access
- GitHub tokens with minimal required permissions. The linter actions split
  theirs in two: `github-token` (checkout, toolchain downloads and package
  installs — the input a consumer widens when a private submodule needs it)
  never reaches the third-party reviewdog action, which gets the separate
  `reviewdog-token` instead. Both default to `${{ github.token }}`, and since
  the org-wide `GH_PAT` was retired the generated workflows pass the run's own
  ephemeral token to both
- DockerHub credentials for registry authentication

#### Input Validation

- Linter detection uses file existence checks, not user input parsing
- Deployment flags extracted from controlled commit messages
- Slack `parseInputs` rejects an empty `webhook-url` and reports the offending
  payload on a JSON parse failure; `validateJobs` asserts the parsed `jobs`
  input is an object keyed by job name whose values are objects, so a shape
  change fails fast instead of silently producing a wrong message
- `variables.sh` sanitizes every slash out of the resolved ref before it is
  used in `BUILD_NAME`/`BUILD_VERSION`, which flow downstream into S3 keys and
  CodeDeploy identifiers

#### Repository Checkout Hardening

- `persist-credentials: false` by default on the checkout steps of every composite action and of `smoke.yml`, to prevent
  credential leakage (the generated `auto-approve.yml` checks out the base commit without setting it). The
  flag controls only whether `actions/checkout` leaves the token as an `http.extraheader`
  in `.git/config` (and `core.sshCommand` when `ssh-key` is set); nothing in the toolchain
  setup depends on it. Private submodules and dependencies resolve over the SSH agent the
  `setup` action starts from `ssh-key`, and `actions/setup-java`'s `gpg-private-key` import
  and `settings.xml` server wiring never touch git credentials
- `setup` exposes a `persist-credentials` input (default `'false'`) for the rare consumer
  whose later steps need an authenticated git remote. Prefer an explicit authenticated URL
  in the step that needs it -- `variables/variables.sh` fetches tags over
  `https://x-access-token:${GITHUB_TOKEN}@github.com/...` for exactly this reason

#### GPG Signature Verification

- phpcs: When it uses the phar (`detect_php_cs_fixer_source.sh` outputs
  `use-composer=false`), downloads php-cs-fixer and verifies its GPG signature
  before execution. When the project's `composer.lock` provides php-cs-fixer,
  the version Composer installs into `vendor/bin` is used instead and no
  signature check applies
- pmd: Downloads PMD release and verifies GPG signature before execution
- Public keys are fetched via the shared `linters/_lib/recv_gpg_key.sh` helper,
  which retries across multiple keyservers to avoid flaky imports

#### Checksum Verification

- ktlint: Downloads the latest ktlint release and checks it against the SHA-256
  digest GitHub records for the release asset before execution; it runs on the
  latest Temurin Java release from `actions/setup-java` (`java-version: latest`)
- swiftlint: `install_swiftlint.sh` checks the release archive against the SHA-256 digest GitHub records for it
- protolint: `install_protolint.sh` checks the release archive against the release's `checksums.txt`
- Composer: `php_apt_install.sh` checks the official installer against its published SHA-384 before running it

#### Code Analysis

- Semgrep security scanning with `--error` flag
- Brakeman Rails security scanning with `--exit-on-warn`
- Bandit Python security linting
- ESLint for JavaScript patterns
- Multiple language-specific linters for code quality

#### Regression Controls

- `tests/action_contracts.py` blocks a malformed `action.yml` from reaching a
  consumer's pipeline
- `tests/lock_file_contract.py` blocks the Trivy lock-file list from drifting
  between its two consumers
- `tests/fail_fast_contract.py` blocks a nested `bash -c` from silently
  swallowing the exit status of every command but the last
- `tests/linters_readme_template_contract.py` blocks the prescriptive
  `linters/README.md` template from drifting behind the actions it tells
  contributors to copy — the failure mode behind CONS-001, where the stale
  block still advertised the un-anchored `grep` gate that `check_enabled.sh`
  replaced
- `tests/smoke_contract.py` blocks the `linters-smoke` disabled path from
  silently ceasing to be a no-op when a linter action's step gating changes,
  and the `linters-enabled-smoke` job from silently dropping its enabled-path
  coverage, so a broken install, tool call or reviewdog step fails on the PR
  rather than in consumer repos once the `v3` tag moves
- `tests/linter_gate_contract.py` blocks a linter step from running (and, for
  phpstan's ssh-agent, loading a deploy key) while that linter is disabled
- `tests/token_contract.py` blocks an unauthenticated toolchain download or
  package install from creeping back into any action
- `tests/required_inputs_contract.py` blocks a green no-op: an action whose
  misspelled or unset secret arrives as an empty string, runs nothing and still
  reports success
- `tests/readme_version_contract.py` blocks a per-action README from telling
  consumers to pin an older ci-actions major after a major roll
- `tests/submodule_paths_contract.py` blocks a second, divergent `.gitmodules`
  parser from being copied back into a script or action
- `tests/aws_credentials_contract.py` blocks the AWS actions from losing their GitHub OIDC login path
- `tests/shared_snippets_contract.py` blocks the APT install and Composer
  cache-dir steps from being copied back into `setup` or `phpstan`
- `tests/allowed_actions_contract.py` blocks an action that a restricting consumer organization does not allow from
  being added to any `action.yml`, which would fail every consumer job using it, including steps skipped by `if:`
- `tests/setup_cache_contract.py` blocks `setup` from installing languages a job did not request and from caching the
  same packages twice
- `tests/setup_services_contract.py` blocks the MongoDB and RabbitMQ startup from moving back to blocking or
  third-party steps
- The Slack `pretest` script rebuilds `dist/index.js` and fails on any diff, so
  the published bundle always matches the reviewed source
- Bats suites cover the shell entry points (`variables.sh`, `deploy.sh`,
  `rollout.sh`, `publish.sh`, `check_tag.sh`, `pr-body.sh`, `bump-actions.sh`) and
  the `linters/_lib/` helpers that cannot be exercised through a normal build

#### Accepted Risks

These are deliberate trade-offs, not open defects. Do not raise them in reviews
unless the premise stated for each one changes.

- **Unpinned tool and package versions.** Linters, toolchains and first-party
  tooling install their latest release at run time: `npm install eslint`,
  `pip install semgrep`/`bandit`/`flake8`, `ruby-version: ruby`,
  `node-version: latest`, and the newest `Cloud-Officer/soup` tag. Every
  consumer repository stays on current rules and fixes without a version-bump
  PR in each of them. External actions are pinned to a version tag, usually a major
  (`@v7`), and bumped weekly by `external-actions-bump.yml`; commit-SHA pinning is not used.
  The accepted cost is that runs are not reproducible and a bad upstream
  release reaches consumers until it is fixed upstream. Where a consumer has to
  hold a version back, a `*-version` input (`eslint-version`,
  `swiftlint-version`, `protolint-version`, `php-cs-fixer-version`) covers it. Closed as won't-fix:
  #300.
- **`GITHUB_TOKEN` in package-install steps.** Install and toolchain-download
  steps (composer through `COMPOSER_AUTH`, npm, pip, `actions/setup-*`) receive
  `github-token` so they are not throttled by GitHub's anonymous API rate
  limits; composer fails outright without it. `tests/token_contract.py`
  requires the token on those steps on purpose. Third-party install scripts can
  therefore read it. That is accepted because the token is the run's own
  `github.token`: it is valid for one repository, expires when the job ends,
  and can do only what the workflow's `permissions:` block grants
  (`contents: read` and `pull-requests: write` in generated workflows). No
  long-lived secret reaches these steps since `GH_PAT` was retired. Revisit if
  a consumer passes a long-lived PAT as `github-token`, or runs a workflow with
  no `permissions:` block (the organisation default is write). Closed as
  won't-fix: #299.
- **Unquoted multi-argument inputs.** `parameters` (`soup`) and `apt-packages`
  (`setup`, `linters/phpstan`) are expanded unquoted on purpose so one input can
  carry several arguments (`--abc xyz -def`); quoting would pass them as a
  single argument. Their values are written by the workflow author, who already
  controls every `run:` step of that workflow, so the expansion is not a trust
  boundary. Closed as won't-fix: #300, #316.

### Error Handling

| Component | Error Handling |
| :--- | :--- |
| CodeDeploy | Status polling with timeout, explicit failure states |
| ASG rollout | Inputs validated before any AWS call; status polling with timeout, explicit failure states |
| Xcode Cloud publish | Fails on a failed build, a timeout, or any signature, notarization or build-number mismatch |
| PR body | Every problem reported as an error annotation before the step fails |
| Slack | `run().catch(reportError)`; `reportError` logs the stack and the webhook response body before `core.setFailed`. Webhook POST bounded by a 30s axios timeout |
| Linters | Early exit if not enabled, reviewdog for PR comments |
| Setup | Conditional step execution based on inputs |

### Logging and Monitoring

- GitHub Actions native logging for all steps
- Slack notifications for build completion
- CodeDeploy deployment ID output for tracking
- Reviewdog integration for PR review comments

### Failure Modes

| Failure Mode | Impact | Mitigation |
| :--- | :--- | :--- |
| AWS credential expiration | Deployment fails | Use short-lived credentials, OIDC |
| Slack webhook unavailable | No notification; the notify step itself fails | Runs last in the workflow, so no build step is blocked; stack and response body logged by `reportError` |
| Linter timeout | Job fails | 30-minute timeout per job |
| CodeDeploy stuck | Monitoring fails the step | Configurable polling timeout (`monitor-timeout-minutes`, default 30) |
| Docker build failure | No image published | Build logs available |
| Private repo access denied | Checkout fails | SSH key validation |

### Permissions

The build workflow grants only `contents: read` at the workflow level:

```yaml
permissions:
  contents: read
```

Each reviewdog-reporting linter job (actionlint, eslint, flake8, hadolint,
markdownlint, shellcheck and yamllint in this repository) widens that with its
own block:

```yaml
permissions:
  contents: read
  pull-requests: write
```

`pull-requests: write` is what those linters need to post their review
comments with the job's own `GITHUB_TOKEN`, which is why the run token
suffices for `reviewdog-token` and no long-lived secret is needed there. The
`bandit` and `trivy` jobs restate `contents: read` only.

The `semgrep` job carries its own block too — `actions: read` plus
`contents: read`, without `pull-requests: write`, since the action reports
through its log and exit code rather than reviewdog. The `pr_body` job adds
`pull-requests: read` to list the changed files. `auto-approve.yml`,
`external-actions-bump.yml` and `smoke.yml` each grant `contents: read` only
(except `smoke.yml`'s `linters-enabled-smoke` job, which adds
`pull-requests: write` for reviewdog like the generated linter jobs, and its
`pr-body-smoke` job, which adds `pull-requests: read`);
the write scopes those workflows need (approving a PR, opening a bump PR) come
from the token passed to the step, not from the workflow permission block.
