# URL Shortener — DevOps Final Project

> **Member B work — Muhammad Waseel (22P-9147).** This repository holds my part (continuous delivery, smoke test and rollback) of the team project [laibulous/devops-project](https://github.com/laibulous/devops-project).

A university DevOps project to build and deploy a minimal URL shortener. Users will submit an HTTP or HTTPS URL, receive a short link, and use that link to reach the original URL.


## Member A — Application and containerization

### What the app does

- Enter a long `http://` or `https://` URL and get a short link with a copy button.
- Visiting the short link (`/r/<code>`) redirects to the original URL.
- Invalid URLs and unknown short codes show a simple error message.
- Mappings are stored in DynamoDB (`url-mappings`, partition key `shortCode`). New codes are saved with a conditional write, so an existing mapping is never overwritten; on a collision a new code is generated.

### Run the local stack

Requires Docker with Compose.

```bash
docker compose up --build
```

- Frontend: http://localhost:8080
- Backend: http://localhost:3000
- DynamoDB Local: http://localhost:8000 (the `dynamodb-init` container creates the table automatically and exits)

Stop the stack:

```bash
docker compose down
```

### Tests, coverage, lint and formatting

Run from `backend/` after `npm install`. Unit tests mock DynamoDB, so no database or AWS credentials are needed.

```bash
npm test                # Jest unit tests
npm run test:coverage   # tests + coverage report in backend/coverage/
npm run lint            # ESLint (backend and frontend/script.js)
npm run format:check    # Prettier check
npm start               # run the backend on its own
```

ESLint and Prettier settings are in the root `eslint.config.mjs` and `.prettierrc`.

### Endpoints

| Method | Path | Service | Description |
|---|---|---|---|
| POST | `/api/shorten` | backend | Body `{"url": "https://..."}`. Returns `201` with `shortCode` and `shortUrl`, or `400` for an invalid URL |
| GET | `/r/:code` | backend | `302` redirect to the original URL, or `404` if the code does not exist |
| GET | `/api/health` | backend | Returns `{"status":"ok"}` |
| GET | `/health` | frontend | Returns `ok` |

Locally, Nginx forwards `/api/` and `/r/` to the backend. On AWS, the ALB routes `/api/*` and `/r/*` to the backend and everything else to the frontend. The frontend calls the API with relative URLs.

### Environment variables (backend)

| Variable | Default | Description |
|---|---|---|
| `PORT` | `3000` | Backend port |
| `TABLE_NAME` | `url-mappings` | DynamoDB table name |
| `AWS_REGION` | none | AWS region (required) |
| `DYNAMODB_ENDPOINT` | not set | DynamoDB Local URL. Leave unset in production to use Amazon DynamoDB |
| `PUBLIC_BASE_URL` | not set | Optional base for short links. If unset, the address the user is visiting is used |

Only `docker-compose.yml` sets dummy AWS keys, and only DynamoDB Local accepts them. In production the AWS SDK uses the EC2 instance role, so no AWS keys are configured.

### Production Compose

`docker-compose.prod.yml` runs the versioned frontend and backend images from ECR against the shared Amazon DynamoDB table, without DynamoDB Local. Copy `.env.example` to `.env`, set `BACKEND_IMAGE`, `FRONTEND_IMAGE` and `AWS_REGION`, then run:

```bash
docker compose -f docker-compose.prod.yml up -d
```

## Member B — Continuous delivery and rollback

After all ten CI checks pass on a push to `main`, two more jobs in `.github/workflows/ci.yml` run without any manual step:

| Stage | Job | What it does |
|---|---|---|
| 11 | Publish images to ECR | Loads the exact images that Trivy scanned and pushes them to the immutable ECR repositories with two tags: the full commit SHA and a version `1.0.<run number>`. A tag that already exists is skipped, never overwritten. |
| 12 | Deploy to production | Runs `scripts/deploy.sh <commit SHA>`. |

Both jobs sign in to AWS through GitHub OIDC; there are no AWS keys in GitHub. Only one deployment or rollback runs at a time.

### Deployment script

`scripts/deploy.sh <release-tag>` deploys the same tag for both images:

1. Checks that both images exist in ECR.
2. Reads the last working release from SSM parameter `/url-shortener/deployment/current-release`. Before the first deployment, it uses the release the ASG is already running.
3. Copies the active launch template version, changing only `RELEASE_TAG`, and points the ASG at the new version.
4. Starts a rolling instance refresh (minimum 100% healthy, so there is no downtime) and waits for it and for both target groups to be healthy.
5. Runs `scripts/smoke-test.sh` against the live URL and saves the release as the last working release.

If step 3, 4 or 5 fails, the script deploys the last working release again and exits with an error.

`scripts/smoke-test.sh <base-url>` checks `/health` and `/api/health`, shortens a test URL and confirms that the short link returns a `302` to it. It exits non-zero on any failure. It also works locally:

```bash
scripts/smoke-test.sh http://localhost:8080
```

### Manual rollback

Run **Actions → Rollback → Run workflow** on `main` and enter a previous release tag (a commit SHA or a version such as `1.0.42`). It runs the same `deploy.sh`, so it gets the same health checks, smoke test and automatic recovery.

### Repository variables

Set these under **Settings → Secrets and variables → Actions → Variables**. They are identifiers, not secrets.

| Variable | Value |
|---|---|
| `AWS_REGION` | Terraform output `aws_region` |
| `AWS_CI_ROLE_ARN` | Terraform output `ci_role_arn` |
| `AWS_DEPLOY_ROLE_ARN` | Terraform output `deployment_role_arn` |
| `ASG_NAME` | Terraform output `autoscaling_group_name` |
| `APP_URL` | Terraform output `alb_url` |

## Continuous integration and security

Every push and pull request starts `.github/workflows/ci.yml`. Each job depends on the previous stage. Open the first failed job in **Actions** for the file, dependency or image that needs attention.

| Stage | Check |
|---|---|
| 1–4 | A push or PR triggers Gitleaks over Git history, then ESLint and Prettier check the application. |
| 5–6 | Hadolint checks both Dockerfiles. ShellCheck checks each of Member B's deployment scripts when present. Jest runs the backend tests and uploads LCOV coverage. |
| 7–8 | SonarQube Cloud reads Jest coverage and enforces its quality gate. Snyk scans locked backend dependencies, including development dependencies, and fails on High or Critical findings. |
| 9–10 | Docker builds each service once. Trivy scans both saved image archives and fails on High or Critical findings, including unfixed issues. |

Repository Actions secrets are `SONAR_TOKEN` and `SNYK_TOKEN`. The Sonar project and organization keys are in `sonar-project.properties`. Stages 1–10 require no repository variables or AWS credentials. Dependabot checks npm, GitHub Actions and both Dockerfiles weekly. Report vulnerabilities as described in [SECURITY.md](SECURITY.md).

The existing protection rule for `main` requires an up-to-date PR, one approving review and all 12 CI job checks. New commits dismiss stale approvals. The rule applies to administrators and blocks force pushes and deletion.

### Image handoff to Member B

Add stage 11 to the same workflow with `needs: trivy` for successful pushes to `main`. Download the two artifacts from that workflow run and use `docker load --input` on each archive before tagging for immutable ECR repositories. Both tags use the full workflow commit SHA.

| Artifact | Archive | Loaded image |
|---|---|---|
| `frontend-image-<sha>` | `frontend.tar` | `url-shortener-frontend:<sha>` |
| `backend-image-<sha>` | `backend.tar` | `url-shortener-backend:<sha>` |

Member C supplies the AWS region, ECR repository URLs and OIDC role ARNs. Member B configures the publishing and deployment jobs with the appropriate OIDC permissions and adds the release version tags.

### Verification evidence

- **Passing pipeline.** The [main workflow run](https://github.com/laibulous/devops-project/actions/runs/46725274228) passed all 12 jobs after PR #10 merged. ShellCheck reported that the deployment scripts were absent. [Workflow screenshot](docs/evidence/D-ci-security/01-passing-ci.png)
- **Tests and quality.** Jest passed and produced coverage. Sonar consumed the report and returned a passing quality gate. [Jest results](docs/evidence/D-ci-security/02-jest.png) · [Sonar job](docs/evidence/D-ci-security/03-sonar.png) · [Sonar dashboard](docs/evidence/D-ci-security/03-sonar-dashboard.png)
- **Dependency and container scans.** Snyk passed the locked dependency tree. Both saved image archives passed Trivy’s High/Critical threshold. [Snyk result](docs/evidence/D-ci-security/04-snyk.png) · [Trivy results](docs/evidence/D-ci-security/05-trivy.png)
- **Blocked merge.** Gitleaks detected an offline synthetic fixture on [demo PR #11](https://github.com/laibulous/devops-project/pull/11). The later jobs were skipped and GitHub reported the open PR as blocked. [Scanner output](docs/evidence/D-ci-security/06-gitleaks-failure.png) · [PR page](docs/evidence/D-ci-security/07-github-pr.png) · [Merge state](docs/evidence/D-ci-security/07-blocked-pr.png)
- **Repository controls.** GitHub reported one required review and 12 required Actions checks on `main`. Dependabot is configured for weekly checks across three ecosystems. [Protection settings](docs/evidence/D-ci-security/08-branch-protection.png) · [Dependabot configuration](docs/evidence/D-ci-security/09-github-dependabot.png)
