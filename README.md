# Reliable Dokploy Deploy

Trigger a [Dokploy](https://dokploy.com) **application** or **compose** deployment from GitHub Actions — built for the failure modes the naive one-curl approach hits in production.

## Why another Dokploy action?

Every existing Dokploy action is a bare `curl` against `application.deploy` — no connect timeout, no retries, no visibility into whether the deployment actually succeeded. In real life that fails, regularly:

- **A busy Dokploy host drops your TCP connect.** This happens precisely when it matters — while the server is saturated pulling images because your CI just published several services in parallel. Without `--connect-timeout`, curl hangs ~130 seconds until the kernel gives up, then kills your job with `exit code 28` — *after* your image was pushed, so the app silently keeps running the old version behind a red pipeline.
- **The reverse proxy answers 502 while reloading mid-deploy.** Transient, but a bare curl treats it as fatal.
- **"Trigger returned 200" ≠ "deployment succeeded".** The pull can still fail (registry auth, missing tag). One-shot actions can't tell you.

This action fixes all three: every attempt fails fast (15s connect timeout), transient failures retry with linear backoff, hard client errors (401/404) fail immediately, and an optional wait mode polls until *the deployment your trigger created* — identified against a pre-trigger snapshot, so a still-running older deployment is never mistaken for it — reaches `done` or `error`.

The retry logic is covered by a stubbed-curl test suite (`tests/run.sh`) exercising every scenario above, and the scripts are ShellCheck-clean.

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

## Outputs

| Output | Description |
|---|---|
| `attempts` | How many trigger attempts were needed |
| `deployment_status` | `done` \| `error` \| `timeout` when waiting (empty otherwise) |

## Behavior details

- **Retried:** connection timeouts/failures, HTTP 5xx, HTTP 429.
- **Failed immediately:** other 4xx (a wrong id or api key won't improve with retries).
- **Re-trigger safety:** Dokploy queues deployments per resource; re-deploying an already-current image is a no-op pull. A duplicate trigger caused by a retry racing a slow-but-successful request is harmless.
- **Wait mode** snapshots the newest deployment id *before* triggering and only accepts a **newer** deployment's terminal status, so it can't latch onto a previous deployment.
- Requires only `bash`, `curl` and (for wait mode) `jq` — all preinstalled on GitHub-hosted runners.

## Versioning

Semver tags (`v1.0.0`) plus a moving `v1` major tag. Pin the full commit SHA if you want supply-chain immutability:

```yaml
uses: Dr-Wade/dokploy-deploy-action@<sha>  # v1.0.0
```

## License

[MIT](LICENSE)
