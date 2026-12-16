# CLAUDE.md -- gebit-price-agent-demo

This file lets a new Claude session, also under another Claude account,
continue the EuroCIS price agent showcase. The local auto-memory and the
transcripts of the session that built it (10.11. to 02.12.2026) may be
missing, so treat this file plus the repo docs as the only memory. If an
old auto-memory entry is still loaded and disagrees, this file wins.
It was written on 16.12.2026; everything after 02.12.2026 that is not
recorded here is unknown: ask the owner, never assume a gate passed.
Keep this file current at every milestone (it replaces the local memory).

## Scope

- GEBIT + Solace showcase "Preis- und Aktionsagent mit Freigabe" for
  EuroCIS 2027 (Duesseldorf, 16.-18.02.2027), built on Solace Agent Mesh
  (SAM) 2.542.1 plus a simulated GEBIT POS. Core sentence: "KI schlaegt
  vor. Regeln pruefen. Mensch entscheidet."
- This work is demo IMPLEMENTATION only. GEBIT organises the event; no
  hardware ordering, booth logistics or legal review in plans or chat.
- Use case UC1 (the built part): articles are scanned on `/kasse`; the
  simulated POS raises GEBIT Purchase API events on Solace; SAM runs one
  workflow per event; after `PurchaseTransactionClosed` an evidence agent
  (`fast`) queries the POS, WWS and loyalty APIs, the planner
  (`planning`) writes the AI recommendation; the store manager
  `marktleitung` approves or denies in the SAM inbox (native HITL); on
  approval WWS sets the price action and the next scan costs less;
  `/monitor` shows every step. Details: `README.md` "What happens".
- Six services from one image (`gpos-pos`, `gpos-wws`, `gpos-loyalty`,
  `gpos-engine`, `gpos-gate`, `gpos-ui`), prefix `gpos` everywhere, DB
  `gpos` in Postgres, SAM objects under `mesh/`.

## Status at a glance

Last known state (02.12.2026):

- Lab: UC1 accepted 12.11.2026 on image 0.1.2 (gate verification PASS
  10/10, gate hash `5180e515`, acceptance series 102/102); image 0.1.3
  (UC1-32) rolled out 13.11. with smoke and regression 22/22, gate hash
  unchanged (spec 16.1 Nr. 41). Lab regression after the AKS script
  changes passed 23.11. On 16.12. the six lab Deployments ran 0.1.3.
- AKS: runbook steps A1 to A19 done live on 23.11.2026 (A7 dropped).
  The demo runs on the public name: gate verification 10/10 PASS (second
  run), `scripts/aks-check.sh` 21/21 OK, Grafana behind an IP allowlist,
  static egress IP since 02.12.2026. The cluster has run 24/7 since
  23.11.: the runbook's night stop was never ordered (see open items).
- Deck committed (764aa0a); demo film v3 rendered locally (gitignored).
- Git: last demo commit ef688eb (02.12.2026), pushed.
- Not done: A20 (image 0.1.4), A21 (calibration), every gate from G0-11a
  on (status unknown), the plan scope beyond UC1 (multimodal, more
  triggers, more pages), the real shelf label (ESL) path.

Read on 16.12.2026:

- G0-11a (03.12.), G0-11b and G1 (11.12.) are past and unrecorded.
- G2a is on 18.12.2026 (criteria in runbook 3). The A20/A21 window
  (runbook 0.4: KW52 to KW2) opens 21.12.2026.
- Other sessions changed shared lab infrastructure after 02.12.: commit
  41f613d (03.12.) changed the event-mesh OTel collector
  (`docker-compose.yaml`); SSK and the master data demo used solace-2
  and the lab cluster until 14.12. and were removed again. Check the lab
  before relying on it.

## Document map

Precedence on conflicts (spec header): owner instruction > Gate 0
findings > `UC1-BUILD-SPEC.md` > `IMPLEMENTATION-PLAN.md` > `DESIGN.md`.
For AKS, `AKS-MIGRATION-PLAN.md` is the only source.

- `README.md` (English): setup, operation, layout, ports, the behaviour
  of every script with `TARGET=aks` ("AKS target"). Its paragraph "State
  2026-11-12" and the `gpos-grpc` ingress remark are stale.
- `UC1-BUILD-SPEC.md` (German): binding build spec of UC1; change it
  first, then the code (16.3). Acceptance 13.5, gate runs and fixes 15.1
  to 15.7, open points 16.1, assumptions 16.2. It uses its own
  100-column style and fails the root markdownlint config (about 1180
  known errors): never reflow it; an edit must not add new errors
  (compare the count before and after).
- `RUNBOOK.md` (German): lab and booth operation, scenarios S1 to S8,
  talk track, faults ("Stoerungen"), gate verification, acceptance
  protocol. On AKS the same, with `kaks` instead of `kubectl`.
- `AKS-MIGRATION-PLAN.md` (German): the AKS runbook. 0 target picture
  and paths, 1 preparation, files and `aks.sh` helpers (1.5), 2 build
  A1 to A21, 3 gate checklists, 4 operation (start/stop, node image,
  certificate, fair days, GEBIT deputy guide, L3, faults, rebuild), 5
  teardown, 6 risks, 7 open points.
