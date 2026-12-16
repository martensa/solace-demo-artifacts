# CLAUDE.md

## Project Overview

This repository contains deployment artifacts for a comprehensive
Solace demo environment. It includes a two-broker Solace Event
Mesh with distributed tracing and Event Portal integration, a
Solace Agent Mesh deployment on Kubernetes, and SSK: a Nisshi
Kafka-API broker on Kubernetes, bridged to solace-2 through its own
Message VPN `ssk` (`ssk-deployment/`).

The Agent Mesh split: `agent-mesh-deployment/` is pure SAM
INFRASTRUCTURE (platform, RBAC, models, developer-mcp
entrypoint, observability) and carries no demo content. Demos
live in their own top-level directories (`sam-retail-ops-demo/`,
`sam-manufacturing-ops-demo/`), each self-contained (core +
overlay + eval + dashboard + data stores) and layered on the
infrastructure via idempotent `install.sh` / `uninstall.sh`.

The master data distribution demo (`master-data-demo/`) is layered
on SSK the same way: its own objects (`mdd*`) inside VPN `ssk` on
solace-2, its topics `mdm.*` with their schema keys in SSK's
ConfigMap `ssk-schemas`, and no change to `ssk-deployment/` or
`event-mesh-deployment/`.

The EuroCIS 2027 GEBIT + Solace price agent showcase
(`gebit-price-agent-demo/`) runs on SAM in the lab and on AKS. Read
`gebit-price-agent-demo/CLAUDE.md` first for any work on it: status,
owner decisions, safety rules and the pickup checklist.

