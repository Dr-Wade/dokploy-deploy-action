# Reliable Dokploy Deploy

Trigger a [Dokploy](https://dokploy.com) **application** or **compose** deployment from GitHub Actions — built for the failure modes the naive one-curl approach hits in production.

## Why another Dokploy action?

Every existing Dokploy action is a bare `curl` against `application.deploy` — no connect timeout, no retries, no visibility into whether the deployment actually succeeded. In real life that fails, regularly:

- **A busy Dokploy host drops your TCP connect.** This happens precisely when it matters — while the server is saturated pulling images because your CI just published several services in parallel. Without `--connect-timeout`, curl hangs ~130 seconds until the kernel gives up, then kills your job with `exit code 28` — *after* your image was pushed, so the app silently keeps running the old version behind a red pipeline.
- **The reverse proxy answers 502 while reloading mid-deploy.** Transient, but a bare curl treats it as fatal.
- **"Trigger returned 200" ≠ "deployment succeeded".** The pull can still fail (registry auth, missing tag). One-shot actions can't tell you.

This action fixes all three: every attempt fails fast (15s connect timeout), transient failures retry with linear backoff, hard client errors (401/404) fail immediately, and an optional wait mode polls until *the deployment your trigger created* — identified against a pre-trigger snapshot, so a still-running older deployment is never mistaken for it — reaches `done` or `error`.

The retry logic, the Infisical env step and the health wait are covered by a stubbed-curl test suite (`tests/run.sh`) exercising every scenario above, and the scripts are ShellCheck-clean.

## Usage

```yaml
- name: Deploy to Dokploy
  uses: Dr-Wade/dokploy-deploy-action@v1
  with:
    dokploy_url: ${{ vars.DOKPLOY_URL }}
    api_key: ${{ secrets.DOKPLOY_TOKEN }}
    application_id: ${{ vars.MY_APP_ID }}
```

With completion monitoring (recommended — your pipeline goes red if the deployment itself fails):

```yaml
- name: Deploy to Dokploy
  uses: Dr-Wade/dokploy-deploy-action@v1
  with:
    dokploy_url: ${{ vars.DOKPLOY_URL }}
    api_key: ${{ secrets.DOKPLOY_TOKEN }}
    application_id: ${{ vars.MY_APP_ID }}
    wait_for_deployment: "true"
    deployment_timeout: "600"
```

Compose project:

```yaml
- uses: Dr-Wade/dokploy-deploy-action@v1
  with:
    dokploy_url: ${{ vars.DOKPLOY_URL }}
    api_key: ${{ secrets.DOKPLOY_TOKEN }}
    type: compose
    compose_id: ${{ vars.MY_COMPOSE_ID }}
```

### Env from Infisical

Dokploy can read [Infisical](https://infisical.com) secrets natively (a *secrets provider*), but only
as one `${{vault.<provider>.<path>:KEY}}` reference per key, typed into each app's env, and Infisical
has no Dokploy sync. Give the action an Infisical folder and it writes that env for you right
before every deploy: one reference per secret in the folder, its imports included. A secret added
in Infisical reaches the app on its next deploy; nobody types env into Dokploy again.

```yaml
permissions:
  id-token: write   # the OIDC login below
  contents: read
steps:
  # The job's own secrets (here DOKPLOY_TOKEN) come from Infisical too, so GitHub stores none.
  - uses: Infisical/secrets-action@<sha> # v1.0.18
    with:
      method: oidc
      identity-id: ${{ vars.INFISICAL_IDENTITY_ID }}
      domain: https://infisical.example.com
      project-id: 0f1e…
      env-slug: ci
  - uses: Dr-Wade/dokploy-deploy-action@<sha>
    with:
      dokploy_url: ${{ vars.DOKPLOY_URL }}
      api_key: ${{ env.DOKPLOY_TOKEN }}
      application_id: ${{ vars.DOKPLOY_API_APP_ID }}
      wait_for_deployment: "true"
      infisical_url: https://infisical.example.com
      infisical_identity_id: ${{ vars.INFISICAL_IDENTITY_ID }}
      infisical_project_id: 0f1e…
      infisical_environment: production
      infisical_path: /my-app/api
      vault_provider: infisical-production   # the Dokploy provider for that project + environment
```

- **Log in with OIDC, not a stored secret.** With `infisical_identity_id`, the job's GitHub OIDC
  token is the credential: give the identity an OIDC auth method (discovery URL
  `https://token.actions.githubusercontent.com`, audience `https://github.com/<owner>`) and bound
  claims naming the owner and the branches that deploy, e.g. `repository_owner: <owner>`,
  `ref: refs/heads/main`. A workflow on any other branch can't log in. The job needs
  `permissions: id-token: write`. `infisical_client_id` / `infisical_client_secret` (universal
  auth) still work.

- **No value passes through the job.** Infisical is asked for names only
  (`viewSecretValue=false`); Dokploy fetches the values at deploy time and fails the deployment
  when one is missing.
- **It refuses to overwrite data.** An env line that isn't a vault reference (a value typed into
  Dokploy, a `${{project.X}}`) fails the step and nothing is written. Move those values into
  Infisical, then run once with `replace_literals: "true"`.
- **An empty folder fails** instead of emptying the env: a mistyped path never wipes an app.
- **References are written in backticks**, ``KEY=`${{vault.…}}` ``. Dokploy pastes each resolved
  value into the env text before parsing it with dotenv, so an unquoted reference keeps only the
  first line of a multi-line value (a PEM key) and cuts a value at `#`. Inside backticks dotenv
  takes it verbatim. A value that itself holds a backtick can't pass; the migration tool refuses
  those.
- **`dry_run: "true"`** prints the names it would add and remove, and deploys nothing.
- The app's build args, build secrets and env-file setting are written back unchanged.
- Needs a Dokploy version that resolves secrets reached through Infisical imports (Dokploy PR
  #5414) if the folder imports another.

### Names the app can't start without

An app that checks its environment at boot refuses to start when a required variable is
missing, and Swarm keeps the old container serving: without a check, the deploy looks fine
and only `health_url` times out. List those names and the Infisical step checks them against
the folder (imports included) first, and fails before writing anything or deploying:

```yaml
    required_env: DATABASE_URL, JWT_SECRET, CORS_ORIGINS
    # or a file in the repo: one name per line (`#` comments), or a JSON array of strings
    required_env_file: .github/env-required/api.json
```

The error names each missing variable, and `env_missing` lists them. It compares names only, as
the rest of the step does: a required secret that exists but is blank or invalid passes the check
and shows as the app's own boot error. A list that can't be read (a missing file, an entry that
isn't a name) fails the step rather than skip the check.

### Moving an app's typed-in env into Infisical

The Infisical step refuses an env that still holds values typed into Dokploy. To move them, run
`tools/dokploy-to-infisical.mjs` once per app and environment (Node 22+, no install):

```sh
DOKPLOY_URL=… DOKPLOY_TOKEN=… INFISICAL_TOKEN=… node tools/dokploy-to-infisical.mjs \
  --type application --id <dokploy id> --infisical-url https://infisical.example.com \
  --project <id> --environment production --path /my-app/api --provider infisical-production --dry-run
```

It copies each literal value into the folder and replaces it in Dokploy with its reference,
leaving comments and other references byte for byte. It prints names only, refuses a key the
folder already holds with a different value (`--overwrite` replaces it) or a duplicate key, writes
nothing to Dokploy unless every value reached Infisical, and keeps the env as it was in a mode-600
file under `~/.local/state/dokploy-to-infisical/` (delete it once the app runs on references).
`INFISICAL_TOKEN` must be able to write the folder (a person's token, or `INFISICAL_CLIENT_ID` /
`INFISICAL_CLIENT_SECRET` of a machine identity with write access). Values containing `${…}` are
flagged: Infisical may read them as references to other secrets.

### Did the new version take over?

Dokploy reports a deployment `done` once Docker has the new service spec, even when the new
container then fails its start and Swarm keeps the old one serving. With `health_url`, the action
waits until the app answers, and with `expected_commit` until it reports that commit:

```yaml
    health_url: https://my-app.example.com/api/health   # answers e.g. {"commit":"<sha>"}
    expected_commit: ${{ github.sha }}
```

## Inputs

| Input | Required | Default | Description |
|---|---|---|---|
| `dokploy_url` | ✅ | — | Dokploy base URL, e.g. `https://dokploy.example.com` |
| `api_key` | ✅ | — | API key (Dokploy → Settings → Profile → API/CLI) |
| `type` | | `application` | `application` or `compose` |
| `application_id` | when `type=application` | `""` | The application id |
| `compose_id` | when `type=compose` | `""` | The compose id |
| `max_attempts` | | `5` | Trigger attempts before failing (backoff 15s, 30s, 45s, …) |
| `connect_timeout` | | `15` | Seconds allowed to establish each connection |
| `max_time` | | `120` | Seconds allowed per trigger attempt overall |
| `wait_for_deployment` | | `false` | Poll until the triggered deployment reaches `done`/`error` |
| `check_interval` | | `5` | Seconds between status polls |
| `deployment_timeout` | | `600` | Max seconds to wait for completion |
| `infisical_url` | | `""` | Infisical base URL; set it to write the env from Infisical before deploying |
| `infisical_identity_id` | this, or the client id/secret | `""` | Machine identity to log in as with the job's GitHub OIDC token (`permissions: id-token: write`) |
| `infisical_oidc_audience` | | `""` | Audience of that token; empty = GitHub's default, `https://github.com/<owner>` |
| `infisical_client_id` / `infisical_client_secret` | without `infisical_identity_id` | `""` | Universal-auth machine identity that can read the folder |
| `infisical_project_id` | with `infisical_url` | `""` | Infisical project id |
| `infisical_environment` | with `infisical_url` | `""` | Environment slug, e.g. `production` |
| `infisical_path` | | `/` | Folder whose secrets (imports included) become the env |
| `vault_provider` | with `infisical_url` | `""` | Name of the Dokploy secrets provider for that project and environment |
| `required_env` | | `""` | Names the app can't start without (commas, spaces or newlines); the Infisical step fails before writing or deploying when the folder lacks one |
| `required_env_file` | | `""` | A file in the repo with such names: one per line, or a JSON array of strings |
| `replace_literals` | | `false` | Overwrite env lines that aren't vault references |
| `dry_run` | | `false` | Report env changes, deploy nothing |
| `health_url` | | `""` | Poll after the deployment until it answers 2xx |
| `expected_commit` | | `""` | Commit the app must report on `health_url` |
| `health_timeout` | | `300` | Max seconds to wait for `health_url` |

## Outputs

| Output | Description |
|---|---|
| `attempts` | How many trigger attempts were needed |
| `deployment_status` | `done` \| `error` \| `timeout` when waiting (empty otherwise) |
| `env_added` / `env_removed` | Names the Infisical step added / removed, comma-separated |
| `env_missing` | Required names the Infisical folder lacks, comma-separated (the step then fails) |
| `health` | `ok` \| `timeout` when `health_url` is set |

## Release versions (`version/`)

A sub-action for the release workflow on your production branch: it works out the release's next
`vX.Y.Z`, and after the deploy tags the commit and publishes a GitHub Release.

```yaml
jobs:
  version:                      # first: the version the images can be tagged with
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    permissions: { contents: read, pull-requests: read }
    outputs: { tag: ${{ steps.v.outputs.tag }} }
    steps:
      - id: v
        uses: Dr-Wade/dokploy-deploy-action/version@v1.5.0
  # … the deploy jobs …
  release:                      # last: only once every production deploy succeeded
    needs: [deploy]
    if: github.ref == 'refs/heads/main'
    runs-on: ubuntu-latest
    permissions: { contents: write, pull-requests: read }
    steps:
      - uses: Dr-Wade/dokploy-deploy-action/version@v1.5.0
        with: { mode: publish }
```

How the version is chosen, from the PR the commit merged (a release PR, or a hotfix):

1. The commit already carries a `vX.Y.Z` tag: that one. A re-run tags nothing twice.
2. A `release:major`, `release:minor` or `release:patch` label on that PR: that bump.
3. A `vX.Y.Z` in its title that is one of the three versions after the last tag.
4. A `(major)`, `(minor)` or `(patch)` in its title.
5. Otherwise a patch.

Before `v1.0.0` a major bump counts as a minor; going to `v1.0.0` is a person writing it into the
title. A repo needs one tag by hand to start from (`v1.0.0` on what production runs, or `v0.1.0`
before it is live). `plan` never fails, so a release never waits on its version: with no tag, or
GitHub unreachable, it warns and leaves `tag` empty. `publish` fails when it cannot tag, and never
moves an existing tag. A release PR written by Atlas becomes the release notes; anything else gets
GitHub's generated notes since the previous tag.

| Input | Default | |
|---|---|---|
| `mode` | `plan` | `plan` or `publish` |
| `token` | the job's `GITHUB_TOKEN` | needs contents write for `publish` and pull-requests read |
| `sha` | the workflow's commit | the commit to version |

Outputs: `tag` (`v1.4.0`), `version` (`1.4.0`), `previous`, `bump`, `release_url` (publish).

## Behavior details

- **Retried:** connection timeouts/failures, HTTP 5xx, HTTP 429.
- **Failed immediately:** other 4xx (a wrong id or api key won't improve with retries).
- **Re-trigger safety:** Dokploy queues deployments per resource; re-deploying an already-current image is a no-op pull. A duplicate trigger caused by a retry racing a slow-but-successful request is harmless.
- **Wait mode** snapshots the newest deployment id *before* triggering and only accepts a **newer** deployment's terminal status, so it can't latch onto a previous deployment.
- Requires only `bash`, `curl` and (for wait mode and the Infisical step) `jq` — all preinstalled on GitHub-hosted runners.

## Versioning

Semver tags (`v1.0.0`) plus a moving `v1` major tag. Pin the full commit SHA if you want supply-chain immutability:

```yaml
uses: Dr-Wade/dokploy-deploy-action@<sha>  # v1.0.1
```

## License

[MIT](LICENSE)