- `IMPLEMENTATION-PLAN.md` (German): whole plan: triggers TR1 to TR7,
  work packages, gates G0 to G4, tests, questions to Solace and GEBIT
  (10). Stale parts: staffing (two developers plus a third person), AKS
  details older than 17.11. (the plan says so itself in 0.2).
- `DESIGN.md` (German): superseded for UC1, but still the only spec of
  the ESL path (9.5), the later pages (`/etikett`, `/freigabe`, `/foto`,
  `/op`, `/kunde`) and the ESL latency caveat (seconds up to about 20
  minutes; the reason the film avoids "real time"); open decisions 14.2.
  `PROPOSAL.md`: history of 10.11.2026.
- `spikes/g0/results/README.md` (German): Gate 0 grid and findings; one
  report per spike (`G0-nn.md`).
- `research/`, `research/impl/` (English): background research.
- `slides/`: the one architecture deck. `build/notes/` (local, ignored):
  `NEXT-mesh.md`, `WP-*.md`, `vendor-ticket-2-continuation.md`.

## Working agreements with the owner

- Chat in German. README and CLAUDE files in English (80 columns,
  markdownlint clean, ASCII). Runbook, plan and spec stay German in
  their terse style, typographic quotes included: never normalise them.
- The owner works ALONE with Claude: no developers A/B/C, no third
  person. He operates rehearsals and the fair; his deputy is a GEBIT
  contact without Azure access who uses only the public UIs.
- One step or block at a time, each after an explicit go ("Ja, A20
  ausfuehren"). Report the check result, preview the next step (what it
  creates, cost, risk), then wait. Never batch steps unasked.
- Decisions: ask in small, targeted question rounds with a recommended
  option, one decision at a time; mark proposals as proposals; state the
  consequences before acting on a decision.
- Commit only when asked, only on master (no branches, no PRs). If the
  harness put the session in a worktree, push `HEAD:master` and remove
  the branch. Push only after an explicit "Ja, pushen", with
  `git -c http.postBuffer=524288000 push origin master`. Amend only
  unpushed commits. Commit messages end with the Co-Authored-By line.
- Stage by path only, never `git add -A` or `commit -a`; never include
  uncommitted changes of other sessions (check `git status` first).
- Substantive work: independent adversarial review, then verify the
  result yourself (tests, render, pods, URLs) and check it against the
  recorded owner decisions before acting on it. Workflow and subagent
  prompts must state the task in full. Report honestly what is
  unverified; mark claims [V] verified or [A] assumption.
- Keep generators, logs and evidence under `build/` (gitignored), never
  only in the scratchpad: on 25.11. the A19 logs and the deck generator
  were lost with a wiped scratchpad.
- After tests or captures leave the demo in its start state
  (`make demo-reset`, on AKS `TARGET=aks make demo-reset`).
- Claude never: performs browser logins or types passwords (the owner
  runs `az login`, `sam auth login`, the `marktleitung` login); runs
  `sudo` (give the owner the command, for example for `/etc/hosts`);
  sends messages to GEBIT or Solace (drafts only); deletes lab or Azure
  objects without an explicit owner request in chat.

## Verification before commit

Run what the change touches, from this folder unless noted:

- Always: `env -u TARGET scripts/check_hygiene.sh`, and from the repo
  root `npx --yes markdownlint-cli <changed .md files>` (the root
  `.markdownlint.json` only applies there; all docs except the spec
  must stay at 0 errors), plus a diff scan for person names, e-mails,
  IPs, Azure IDs, ACR and Key Vault names.
- `app/` or `scripts/`: `env -u TARGET make test`, and for AKS-aware
  scripts also `TARGET=aks make test`.
- `k8s/`: the lab render must stay byte-identical:
  `kubectl kustomize k8s/overlays/lab` against
  `k8s/overlays/lab/expected-render.yaml`.
- `infra/aks/aks.sh`: `bash -n` and `zsh -n`. Broker Terraform:
  `tfa validate`.
- After every mesh apply: `scripts/check_hygiene.sh --platform` (lab) or
  `TARGET=aks scripts/check_hygiene.sh --platform`.

## Owner decisions that still hold

Demo:

- Principles (10.11.): click-only approval; framing "Abschriften gegen
  Ladenhueter, Ueberbestand und Saisonreste, immer mit menschlicher
  Freigabe" (plan 1.1), never "Dynamic Pricing"; reset per visit; one
  SAM run per till event; MHD scenario dropped.
- Binding constraints (10.11.): POS simulator with virtual scans as SAM
  triggers; monitor UI; SAM notifications, HITL, workflows, agents AND
  multimodal; GEBIT message format; GEBIT-style APIs over gRPC exposed
  as endpoints; simulated loyalty service; data in Postgres; AKS at the
  fair, the lab for development.
- The LLM key lives only in the SAM model configuration (11.11.); demo
  services, workflows, `tool_config`, demo `.env` files and demo k8s
  Secrets never hold it. Agents use the aliases `fast` and `planning`.