The Agent Mesh and SSK deployments depend on cluster infrastructure
from the companion repository
[`solace-lab-infrastructure`](https://github.com/martensa/solace-lab-infrastructure)
(NGINX Ingress, cert-manager/PKI, private registry, Keycloak,
Kyverno policies; SSK needs no Keycloak). The Event Mesh deployment
is standalone and has no infrastructure dependency.

## Tech Stack

- Docker Compose for container orchestration (event-mesh)
- Terraform with the `solaceproducts/solacebroker` provider
  for broker configuration (event-mesh, ssk)
- Helm for Kubernetes deployments (agent-mesh; ssk only for
  the RustFS chart, its own manifests go through
  `kubectl apply`)
- OpenTelemetry Collector with Solace receiver plugin for
  distributed tracing
- Jaeger for trace visualization
- Solace Event Management Agent (EMA) for Event Portal
  integration
- Solace Agent Mesh (SAM) with Keycloak OIDC and LLM
  service integration
- Nisshi (Solace's open-source Kafka-API broker) on PostgreSQL
  with a Delta lake on RustFS (ssk)

## Start and Stop

### Event Mesh (start first)

```bash
cd event-mesh-deployment
./start.sh   # brings up containers, runs terraform, enables DMR
./stop.sh    # tears down containers and cleans up generated files
```

### Agent Mesh (requires Event Mesh running)

```bash
cd agent-mesh-deployment
cp .env.example .env                 # edit LLM keys + artifact paths
./scripts/setup-keycloak-client.sh   # OIDC client, secret -> .env
./scripts/setup-keycloak-users.sh    # creates groups + demo users
docker login registry.solace.lab     # once
./scripts/load-images.sh             # offline images -> registry
./scripts/start.sh                   # helm install + (in a terminal)
                                     # browser login + provision.sh
./scripts/provision.sh --login       # if start.sh ran without a TTY:
                                     # RBAC, models, max_tokens,
                                     # pricing, MCP
(cd ../sam-retail-ops-demo && ./install.sh)  # demo (core+overlay)
./scripts/stop.sh                    # full teardown incl. Keycloak
```

Version upgrades: `agent-mesh-deployment/README.md` "Upgrade"
(preflight with the new CLI first).

SAM v2 (Go stack): the chart and images come from the offline
delivery package; `.env` points at the local copies
(`SAM_CHART_PATH`, image tarballs, `SAM_CLI_PATH`).

### SSK (requires Event Mesh running)

```bash
cd ssk-deployment
docker login registry.solace.lab   # once (start.sh pushes images)
./start.sh    # latest Nisshi main build, VPN ssk on solace-2, smoke
              # test; adds the /etc/hosts line with sudo (terminal)
./stop.sh     # removes everything start.sh created, data included
```

Details: `ssk-deployment/README.md`; fixed names, upstream
identifiers, conventions and pitfalls: `ssk-deployment/CLAUDE.md`.

### Master Data Demo (requires SSK running)

```bash
cd master-data-demo
./install.sh     # deploy or update, smoke test; adds the /etc/hosts
                 # line with sudo (terminal)
./uninstall.sh   # removes the demo, never VPN ssk; run it before
                 # ssk-deployment/stop.sh; --purge-data also deletes
                 # its topics and schema keys
```

Details: `master-data-demo/README.md`.

## Terraform Conventions (event-mesh-deployment)

- Two aliased providers (`solacebroker.solace_1` and
  `solacebroker.solace_2`) are defined in `provider.tf`.
  Every module call must pass
  `providers = { solacebroker = solacebroker.<alias> }`.
- Reusable modules live in `terraform/modules/`
  (vpn, client, dmr, telemetry, queue).
- DMR cluster links are created disabled by Terraform.
  The `start.sh` script enables them via SEMP API calls
  after Terraform applies. The `dmr_enabled` variable in
  `terraform.tfvars` controls Terraform-managed link state
  but the SEMP calls in `start.sh` are the authoritative
  enablement step.

## Helm Conventions (agent-mesh-deployment)

- Deployment-specific secrets (Keycloak OIDC client secret,
  LLM API key) live in `.env` (gitignored) and are injected
  via `--set` flags in `start.sh`. Only `.env.example` with
  placeholder values is checked in.
- Non-sensitive config and demo-only values (session key,
  broker default password, DNS name, pull secret name) live
  in `local-k8s-values.yaml` and are safe to commit.
- `start.sh` and `stop.sh` hardcode the release name
  (`agent-mesh`) and namespace (`sam-solace-lab`).

## Secrets

- Event Mesh: Credentials in `ema_config_keys.env` and
  `amartens_ema.yml` are hardcoded intentionally for local
  demo use. Do not externalize them.
- Agent Mesh: Deployment-specific secrets (Keycloak client
  secret, LLM API key) live in `.env` (gitignored) and are
  injected at deploy time. Never add real production
  credentials to `local-k8s-values.yaml`.
- SSK: the only generated secret, the Postgres password of the role
  `ssk`, lives only in the Kubernetes Secret `ssk-pg` (namespace
  `ssk-solace-lab`; created by `start.sh`, deleted with the namespace
  by `stop.sh`). RustFS uses its documented default login
  `rustfsadmin` / `rustfsadmin` (lab only). No secret file is written
  in `ssk-deployment/` (the Terraform state holds none); the SEMP
  login of solace-2 is read at runtime from the event-mesh tfvars and
  never copied or printed.
- Master data demo: the generated password of the client username
  `mdd-app` lives only in the Kubernetes Secret `mdd-solace`
  (namespace `mdd-demo`); `mdd-lake` holds a copy of SSK's RustFS
  login. `install.sh` writes no secret file into `master-data-demo/`
  and keeps the password out of the Terraform state; the SEMP login is
  read like SSK's.

## Subprojects with their own CLAUDE.md

The repo also hosts standalone deliverables that maintain their
own per-project instructions and waves of work. When a task is
inside one of these subdirs, prefer the per-project guide:

- `event-portal/om-connector/CLAUDE.md` — Solace Event Portal to
  OpenMetadata ingestion connector + bridge. Status grid, wave plan,
  and pickup checklist for cross-session continuation.
- `ssk-deployment/CLAUDE.md` -- SSK infrastructure: one Nisshi broker
  (Kafka API; PostgreSQL engine plus Delta lake on RustFS) and the
  Message VPN `ssk` on solace-2. Fixed names, upstream identifiers,
  conventions, known facts and pitfalls.
- `gebit-price-agent-demo/CLAUDE.md` -- EuroCIS GEBIT price agent on
  SAM (lab and AKS): status, owner decisions, working agreements,
  safety rules, platform pitfalls and the next session pickup. Written
  as the handoff for sessions under another account.

## Writing Documentation

README files are written in English. Avoid special characters
and ensure markdown linting passes
(`npx markdownlint-cli <file>`). Key rules:

- Lines must not exceed 80 characters (MD013). Use line
  breaks in prose and prefer lists over wide tables.
- URLs must be wrapped in backticks or angle brackets, never
  bare (MD034).
- Avoid HTML in markdown files.
