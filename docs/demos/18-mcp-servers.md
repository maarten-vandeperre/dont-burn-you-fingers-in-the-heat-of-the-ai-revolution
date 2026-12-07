# Demo 18: build an MCP server, register it in OpenShift AI, use it from the Gen AI playground

**The story:** your teams want their AI assistants to use *your* data: stock levels, orders,
tickets. The Model Context Protocol (MCP) is the standard way to offer that: a small server with
"tools" any MCP-capable agent can call. This demo builds the same MCP server twice, in **Python**
(official MCP SDK) and in **Java** (Quarkus, Java 25, Gradle), publishes both in the **MCP registry
of OpenShift AI**, lets a **local model on OpenShift AI** (Qwen3 0.6B, on CPU, through MaaS) call
them from the **Gen AI playground**, and shows every step of every answer as **one trace in
MLflow**: playground → model → MCP tool → database query.

The data is the stock of the coffee shop chain of [demo 7](07-coffee-shop.md) (four shops, beans,
milk, cups, syrup). It is hard-coded in both servers, but each read goes through a repository that
behaves and is traced like a PostgreSQL query: SQL text, `db.*` attributes, returned rows, 40-250 ms
latency. In the trace it is indistinguishable from a real database call.

```
  OpenShift AI 3.6                                        namespace coffee-mcp (this demo)
 ┌───────────────────────────────────────────────┐      ┌──────────────────────────────────────────┐
 │ Gen AI studio > Playground (project ai-tenants)│      │ coffee-stock-mcp-python  (MCP SDK)        │
 │   OGX server ── chat ──▶ MaaS ──▶ qwen3-0-6b   │ MCP  │ coffee-stock-mcp-java    (Quarkus)        │
 │       └── tools/call  + traceparent ──────────────────▶│   list_shops / get_stock / find_low_stock │
 │                                                │      │   └─ SELECT ... FROM inventory (traced)   │
 │ MLflow (workspace ai-tenants)                  │      │                                          │
 │   MCP registry: com.coffeeshop/stock-python    │      │ mcp-traces collector ──▶ MLflow           │
 │                 com.coffeeshop/stock-java      │◀──────── (OGX + both servers)  └─▶ Tempo        │
 │   Traces: experiment gen-ai-playground         │      └──────────────────────────────────────────┘
 └───────────────────────────────────────────────┘
```