- Two AI stages in UC1 (12.11.): evidence agent on `fast` (Haiku 4.5),
  planner on `planning`, set to Sonnet 5 lab-wide on 12.11. The chart
  seed is insert-only, so check the live AKS alias via the platform API.
- Latency targets (13.11., spec 16.1 Nr. 38): A4 p50 <= 18 s, p90 <= 24
  s; A4b p50 <= 12 s, p90 <= 18 s. Evidence limits (Nr. 41): numbers up
  to 160 characters, evidence up to 800 bytes.
- Publication (17.11.): GEBIT approved in writing; our own docs and code
  are public. The approval also covers the descriptor sets as a Secret
  in Azure and public gRPC reflection (19.11.). GEBIT files themselves
  never go into git.
- Film (16./25.11.): English, Kokoro voice; scenarios numbered 1 to 4
  (demo S1, S3, S7, S8), never the demo ids; the customer learns of a
  price change through the shelf label and the till; the showcase will
  use REAL electronic shelf labels that switch price on approval.

AKS (17.-23.11. and 02.12.):

- One cluster `aks-eurocis`, one node `Standard_D8ps_v6` (arm64), Free
  tier, no HA, Kubernetes 1.36.5, region `germanywestcentral`, existing
  subscription (selection in runbook 1.2), Contributor only (no role
  assignments, no locks).
- Exactly two resource groups: `gebit-showcase` and the node RG
  `gebit-showcase-nodes`. Tags `Owner` (always the owner) and `Created
  Date` (dd.mm.yyyy) are required by a deny policy; docs use `OWNER_TAG`.
- One public name `eurocis-showcase.germanywestcentral.cloudapp.azure.com`
  with path routing: SAM at `/`, Keycloak at `/auth` (only the
  `solace-lab` realm paths; master and admin only via port-forward
  18081), gpos paths, gRPC by service path. Public for everyone;
  `/kasse` and `/monitor` without login.
- Traefik v3.7.19 (chart 42.4.1) with the NGINX provider; Traefik
  patches allowed during the freeze. cert-manager v1.21.3, Let's Encrypt
  HTTP-01, ZeroSSL as fallback. Monitoring as in the lab; Grafana under
  `/grafana/` only for an IP allowlist (23.11.).
- Broker 10.26.0.9219 LTS on AKS; the lab broker stays 10.25.0.208 for
  the fair (a later upgrade is runbook 7.5, open).
- All three gRPC services public with all RPCs, also the anonymous write
  RPCs, reflection on, 60 calls per minute and IP; gRPC health internal.
- The lab LiteLLM key is reused on AKS (19.11.); Traefik rate limits
  stay. Lab and AKS draw from the same proxy budget.
- No Kyverno, no admission policies, no trust-manager, no Entra, no
  budget alarm, no Defender. Local accounts on, API server open, admin
  kubeconfig in its own file. ACR token read-only until 28.02.2027.
- No maintenance window (A7 dropped 23.11.); node OS channel `None`;
  manual node image refresh, last on 26.01.2027.
- Keycloak brute-force protection off; public account console accepted
  (23.11., runbook 7.7 and 7.8). Contributor-group risk accepted.
- Static egress IP `pip-aks-egress` (02.12.) for GEBIT's IPv4 allowlist.

Superseded, do not reintroduce: WireGuard or private access, two nodes,
ingress-nginx on AKS, broker 10.26.10 (edge) or 10.25.0.208 on AKS, a
dedicated fair LLM key with limits, the private repo and git exclude
(O8), the third person (O9), the tablet as main approval path, the
"schematic" shelf label in the film, a maintenance window.

## Environments

Lab (development, the L3 fallback):

- Rancher Desktop k3s, context `rancher-desktop`, one arm64 node.
  Namespace `gpos-demo` (six Deployments, image 0.1.3 from
  `registry.solace.lab`), SAM 2.542.1 in `sam-solace-lab` (Helm release
  `agent-mesh`, chart 2.3.10), broker `solace-1` and the host container
  `postgres` (DB `gpos`) in Docker.
- URLs: `https://gpos.solace.lab/kasse`, `/monitor`,
  `https://sam.solace.lab` (inbox as `marktleitung`). gRPC hosts
  `gpos-grpc`, `gpos-wws-grpc`, `gpos-loyalty-grpc` (`.solace.lab`) via
  `/etc/hosts`; lab CA in `build/lab-ca.crt`.
- Tills: 01 booth (e2e, acceptance), 98 probe (gate verification), 99
  smoke. The lab login: the owner runs
  `~/.local/bin/sam auth login solace-lab --url https://sam.solace.lab`
  as `sam_admin` in a visible terminal (about 90 s for the browser).

Lab and AKS in the shell:

- Lab commands run in a plain shell with
  `env -u TARGET -u SAM_ENV_FILE -u SAM_URL -u SAM_HOME`; a leftover
  `TARGET` or `SAM_ENV_FILE` aborts them (`scripts/lib.sh`). AKS
  commands run only with `TARGET=aks` or inside `aks_sam`/`aks_kc`.
  Never run a lab script inside `aks_sam`.
