# fossa-rescan-projects.sh

Re-run the policy scan for a list of FOSSA projects, the same as clicking **Run policy scan** on each one, and wait until every scan has finished.

Use it when you need projects re-evaluated against their current policies right away, for example after changing a policy's rules, or in automation that updates projects and then needs fresh issues.

> **Internal endpoint.** This script calls `GET /api/organization/scan`, which the FOSSA web app uses but which isn't in the [public API reference](https://docs.fossa.com/reference). It can change without notice.

---

## When you need it

Changing a project's policy through the API re-scans the project on its own:

| Change | Re-scans? |
|---|---|
| `PUT /api/projects/{locator}` with a new `policyId`, `securityPolicyId` or `qualityPolicyId` | Yes |
| `PUT /api/v2/projects/policy?policyId=…&locators[]=…` (bulk) | Only the projects whose policy **actually changed**. Projects already on that policy are skipped, so nothing is scanned for them. |
| Editing a policy's rules (`PUT /api/policies/{id}`) | Yes, for the projects using it |

There's no option on the bulk policy update to force a scan. To guarantee every project in a list is re-scanned, run the bulk update and then this script with the same locators.

## Requirements

- bash, `curl` and Python 3 (standard library only)
- A **full-access** FOSSA API token from a user who can edit the projects

## Setup

```bash
read -rs FOSSA_API_KEY && export FOSSA_API_KEY      # paste the token; nothing is echoed
# Optional, defaults to https://app.fossa.com:
export FOSSA_ENDPOINT="https://app.fossa.com"

chmod +x fossa-rescan-projects.sh
```

## Usage

Pass project locators as arguments (quote them) or in a file, one per line. Without `--apply`, the script only prints the request it would send.

```bash
# Dry run (the default): show the request, send nothing
./fossa-rescan-projects.sh 'custom+1234/my-service' 'archive+1234/my-archive' 'git+github.com/acme/web'

# Queue the scans and wait for them to finish
./fossa-rescan-projects.sh --apply \
  'custom+1234/my-service' \
  'archive+1234/my-archive' \
  'git+github.com/acme/web'

# From a file
cat > locators.txt <<'EOF'
# one project locator per line
custom+1234/my-service
archive+1234/my-archive
EOF
./fossa-rescan-projects.sh --apply -f locators.txt
```

A project's locator is in its URL in the FOSSA UI (`/projects/<url-encoded locator>`), or in `GET /api/projects`. Use the **project** locator, without `$revision`.

### Options

| Option | Meaning |
|---|---|
| `-f FILE` | Read locators from `FILE`. Blank lines and `#` comments are ignored. Can be combined with locators on the command line. |
| `--apply` | Queue the scans. Without it, the script is a dry run. |
| `--dry-run` | Print the request and exit (the default). |
| `--no-wait` | With `--apply`: queue the scans and exit without waiting. |
| `-h`, `--help` | Show usage. |

| Environment variable | Meaning |
|---|---|
| `FOSSA_API_KEY` | Required. Full-access API token. |
| `FOSSA_ENDPOINT` | FOSSA server. Default `https://app.fossa.com`. Set it for a dedicated instance, with a token from that instance. |
| `MAX_WAIT_MIN` | Minutes to wait for the scans to finish. Default `60`. |

### Example output

```
Projects to scan (2):
  custom+1234/my-service
  archive+1234/my-archive
Request: GET https://app.fossa.com/api/organization/scan?ids%5B%5D=custom%2B1234%2Fmy-service&ids%5B%5D=archive%2B1234%2Fmy-archive
Queued: {"task":123456789}
Waiting for each project's policy scan to finish (checking every 30s, up to 60 min)...
12:00:31 1/2 scanned
12:01:01 2/2 scanned
Done. Policy scans finished:
  custom+1234/my-service  (revision custom+1234/my-service$main, scan 140000002)
  archive+1234/my-archive  (revision archive+1234/my-archive$42, scan 140000003)
```

## How it works

1. URL-encodes each locator and builds one request: `GET /api/organization/scan?ids[]=<locator>&ids[]=<locator>…`. FOSSA queues a policy scan for the latest analyzed revision of each project and returns a task id.
2. Before queueing, it records each project's latest analyzed revision (`last_analyzed_revision` from `GET /api/projects/{locator}`) and that revision's `latestRevisionScanId` (from `GET /api/revisions/{revision}`).
3. Every 30 seconds it reads them again. A project is done when its `latestRevisionScanId` changes. When every project is done, it exits `0`. If `MAX_WAIT_MIN` passes first, it exits `1`.

Projects that have never been analyzed, or that the token can't read, are listed as a warning and not waited on.

`GET /api/organization/scanning` (`{"scanning": true|false}`) only reports **org-wide** scans, so it isn't a reliable signal for a scan of specific projects. The script doesn't use it.

## Safety

- **Never call `/api/organization/scan` without `ids[]`.** With no list, FOSSA re-scans **every project the token can see** in the org. The script refuses to run without at least one locator, and checks that the request has exactly one `ids[]` per locator before sending it.
- The scan re-evaluates issues against current policies. Issue counts can change, and any scan notifications configured for those projects (Slack, email, webhooks) may fire.
- If the same projects are already queued for a scan, FOSSA may drop the duplicate request.