| Component | What it is | Support |
|---|---|---|
| Gen AI studio playground (OGX; Llama Stack on 3.4) | chat with a model plus MCP tools, per project | OpenShift AI 3.6.0 early access (`beta` channel); 3.4 |
| MLflow MCP registry (3.4: Gen AI studio's MCP server ConfigMap) | MCP servers with versions, server.json, tools, access endpoints; one registry per MLflow workspace (= project) | OpenShift AI 3.6.0 early access |
| MLflow tracing | traces over OTLP, with span types (CHAT_MODEL, TOOL, RETRIEVER) | OpenShift AI 3.6 |
| MaaS + vLLM CPU | the local model `qwen3-0-6b` (tool calling: hermes parser) | see [demo 1](01-models-and-rag.md) |
| `quarkus-mcp-server-http` 2.1 | Quarkiverse MCP server extension | community (Quarkiverse) |
| MCP Python SDK 1.30 (FastMCP) | the official MCP SDK | community (MCP project) |
| The two servers, collector, script | ~400 lines of demo code | demo code |

**Duration:** 20 minutes (A 5, B 3, C 7, D 5).

---

## Before you start

1. Installed: `./deploy.sh stack`. Best on **OpenShift AI 3.6** (fresh cluster:
   `./deploy.sh stack --rhoai-version 3.6`; existing 3.4 stack: `./deploy.sh switch-rhoai --to 3.6`):
   MLflow with the MCP registry, MaaS with the two local models, and a ready-made playground in
   project `ai-tenants`. **On 3.4 it works too**, with two differences the script handles itself
   (see "On OpenShift AI 3.4" below).
2. **Straight to the demo state** (builds both servers on the cluster, ~10-15 min the first time):

   ```bash
   ./deploy.sh mcp-servers deploy     # servers, collector, MLflow experiment, registry, sample traces
   ./deploy.sh mcp-servers test       # every check the demo relies on
   ./deploy.sh mcp-servers urls
   ```

   Re-running `deploy` is safe and fast (images are built once; `./deploy.sh mcp-servers build`
   rebuilds them after a code change).
3. Open in tabs: the OpenShift AI dashboard (Gen AI studio), MLflow's **MCP Registry** and its
   **Traces** of experiment `gen-ai-playground` (workspace **ai-tenants**; `./deploy.sh mcp-servers
   urls` prints both links), and this repo in your IDE at `stack/mcp-servers/`.

---

## Part A: the MCP server, twice (5 min)

**Show** `stack/mcp-servers/python/server.py`:

* `FastMCP("coffee-stock", stateless_http=True, json_response=True)`: Streamable HTTP at `/mcp`,
  stateless, so it scales like any web service.
* Three tools, each a decorated function with a docstring: `list_shops`, `get_stock(shop, product?)`,
  `find_low_stock(max_percent?)`. The docstring and type hints *are* the tool description and the
  JSON schema the model sees.
* `query(...)`: the "database". Hard-coded rows, but a CLIENT span named
  `SELECT coffee_inventory.inventory` with `db.system=postgresql`, `db.query.text`, the parameters,
  the returned rows and a realistic delay. **Say:** "In a real server this is your JDBC or psycopg
  call; the instrumentation produces exactly these attributes."
* `OpenTelemetryMiddleware`: continues the caller's W3C `traceparent`, so the tool spans join the
  caller's trace.

**Show** `stack/mcp-servers/java/`: the same tools in Quarkus (Java 25, Gradle,
`quarkus-mcp-server-http`):

* `StockTools.java`: `@Tool` / `@ToolArg` methods, nothing else to wire.
* `InventoryRepository.java`: the same traced "queries" through the OpenTelemetry API.
* `CallerTraceContext.java`: one honest detail. The MCP extension's own spans start a *new* trace
  and only join the caller through `params._meta.traceparent` (the newer MCP convention), which the
  playground does not send. This 40-line handler picks up the standard `traceparent` header per MCP
  session, so the Java tool spans land in the playground's trace, exactly like Python's.

**Optional, live:** `oc get pods -n coffee-mcp`, both servers and the collector running; the images
were built on the cluster from these folders (`oc get builds -n coffee-mcp`).

## Part B: the MCP registry of OpenShift AI (3 min)

**Do:** MLflow > **MCP Registry** (`https://<dashboard>/mlflow/#/mcp-registry`; `./deploy.sh
mcp-servers urls` prints it), workspace selector **ai-tenants** (the registry is per workspace:
another workspace shows an empty list).

* Two entries: `com.coffeeshop/stock-python` and `com.coffeeshop/stock-java`, version `1.0.0`,
  status **active**, each with its `server.json` (name, description, the remote endpoint with
  transport `streamable-http`, the repository), its tool list and an **access endpoint** (the URL
  clients use).
* **Say:** "The registry is per workspace, which is per OpenShift project: a team publishes the
  servers it offers, with versions and status (draft, active, deprecated), and every client in the
  project finds them there. `./deploy.sh mcp-servers register` does it through MLflow's REST API, the
  same way a CI pipeline would after a build."

**Do:** OpenShift AI > **Gen AI studio** > **AI asset endpoints** > **MCP servers** (project
**ai-tenants**): the same two servers, read from the registry, status **healthy**, 3 tools each.

## Part C: the playground, a local model, your tools (7 min)

**Do:** **Gen AI studio** > **Playground**, project **ai-tenants**.

1. Model: **qwen3-0-6b** (served on this cluster by vLLM on CPU, through MaaS).
2. In the settings panel, **MCP servers**: enable **com.coffeeshop/stock-python** (no token needed).
   Expand it to see its three tools.
3. Ask: **"Which coffee shops are low on oat milk?"**

   The answer names *Amsterdam Centraal* and *Antwerp Meir*. Expand the tool call in the chat: the
   model called `find_low_stock` and got the rows back as JSON.
4. Switch the MCP server to **com.coffeeshop/stock-java** and ask: **"What is the stock of
   espresso beans in Brussels?"** → `get_stock(shop="Brussels", product="espresso beans")`, 18 kg
   with a reorder level of 20 kg.
5. More questions that work well: "List our coffee shops.", "Which items need to be reordered
   urgently, below 50% of their reorder level?", "How much oat milk does Ghent have?"

**Say:** "A 0.6-billion-parameter model on CPU picks the right tool and fills in the arguments.
The tool does the work; the model only has to route and phrase. That is why tools make small,
cheap, local models useful." Qwen3 thinks out loud before answering (`<think>`): the playground
shows that reasoning; it is part of the model, not an error.

**Same from the terminal** (the API the playground page calls):

```bash
./deploy.sh mcp-servers ask "Which coffee shops are low on oat milk?" python
./deploy.sh mcp-servers ask "What is the stock of espresso beans in Brussels?" java
```

## Part D: one trace, from the question to the database (5 min)

**Do:** MLflow (workspace **ai-tenants**) > experiment **gen-ai-playground** > **Traces**. Open the
newest trace (the question of part C; `./deploy.sh mcp-servers urls` prints the link).

```
POST /v1/responses                         OGX: the playground request
├─ list_mcp_tools                          tools of the selected MCP server
├─ chat publishers/.../qwen3-0-6b          CHAT_MODEL: prompt + tool definitions -> tool call
├─ invoke_mcp_tool                         the tool call, over MCP
│  └─ POST                                 (HTTP client, traceparent header)
│     └─ POST /mcp                         the MCP server (Python) / tool span (Java)
│        └─ tool find_low_stock            TOOL: inputs {"max_percent": 50}, outputs: the rows
│           └─ SELECT coffee_inventory.inventory   RETRIEVER: SQL, parameters, rows, ~150 ms
└─ chat publishers/.../qwen3-0-6b          CHAT_MODEL: tool result -> the answer
```

* Click **chat**: the messages, the tool definitions the model saw, token counts.
* Click **tool find_low_stock**: inputs and outputs as the model got them.
* Click **SELECT coffee_inventory.inventory**: `db.system`, `db.query.text`, rows, and the
  duration: the slow step of a tool call is usually the data access, and here you see it.
* **Say:** "Three teams' code (the platform's OGX, the model server, our MCP server) in one trace,
  because they all speak W3C trace context and OpenTelemetry. Debugging 'why was this answer
  wrong or slow' starts here."

The same traces are in **Tempo** (console > Observe > Traces, services `ogx-server`,
`coffee-stock-mcp-python`, `coffee-stock-mcp-java`): the platform view next to the AI view.

---

## On OpenShift AI 3.4

`./deploy.sh mcp-servers deploy` detects the release; on 3.4:

* **No MLflow MCP registry yet.** The servers go into Gen AI studio's own MCP server list: ConfigMap
  `gen-ai-aa-mcp-servers` in `redhat-ods-applications` (one key per server: `coffee-stock-python`,
  `coffee-stock-java`; value: URL, transport, description), maintained by the platform admin and
  visible in every project. Part B then shows **Gen AI studio > AI asset endpoints > MCP servers**
  (and the ConfigMap) instead of MLflow's MCP Registry. In the playground the servers are called
  `coffee-stock-python` / `coffee-stock-java`.
* **Playground = Llama Stack** (`LlamaStackDistribution` of `platform/60-playground`) instead of
  OGX. `mcp-servers.sh tracing` runs it under `opentelemetry-instrument` (its image ships the
  OpenTelemetry auto-instrumentation) with the demo collector as endpoint. The OpenAI
  instrumentation is left off: in that image it breaks streamed tool calls. Re-applying the
  playground (`./deploy.sh stack`, `oc` or `playground`) removes the tracing again:
  `./deploy.sh mcp-servers tracing` afterwards. The trace starts at Llama Stack's
  `POST /v1/responses`; span names differ a little from part D, the MCP and database spans are the
  same.

## How it is wired (for the questions afterwards)

* **Tracing route.** Gen AI studio creates the playground with tracing on (`enable_tracing`: OGX
  runs under `opentelemetry-instrument`). On 3.6.0-ea no platform collector routes those traces to
  MLflow yet, so this demo brings its own: collector `mcp-traces` in `coffee-mcp`
  (`stack/mcp-servers/openshift/collector.yaml`) receives OGX's and both servers' spans and exports
  them to MLflow (experiment `gen-ai-playground`, workspace `ai-tenants`, authenticated with its
  service account, role `mlflow-operator-mlflow-integration`) and to Tempo. `mcp-servers.sh tracing`
  points the playground's `OTEL_EXPORTER_OTLP_ENDPOINT` at it. The collector drops OGX's internal
  noise (its SQLite job polling and per-chunk ASGI spans), which would otherwise bury the
  conversations.
* **Registry API.** `POST /api/3.0/mlflow/mcp-servers` (server), `.../{name}/versions` (server.json,
  status, tools), `.../{name}/endpoints` (access endpoint), header `X-MLFLOW-WORKSPACE: ai-tenants`.
  Gen AI studio lists registry servers through `GET /gen-ai/api/v1/aaa/mcps` and reads their tools
  live (`/mcp/tools?server_name=...`).
* **Network.** The playground (OGX) and Gen AI studio call the servers on their cluster-internal
  service URLs (`http://coffee-stock-mcp-<python|java>.coffee-mcp.svc.cluster.local:8080/mcp`): no
  route, nothing exposed outside the cluster.

## Troubleshooting

* **The model answers without calling a tool:** check the MCP server is enabled in the playground
  settings for *this* chat; ask about stock explicitly ("low on oat milk", "stock of espresso
  beans in Brussels"). The CPU model is slow when other demos use it at the same time (an answer
  takes 30-90 s).
* **No trace in MLflow:** `oc logs -n coffee-mcp deploy/mcp-traces-collector | grep -i error`. A 403
  means the collector's RoleBinding in `ai-tenants` is missing (`./deploy.sh mcp-servers deploy`
  re-applies it). The playground must still export to the collector:
  `oc get ogxserver -n ai-tenants -o yaml | grep -A1 OTEL_EXPORTER_OTLP_ENDPOINT`; after
  `./deploy.sh playground` recreated the playground, run `./deploy.sh mcp-servers tracing`.
* **Java tool spans in a separate trace:** the client sent no `traceparent` header or no
  `Mcp-Session-Id` (see `CallerTraceContext.java`).
* **Registry servers not listed in Gen AI studio:** `./deploy.sh mcp-servers register`, and check
  the project selector is **ai-tenants** (the registry is per workspace = project).

## Clean up

`./deploy.sh mcp-servers destroy` removes the registry entries, the RoleBindings and namespace
`coffee-mcp`, and resets the playground's tracing endpoint to what Gen AI studio created. The MLflow
experiment and its traces stay.