- Owner terminals source the helpers once, from the repo root:
  `. gebit-price-agent-demo/infra/aks/aks.sh` (it aborts elsewhere).
  Claude's shell keeps no functions between calls, so every AKS call is
  one subshell from the repo root, for example
  `zsh -c '. gebit-price-agent-demo/infra/aks/aks.sh || exit 1;`
  `aks_guard || exit 1; kaks get pods -A'` (one line).
- The helpers (runbook 1.5): `kaks`/`haks` (kubectl and helm on
  `~/.kube/aks-eurocis.yaml`, context `aks-eurocis-admin`), `aks_sam`,
  `aks_kc`, `aks_guard`, `lab_guard`, `kv`, `aks_ips`, `sam_helm`,
  `tfa`, `semp`, the TLS, Grafana and stop/start helpers.
- Many scripts and make targets accept `TARGET=aks` and then read
  `gebit-price-agent-demo/.env.aks` only; lab-only targets (build, push,
  k8s-up, manifests, demo-up, test-db, test-gebit, test-int) refuse it
  (README "AKS target").
- `.env.aks` (template `infra/aks/env.aks.example`): `AKS_ACR`, `AKS_KV`
  (only here; docs write `$AKS_ACR`, `$AKS_KV`), `OWNER_TAG`,
  `CREATED_DATE`, optional `ACME_EAB_*` and `GRAFANA_ALLOW`,
  `GPOS_VERSION`, `SAM_URL`, `SAM_HOME`, `AKS_KUBECONFIG`,
  `KUBE_CONTEXT`, the `*_KV` secret names, `PG_MODE=kubectl`,
  `E2E_CA_FILE=system`. No secret values.
- Port-forwards: 18080 SEMP, 18081 Keycloak admin, 18082 Traefik
  dashboard (Mac port 8080 is the LAB broker). Grafana also via
  port-forward, or `/grafana/` from an allowlisted IP.
- Public paths and limits: runbook 0.2. Fair day routine: runbook 4.4.

Owner login recipes (the owner types; Claude never sees a value):

- AKS SAM: `kv kc-user-sam-admin | pbcopy`, then
  `aks_sam sam auth login solace-lab --url "https://$FQDN"`. The token
  lasts 1 h; with `-m mesh/manifest.yaml` the CLI refreshes it.
- Inbox: `kv kc-user-marktleitung | pbcopy`, then log in as
  `marktleitung` in a private browser window. Grafana: `kv grafana-admin
  | pbcopy`. Afterwards clear the clipboard: `pbcopy </dev/null`.
- After every rebuild log in once as `marktleitung` (see pitfalls).

Mesh deploy and gate:

- `[TARGET=aks] scripts/install.sh mesh` applies RBAC, connectors,
  agents and workflows, then runs the gate verification on probe till 98
  (about 11 min; approve 3, deny 5, timeout 2). The owner must act in
  the `marktleitung` inbox during the run. The booth entrypoint is
  created only on PASS (`--no-booth` stops after the gate). Records:
  `build/gate-verified`, `build/aks/gate-verified`.
- Entrypoints: `gpos-booth-events` (r1/r3/r4, till 01),
  `gpos-probe-events` (p1/p3/p4, till 98, stays deployed),
  `developer-mcp` under `/gw/dev` (OIDC, 401 without a token).

GEBIT allowlist and egress:

