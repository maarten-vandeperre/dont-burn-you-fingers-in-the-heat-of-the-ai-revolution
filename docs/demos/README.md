# Demo guides

Six demos on the OpenShift 4.22 AI platform, plus a tour of the UIs and a test checklist. Each
demo takes 5 to 10 minutes and works on its own; all of them use the same running setup.

| Guide | What it covers |
|---|---|
| [Platform tour](00-platform-tour.md) | Every UI in the stack: where it is, how to log in, what to look at first |
| [Test checklist](testing.md) | End-to-end verification, layer by layer, with expected results |
| [1. Models and RAG](01-models-and-rag.md) | MaaS with Gemma and Qwen, Gen AI playground, RAG with LangChain4j, the Camel model router and its OpenAI fallback |
| [2. Mesh security](02-mesh-security.md) | STRICT mTLS, who-can-access-who with AuthorizationPolicies |
| [3. Deployment patterns](03-deployment-patterns.md) | Canary, A/B, blue-green, mirroring, Argo Rollouts |
| [Service mesh manifests](service-mesh.md) | The same mesh demos, file by file: which field to edit and the `oc apply` that makes it live |
| [4. Change data capture](04-change-data-capture.md) | PostgreSQL to Kafka to MongoDB with Debezium |
| [5. Observability](05-observability.md) | One trace across all services, token metrics, dashboard, alerts |
| [6. Developer Hub](06-developer-hub.md) | The platform as a catalog, sign-in with Keycloak, source in GitLab, changing it with templates |
| [8. Trusted software supply chain](08-trusted-software-supply-chain.md) | Signed commit in Dev Spaces (gitsign + Trusted Artifact Signer), pipeline: verify, CI, sign, SBOM, Trusted Profile Analyzer, ACS checks, release, Argo CD |
| [9. Argo Rollouts](09-argo-rollouts.md) | Four strategies standalone: canary, blue-green, blue-green with pre-promotion analysis, canary with post-promotion analysis; Tekton pipeline, Developer Hub day-2 actions and live Argo CD "CD" tab showing per-revision Rollout traffic |
| [10. Connectivity](10-connectivity.md) | Red Hat Service Interconnect (legacy database, no VPN), Service Mesh (pointer to demo 2), Red Hat Connectivity Link (partner API, Dev Portal personas, self-service signup/approval, plan-tiered rate limits) |
| [13. Intelligent assistant](13-developer-lightspeed.md) | The Developer Hub intelligent assistant (formerly Developer Lightspeed) on the platform's own Qwen model (MaaS tenant), MCP tools: deployed OpenShift AI models, catalog overview and relations, linked components and CI/CD/runtime status per component |
| [14. Developer Hub 2.1, agent-ready](14-developer-hub-2.1.md) | The Developer Hub 2.1 release: AI Catalog fed by OpenShift AI (models, model cards, MCP servers, skills, rules, agents), MCP tools from plugins (Kubernetes, Scorecard), the agent-friendly CLI, and the LLM application template with a model picker, TechDocs and Argo CD |
| [15. AI gateways compared](15-ai-gateways.md) | Praxis AI, Red Hat Connectivity Link and OpenShift AI MaaS in front of the same two models: body-based routing and Anthropic ⇄ OpenAI translation (Praxis), API keys, per-tier authorization and token quotas as policies (Connectivity Link), the MaaS CRDs and the Connectivity Link policies they generate, Praxis in front of MaaS for Anthropic clients, Praxis + NeMo Guardrails blocking confidential data and masking personal data, and Connectivity Link + Praxis as one LLM API with a web console (throttling, token limits, API versioning, model routing and aliases, local model vs OpenAI, OpenAI guardrails for coffee / lemons / email addresses, metrics per consumer and model), an MCP gateway through Connectivity Link (one MCP endpoint for two servers, API keys, per-tool authorization, rate limits and metrics), and platform engineering on a shared gateway (gateway defaults vs team policies: atomic, merge, overrides). All configuration as YAML |
| [16. AgentOps](16-agentops.md) | One AI agent (FinOps assistant: PostgreSQL dataset + REST API as MCP tools, LLM and MCP through the demo 15 gateways) with full AgentOps on OpenShift AI: one MLflow trace across agent, LLM calls, MCP tools, database and API (distributed tracing through the MCP gateway), the same trace in Tempo, Prometheus metrics per prompt version, model and tool, gateway metrics per consumer, the MLflow prompt registry (versions, aliases, live promotion), and a judge model (evaluation dataset, built-in and custom LLM judges, code scorers, v1 vs v2, judges on live traces). All configuration as YAML and Python |
| [17. Agent sandboxes](17-agent-sandboxes.md) | Claude Code on a leash in three places, always on the company LLM API of demo 15 (new: an Anthropic endpoint for coding agents): **Kaiden** on the laptop (OpenShell sandbox in Podman, network presets, secret vault), **Dev Spaces** (managed Claude Code settings in the image, key automounted from a Secret, an EgressFirewall per developer namespace), **OpenShell on OpenShift** (Agent Sandbox + OpenShell gateway, per-binary L7 egress policy changed live, Landlock filesystem, the key as a placeholder only the supervisor resolves). Layer by layer: what each one stops and what it doesn't |
| [18. MCP servers](18-mcp-servers.md) | Build an MCP server twice, Python (MCP SDK) and Java (Quarkus, Java 25, Gradle), with coffee shop stock data traced like PostgreSQL queries; publish both in the OpenShift AI MCP registry (MLflow); call them from the Gen AI playground with the local Qwen model; one MLflow trace from the question through the model and the MCP tool to the "database". OpenShift AI 3.6 (3.4: Gen AI studio's MCP server list instead of the registry), `./deploy.sh mcp-servers deploy` sets it all up |
| [Guarded Coffee](../../app/coffee-guardrails/DEMO.md) | NeMo Guardrails (TrustyAI) on the laptop: coffee only, 200 character limits, PII masking, no cappuccino after noon; same config on OpenShift AI |
| [Camel on the laptop](../../app/camel-ai-demo/README.md) | Local Camel demo: one API for Qwen (Podman AI Lab), OpenAI and Anthropic, files, live routes, Kaoto and Hawtio |
| [7. Platform Coffee](07-coffee-shop.md) | One app, every capability: AI ordering, menu releases and chaos in the mesh, CDC audit trail |

Every demo has the same structure:
* **Before you start**: the checks and the browser tabs to open
* **Parts in the UI** (OpenShift AI, OpenShift console, Kiali, Developer Hub, the demo apps) and a
  **part in IntelliJ** (the files to open and what to point at)
* every step as **Do** (what you click or open), **You see** (what appears) and **Say** (the point to make)
* **Prove it from the terminal**, **Reset** and **If something goes wrong**

Open IntelliJ on the repository folder; **Shift twice** opens any file the guides mention by name.

## Preparation (once)

```bash
export HF_TOKEN=hf_...                 # Gemma is gated
export OPENAI_API_KEY=sk-...           # optional, enables "openai" and the fallback
./deploy.sh stack                      # platform, 30 to 45 min
./deploy.sh app all                    # demo apps incl. the coffee shop, about 15 min
./deploy.sh app deploy --rollouts      # only for the Argo Rollouts part of demo 3
./deploy.sh app argorollouts deploy    # only for demo 9 (standalone canary/blue-green tutorial)
./deploy.sh connectivity setup         # only for demo 10 (Service Interconnect, Connectivity Link)
./deploy.sh connectivity legacy && ./deploy.sh connectivity link && ./deploy.sh connectivity partner-api deploy
./deploy.sh lightspeed setup           # only for demo 13 (Developer Lightspeed + MCP tools)
./deploy.sh ai-gateways deploy         # only for demo 15 (Praxis AI + Connectivity Link LLM gateway + console)
./deploy.sh ai-gateways mcp            # only for demo 15, Part G (MCP Gateway operator, preview)
./deploy.sh agentops deploy            # only for demo 16 (needs the two demo 15 lines above)
./deploy.sh agent-sandboxes deploy     # only for demo 17 (needs demo 15's ai-gateways deploy)
./deploy.sh mcp-servers deploy         # only for demo 18 (MCP servers, playground, MLflow traces)
./deploy.sh urls; ./deploy.sh app urls # all URLs
```

One user for everything: **`admin` / `redhatdemo`** (Keycloak sign-in for Developer Hub and
GitLab; GitLab's local admin is `root` with the same password). Override with
`DEMO_ADMIN_USER` / `DEMO_ADMIN_PASSWORD` before installing.

## Five minutes before you present

```bash
./deploy.sh test               # both models answer through MaaS
./deploy.sh app pattern reset  # traffic back to v1
./deploy.sh app probe          # every line starts with OK
./deploy.sh app menu reset     # coffee menu back to v1, no faults
```

Open these tabs: the demo UI, Kiali (Traffic Graph, namespace `ai-demo`), the OpenShift console
(Observe > Traces), Developer Hub, and the OpenShift AI dashboard. Ask one question per model
beforehand: the CPU models take 10 to 60 seconds, and the first call is the slowest.

If something is not ready, `./deploy.sh debug` writes one diagnostics file (no secrets) with
everything needed to find the cause.