- GEBIT opens its cluster environments for the showcase by IPv4 /32
  allowlist. Proposed to them on 02.12.: the owner's workstation egress
  (valid only on the owner's VPN line, which the lab Mac also uses) and
  the AKS egress `pip-aks-egress`. Claude's first text that day carried
  an AKS address that was replaced the same day: ask which version the
  owner sent. Never the ingress IP, fair WLAN or 5G. GEBIT access may
  bring real GEBIT APIs or ESL integration into scope (pickup step 3).
- IP values never go into git, docs or argv. Give one in chat only when
  the owner asks (as on 02.12. for GEBIT). The register lives in
  `~/.config/eurocis-aks/` (`egress-ip`, `ingress-ip`, `ip-history`).
  `aks_ips` compares and records them and PRINTS the values: Claude
  masks its output, for example
  `aks_ips 2>&1 | sed -E 's/([0-9]{1,3}\.){3}[0-9]{1,3}/<ip>/g'`.
- A rebuild keeps the egress IP only by parking it in `gebit-showcase`
  with `az resource move` and moving it back after A3 (runbook 4.7);
  this is UNTESTED.

## Video and deck

- Deck: `slides/EuroCIS - Preisagent auf AKS (Architektur).pptx` (3
  slides on the Solace template: Azure infrastructure and network,
  components, demo scenario with AKS gate medians). Exactly one deck per
  demo, ASCII file name. Edit format-preserving with python-pptx (the
  layout comes from the second slide master: copy the reference slide's
  layout), render via soffice to PDF, then `pdftopng` (the installed
  `pdftoppm` has no `-png`), and show the renders to the owner before
  committing.
- Film sources are gitignored, in `build/video/brag-output/`: v3, 3:16,
  47.5 MB `brag.mp4` (too large for an artifact, no share link),
  `brag-plan.md` (sections v3 and v2 first: changes and known
  simplifications), `generator/` (`build.py` plus scene files and
  `template.html`), `composition/` (`script.txt`, voiceover, music,
  GEBIT logo). Older cuts in `brag-output-v1/` and `brag-output-v2/`,
  captures in `build/video/shots/`.
- Re-cut technique: music 120.19 bpm in 10-bar blocks (inserted scenes
  shift later ones by `DELTA = 2 x 19.9924 s`); TTS spelling "Ghebit";
  voice clips loudnorm I=-16 TP=-1.5; the generator's forbid regions
  keep overlays off the UI captures; GSAP `fromTo` renders its start
  state at build time, so travelling dots use `tl.set` plus `tl.to`.
- Rules: real product UI and fictional data only; every narrated claim
  backed by a screen; GEBIT logo only as supplied by the owner and never
  in git; no claim the owner has not approved. Tooling: plugin skills
  `sam-product-video` and `brag`, Hyperframes via npx, Kokoro TTS,
  ffmpeg; another account may lack the plugins.
- Open questions to the owner: (a) do the real labels have a red
  channel? (b) may the headline say "real time"? (c) should "Closing the
  loop" show approval -> WWS -> `PriceChangeApplied` (the real order)?
  Open GEBIT approvals: the name and wordmark, the article "GEBIT Ente"
  and the GEBIT proto type names visible in Activities. Checklist before
  publishing: lab accounts and EARLY ACCESS badges visible, synthetic
  voice, music credit (in the outro), loudness -13.3 LUFS.

## Open items and next steps

Gates (plan 0.3, runbook 3; status after 02.12.2026 UNKNOWN, ask):

- G0-11a (03.12.2026): SAM on AKS with LLM, vision probe, pod restart.
  The text probe answered OK in A17; vision probe and restart unknown.
  The restart check was defined for before the demo install: ask how to
  prove it now (restart outside fair hours plus reset) or waive it.
- G0-11b (11.12.2026): HITL and gRPC over the one name. The gate
  verification (A19) and the NetworkPolicy check (A18) passed 23.11.;
  the rest of the checklist is unknown.
- G1 (11.12.2026, plan): vertical slice in the lab; unknown.
- G2a (18.12.2026): name, certificate, one IP, RTT (runbook 3); the plan
  also lists loyalty card and photo triggers in the lab.
- G2b 15.01.2027, G3 22.01.2027 (24-h run 18./19.01.), G4 and freeze
  05.02.2027, rehearsal days 28.01., 29.01., 03.02.2027, fair
  16.-18.02.2027, teardown of GEBIT material by 20.02.2027.

Build:

- A20: image 0.1.4 with one reflection endpoint for all three gRPC
  services (runbook A20). App code not started:
  `app/gposdemo/common/grpcutil.py` must read the scope, plus tests,
  smoke and version 0.1.4. The AKS overlay and `scripts/tests/test_k8s.py`
  already carry `GPOS_GRPC_REFLECTION_SCOPE=all`. Needs the lab first
  (build and push to the lab registry, a separate lab commit for
  `newTag` plus the pin in `test_k8s.py`, lab smoke and e2e), then
  `az acr login` and a push from the Rancher Desktop daemon. Until then
  only `gpos-pos` answers reflection; WWS and loyalty need
  `-protoset build/descriptors/showcase.pb` (`make protos`).
- A21: calibrate e2e, reset time and rate limits on AKS. Not started.
  Baseline, AKS gate medians on probe till 98 (23.11.): closed to
  evidence 4.7 s, evidence to recommendation 12.6 s, recommendation to
  request 3.4 s, closed to request 20.5 s, approval to price 0.15 s,
  timeout 126 s. If the API query count keeps varying, fix the
  evidence agent prompt.
- Scope beyond UC1: UC1 has no multimodal step (spec 15, item 20),
  although multimodal is a binding owner constraint; the plan's photo
  trigger TR3, loyalty card TR5 and the other triggers, the pages
  `/kunde`, `/freigabe`, `/foto`, `/op`, `/etikett` and the real ESL
  path with label ack are not built. Ask the owner what belongs in the
  fair scope before the freeze. Gate 0 G0-05: image description works
  only in an agent node, not in a workflow tool node; real product
  photos are still missing. Capacity: the one AKS node was at about
  88 % of its CPU requests after A18; check `kaks describe node` before
  scoping new services (more nodes or a bigger SKU need an owner yes).
- Real shelf labels: the owner said real ESLs will switch price on
  approval. The plan has e-paper labels only as a "Soll" item (ESP32
  over MQTT on VPN `default`, `DESIGN.md` 9.5); the real ESL type, its
  interface, the label ack and MQTT on the AKS broker are open.
- Untested: the egress IP move of runbook 4.7 (test before the G3
  drill; if it fails, GEBIT needs a new address).

Owner decisions pending:

- Runbook 7.1 (public paths `/freigabe`, `/foto`, `/op`, `/etikett`
  before G2b), 7.2 (keep L3?), 7.3 (G3 rebuild criterion or stop/start
  proof), 7.4 (teardown or handover to GEBIT), 7.5 (lab broker
  upgrade), 7.6 (lab key limits on fair days).
- Spec 16.1: Nr. 8 to 21 (among them HITL timeout length, consent for
  the name "GEBIT Ente", inbox hygiene, talk track approval), 31, 32,
  34, 37 undecided; Nr. 22 to 30 and 35 still open.
- Continuation of Solace ticket 2 (planner loop through SAM internal
  tools, spec 16.1 Nr. 40): draft in
  `build/notes/vendor-ticket-2-continuation.md`; the owner sends it.
  The B2/B3 question to Solace (gate on a workflow tool node never
  pauses) is also unanswered.
- The video questions above; the reply to GEBIT's allowlist request.
- Night stop: the runbook (0.1, 4.1, 4.4) plans `aks_stop` in the
  evening and `aks_start` in the morning until 04.02.2027, but the owner
  never ordered it (about 300-340 EUR per month 24/7, 145-185 with it).
  Never run `aks_stop` or `aks_start` without an explicit owner request
  (`aks_stop` refuses 05.-18.02.).
- The agent-mesh-deployment lab scripts have no own AKS guard;
  `aks_sam` blocks them by file name only (raised 19.11., undecided).

Scheduled operation:

- Certificate: renew by hand between 11.01. and 21.01.2027 (runbook
  4.3); the automatic renewal would hit 22.01.2027, the G3 day. The prod
  certificate is valid until 21.02.2027; G4 checks notAfter (runbook 3).
  [A] Let's Encrypt plans shorter default lifetimes from 10.02.2027.
- Node image refresh by hand, last on Tue 26.01.2027 (runbook 4.2).
- ACR pull token expires 28.02.2027.

Documentation hygiene:

- README "State 2026-11-12" paragraph is stale; the IMPLEMENTATION-PLAN
  staffing model is obsolete; runbook 0.1/4.1/4.4 should say the night
  stop is optional; `spikes/g0/results/README.md` "Laufende
  Lab-Ressourcen" still lists spike objects removed on 13.11.

## Safety rules

- Never `sam config apply --prune` (deletes other demos' objects;
  `scripts/lib.sh` refuses it). Delete SAM objects one by one via REST.
- Never touch `~/.kube/config` for AKS: no `export KUBECONFIG`, no
  `use-context`, no `az aks get-credentials` without `--file`. AKS only
  via `kaks`, `haks`, `aks_sam`, `aks_kc` or `TARGET=aks` scripts. Lab
  by hand with `--context rancher-desktop`, lab scripts after
  `lab_guard`.
- Never run sam against the AKS URL outside `aks_sam` or `TARGET=aks`
  scripts (`HOME=$SAM_HOME`): `sam config plan/apply --url X` uses the
  cached token of the manifest's target name without checking X, so a
  lab token could go to the public name. Never export
  `SAM_PLATFORM_TOKEN`.
- Never run agent-mesh-deployment `start.sh` or `stop.sh` against AKS.
  event-mesh-deployment `start.sh` only on an explicit owner request;
  its `stop.sh`, compose down or pull and any prune destroy the broker
  DBs (they live in the container layer).
- Lab cleanup bans: never `docker container prune`, `docker volume
  prune -a`, `docker image prune`, registry `--delete-untagged`, `rm
  -rf` on shell variables; delete images one by one.
- Secrets only through pipes, stdin or file descriptors from the Key
  Vault (`kv NAME | ...`); never in argv, on screen, under `set -x`, in
  chat, logs or files. Secret scans print file and line only.
- `sam_helm` refuses `--dry-run`, `--debug`, `-o` and `--reuse-values`:
  a dry run prints the hook Secret `sam-doctor` with the LLM key. `tfa`
  refuses `-json`, `-out`, `state pull`, `console`.
- GEBIT vendor material (kept outside the repo: descriptor sets, API
  docs, sample events, mail) never goes into the repo, images or the ACR
  and is never quoted verbatim; on AKS only as Secret
  `gpos-gebit-descriptors`, deleted after the fair (runbook 5).
- Never `az group delete -n gebit-showcase`; never flags that need role
  assignments (`--attach-acr`, `--enable-azure-rbac`); never switch the
  node OS channel back to `SecurityPatch` or `NodeImage`.
- Never `grafana_allow` from the booth, fair WLAN or 5G (shared NAT or
  CGNAT would open Grafana to strangers).
- No gwe/awe/str restarts unless unavoidable, never with an open
  approval, never during fair hours (a restarted awe kills the run and
  orphans the request; reset afterwards). Never touch other demos.
- Changes to shared lab infrastructure (Helm values, statefulsets, other
  repos) need an explicit owner yes. Never work around the Claude Code
  auto-mode classifier; ask the owner instead.

## Known platform facts and pitfalls

SAM 2.542.1 (lab and AKS):

- Workflow HIL needs `SAM_FEATURE_WORKFLOW_HIL_PAUSE_RESUME` and
  `SAM_FEATURE_WORKFLOW_TOOL_APPROVAL_ENFORCEMENT` both "true"
  (`agent-mesh-deployment/local-k8s-values.yaml`); check
  `GET /api/v1/config/features`.
- Approval = variant B1: an agent node calls the gated `apply_price`
  (gate on the MCP connector `values.hil`). A gate on a workflow tool
  node (B2/B3) never pauses on platform workflows.
- On denial and timeout SAM hands the agent `status: "error"` with the
  texts "Tool call denied by user." and "Tool approval timed out after 2
  minutes."; map by message (engine rules R5m, R3a, R7m), never trust
  the model's status. `apply_price` is idempotent and checks the run.
- Event runs get the run identity's roles only after that user logged
  in to the WebUI once: after every rebuild log in as `marktleitung`.
- `notify_user` in a workflow: `tools: [{tool_type: builtin-group,
  group_name: notification_tools}]`; needs scope `notify:_:send`.
- Every agent gets `builtin_artifact_tools` and `data_analysis`; exclude
  all 12 tools via `toolsetExcludedTools` WITH both toolsets listed (an
  empty `toolsets` drops the exclusions silently). SAM appends its own
  output-artifact instruction: never describe that format in a prompt.
- Sonnet planner sometimes loops on `_continue_generation`; fix is node
  `timeout: 30s` plus `retry_strategy: {limit: 1, retry_policy: Always,
  backoff: {duration: 1s}}`. Attempt 0 is not cancelled; no INFO log;
  prove retries in the WebUI DB table `task_events`.
- `sam config plan` validates nothing and unknown keys are ignored:
  prove by apply plus a test run. A change under `mesh/connectors`,
  `mesh/agents` or `mesh/workflows` (and `mesh/fallback` with F2;
  `GATE_HASH_DIRS` in `scripts/opslib.py`) changes the gate hash and
  needs a new gate verification (about 11 min).
- An undeclared top-level payload field empties the workflow input;
  make optional fields nullable. SAM re-serializes payloads (compact,
  sorted keys): hash only canonical JSON.
- MCP results: one-line text content, total up to 1800 B, text up to
  1500 B (over 2048 B becomes an artifact).
- Entrypoint queues have no TTL; removing or renaming a rule leaves an
  orphan queue (delete via SEMP, `scripts/broker.sh orphans`); deleting
  a whole entrypoint removes its queues. R1 uses own queue
  `gpos-booth-r1` (max TTL 20 s).
- After a Helm upgrade restart gwe first, then str and awe. Claude 5
  models reject `temperature`/`top_p`.
- Budgets: `provision.sh` prices the models (`set-pricing.sh`, cd08a17;
  ran on AKS in A17; lab state unverified [A]). Once models are priced,
  a used-up SAM token budget refuses every entrypoint event (JSON-RPC
  -32029). The shared LiteLLM key has a hard proxy budget (HTTP 429);
  reasoning and coding aliases are denied, so `provision.sh` shows
  models WARN (external, known). Check both budgets before A21,
  rehearsals and fair days.
- Bundled SeaweedFS needs 2 CPU / 2Gi; at 500m/512Mi every artifact
  save failed ("list S3 objects ... deadline exceeded").

sam CLI 2.542.1:

- The OAuth cache lives only under `$HOME/Library/Application
  Support/sam/auth/`; `SAM_HOME` and `--sam-home` do not move it. AKS
  calls therefore run with `HOME=$SAM_HOME`
  (`~/.config/eurocis-aks/sam`) via `aks_sam` or `TARGET=aks` scripts.
- `sam api` and `sam task send` attach the token only with a manifest
  (`-m mesh/manifest.yaml`); `--url` or `--target` alone send none
  (401). Tokens last 1 h; `-m` refreshes them via the refresh token.
- In scripts: `bash -c 'source scripts/lib.sh; sam_login; ...'`;
  `scripts/lib.sh` is bash-only.

AKS, Azure, Traefik, TLS:

- Verify the egress IP with an external IP echo from a pod (runbook A5):
  Cilium short-circuits the own LB IP, so an in-cluster probe of `$FQDN`
  shows the pod IP. The hairpin itself works (no CoreDNS override).
- `cloudapp.azure.com` is not on the Public Suffix List: all such names
  share one Let's Encrypt rate bucket. Test on staging first, keep the
  KV backup (`tls_backup`), ZeroSSL only on `rateLimited`.
- Cluster delete removes the node RG with both IPs; the DNS label is
  then free for anyone. Create the PIP first, reference it only via
  `azure-pip-name`, never set `azure-dns-label-name`.
- `az aks get-credentials --admin` always appends `-admin` to the
  context. Key Vault policy changes need a moment (Forbidden first).
- Traefik needs `readTimeout: 3600s`, LB idle timeout 30, its own
  IngressClass `nginx` and request buffering for body limits. No
  entrypoint-wide redirect on `web` (HTTP-01 needs port 80); each
  Ingress redirects with ssl-redirect (308). Recheck the Traefik digest
  before any patch (upstream rebuilt v3.7.19 on 19.11.).
- `az login` may print an error for an unrelated expired tenant and
  wait at the subscription prompt: press Enter.
- Keycloak restarts twice on its first start (DB not ready): harmless.
- A gate FAIL caused only by the agent's API query count (model
  variance) is re-run unchanged once (runbook A19).

Lab (Rancher Desktop):

- Plain `docker` fails: use `DOCKER_HOST=unix://$HOME/.rd/docker.sock`.
- Container states change through other sessions: check
  `docker ps -a` (with that `DOCKER_HOST`) and ask before starting or
  stopping anything. On 16.12. only `otel-collector` was exited.
- After Mac sleep the port forwards die: `~/.rd/bin/rdctl shutdown`,
  relaunch, then `docker start` the compose containers. The host
  container `postgres` stays stopped after restarts: start it, then
  WAIT (gpos pods recover in about 5 min; do not restart pods).
- From pods the lab broker is `tcp://host.docker.internal:55557`; the
  Python SMF payload must be a `bytearray`.
- Failure modes seen before, each with a known fix in the old memory;
  describe the symptom to the owner and agree the fix first: clock jump
  after sleep (TLS errors everywhere; recovery has destructive steps),
  "Broken" VM after a reboot (stale `vz.pid` and sockets), stale
  external IP after a network change, a container up but without
  network after a failed start (reconnect with `docker network
  connect`, never recreate), Prometheus WAL replay killed by its startup
  probe. Loki keeps logs only 7 days: export incident logs at once.

## State outside git

On the same Mac user these all still exist; on another machine bring
them over through a secure channel (never through git or chat):

- Env files (gitignored; keep them mode 600):
  `gebit-price-agent-demo/.env`, `gebit-price-agent-demo/.env.aks`,
  `agent-mesh-deployment/.env`, `agent-mesh-deployment/.env.aks` (LLM
  key, OIDC client secret).
- AKS access and state: `~/.kube/aks-eurocis.yaml` (or re-fetch with
  `az aks get-credentials --admin --file`), `~/.config/eurocis-aks/`
  (IP register, `lab-env.sha` fingerprint of the lab env, AKS sam login
  cache; `last-stop` appears only after a first `aks_stop`),
  `infra/aks/broker/terraform.tfstate` (client passwords).
- Rendered secrets: `mesh/.rendered/`, `mesh/.rendered/aks/` and the
  spike `.rendered/` folders under `spikes/g0*`.
- Local evidence: `build/` (`gate-verified`, `build/aks/gate-verified`,
  e2e logs, `lab-ca.crt`, `notes/`, `video/`,
  `descriptors/showcase.pb` from `make protos`).
- Vendor and product material: the GEBIT folder outside the repo,
  `~/.local/bin/sam`, `~/.local/share/sam/charts/solace-agent-mesh-2.3.10`,
  the SAM offline package (path in `agent-mesh-deployment/.env`).
- Lab login cache `~/Library/Application Support/sam/auth/`, the
  `/etc/hosts` lines for the gpos hosts, `.venv` (Python 3.13).
- Azure: Key Vault `$AKS_KV` (generated passwords, ACR token, TLS
  backup), ACR `$AKS_ACR`, the cluster. Only the owner has access.
- Claude side: auto-memory and transcripts under
  `~/.claude/projects/<repo-slug>/` of the old account; the video
  plugins under `~/.claude/plugins/`; Hyperframes caches and the Kokoro
  TTS venv under `~/.cache/hyperframes/tts/`.

## Next session pickup

1. Read this file, then README "AKS target", runbook sections 0, 1.5,
   1.6, 3 and 7, and `git log --oneline -- gebit-price-agent-demo`.
2. Ask the owner (in German), in this order: G2a on 18.12.2026, is it
   still on and which criteria are open? What became of G0-11a, G0-11b
   and G1? Then the GEBIT allowlist reply, video feedback, any change on
   AKS or the lab since 02.12. Record the answers here.
3. Ask which scope beyond UC1 is still wanted before the freeze
   (multimodal, further triggers, pages, real ESL, GEBIT APIs) and get a
   priority order; plan with the owner as the only person.
4. Read-only health check, only after his go: lab `make status` and
   `make smoke` (after `lab_guard`, in a plain shell); AKS in one
   subshell with `aks_guard`, `aks_ips` (masked, see above),
   `scripts/aks-check.sh` (from the owner's allowlisted network with
   `AKS_CHECK_GRAFANA=frei`) and `TARGET=aks make smoke`. Needs the
   owner's `az login` and, for SAM calls, his login in the AKS home.
5. Then propose the next step (A20 from 21.12., then A21) and wait for
   "Ja, ... ausfuehren". One step at a time.
6. Before any commit: the checks under "Verification before commit",
   stage by path; push only after "Ja, pushen". Update this file in the
   same commit.
