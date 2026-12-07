#!/usr/bin/env bash
# =============================================================================
# Demo 18: build an MCP server (Python and Java/Quarkus), register it in the OpenShift AI MCP
# registry, use it from the Gen AI playground with a local model, see the traces in MLflow.
#
#   ./deploy.sh mcp-servers deploy      everything, straight to the demo state (~10-15 min):
#                                       namespace coffee-mcp, both MCP servers built on the cluster,
#                                       the trace collector (-> MLflow + Tempo), the playground's
#                                       tracing, both servers in the MLflow MCP registry (workspace
#                                       ai-tenants) and a few playground questions as traces
#   ./deploy.sh mcp-servers build [python|java]   rebuild one or both images
#   ./deploy.sh mcp-servers tracing     MLflow experiment, collector config, playground -> collector
#   ./deploy.sh mcp-servers register    (re)register both servers in the MCP registry
#   ./deploy.sh mcp-servers ask "<question>" [python|java] [qwen|gemma]
#                                       one playground question (same API as the Gen AI studio UI),
#                                       prints the tool calls, the answer and where the trace is
#   ./deploy.sh mcp-servers prepare     the sample questions of the demo guide (traces in MLflow)
#   ./deploy.sh mcp-servers test        the checks the demo relies on
#   ./deploy.sh mcp-servers status | urls | destroy
#
# Needs: ./deploy.sh stack (MLflow, Gen AI studio with the ready-made playground in ai-tenants, MaaS
# with the local models). OpenShift AI 3.6: registry = the MLflow MCP registry, playground = OGX.
# OpenShift AI 3.4: no MLflow MCP registry yet; the servers go into Gen AI studio's MCP server list
# (ConfigMap gen-ai-aa-mcp-servers), playground = Llama Stack. Detected automatically.
# Demo guide: docs/demos/18-mcp-servers.md
# =============================================================================
set -Eeuo pipefail

MS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${MS_DIR}/../.." && pwd)"
NS="coffee-mcp"
PLAYGROUND_NS="ai-tenants"
EXPERIMENT="gen-ai-playground"
SUBSCRIPTION="small-models-free"
SERVERS=(python java)
REGISTRY_PREFIX="com.coffeeshop/stock"
SERVER_VERSION="1.0.0"
INSTRUCTIONS="You are the operations assistant of a chain of coffee shops. Always use the coffee-stock tools to look up stock; never guess numbers. Answer briefly. /no_think"

if [[ -t 1 ]]; then B=$'\e[1m'; G=$'\e[32m'; Y=$'\e[33m'; R=$'\e[31m'; N=$'\e[0m'; else B=""; G=""; Y=""; R=""; N=""; fi
step() { echo; echo "${B}==> $*${N}"; }
ok()   { echo "    ${G}OK${N} $*"; }
info() { echo "    $*"; }
warn() { echo "    ${Y}WARN${N} $*"; }
fail() { echo "    ${R}FAIL${N} $*"; FAILED=1; }
die()  { echo "${R}ERROR${N} $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null || die "'$1' is required"; }
trap 'echo "${R}ERROR${N} failed at line ${LINENO}: ${BASH_COMMAND}" >&2' ERR
FAILED=0

wait_until() {  # wait_until <seconds> <label> <command...>
  local timeout=$1 label=$2; shift 2
  local start=$SECONDS
  until "$@" >/dev/null 2>&1; do
    (( SECONDS - start > timeout )) && { warn "timed out after ${timeout}s waiting for: ${label}"; return 1; }
    sleep 5
  done
  ok "$label"
}

# ----------------------------------------------------------------------------- cluster facts
dashboard() { oc get consolelink rhodslink -o jsonpath='{.spec.href}' 2>/dev/null | sed 's#/$##'; }
genai_api() { echo "$(dashboard)/gen-ai/api/v1"; }
mlflow_url() { echo "$(dashboard)/mlflow"; }
svc_url() { echo "http://coffee-stock-mcp-${1}.${NS}.svc.cluster.local:8080/mcp"; }
registry_name() { echo "${REGISTRY_PREFIX}-${1}"; }
token() { oc whoami -t; }
repo_url() {  # this repository as an https URL (registry metadata)
  git -C "$ROOT_DIR" remote get-url origin 2>/dev/null | sed -E 's#^git@([^:]+):#https://\1/#; s#\.git$##' || true
}
CURL=(curl -sk --max-time 60)
mlflow_curl() {  # mlflow_curl <method> <path> [json]
  local args=("${CURL[@]}" -X "$1" -H "Authorization: Bearer $(token)" -H "X-MLFLOW-WORKSPACE: ${PLAYGROUND_NS}"
              -H "Content-Type: application/json")
  [[ $# -ge 3 ]] && args+=(-d "$3")
  "${args[@]}" "$(mlflow_url)$2"
}
model_id() {  # model_id qwen|gemma -> the model id as the playground knows it (differs per release)
  local want=qwen3-0-6b id
  [[ "${1:-qwen}" == gemma* ]] && want=gemma-3-270m-it
  id=$("${CURL[@]}" -H "Authorization: Bearer $(token)" "$(genai_api)/lsd/models?namespace=${PLAYGROUND_NS}" \
       | jq -r --arg w "$want" '[.data[]?.id | select(endswith("/" + $w))][0] // empty' 2>/dev/null || true)
  echo "${id:-genai-bff-proxy/publishers/maas-models/models/${want}}"
}

# The playground behind Gen AI studio: "ogx" (3.6, OGXServer) or "lsd" (3.4, LlamaStackDistribution)
playground_kind() {
  if oc get ogxserver -n "$PLAYGROUND_NS" -o name 2>/dev/null | grep -q .; then echo ogx
  elif oc get llamastackdistribution -n "$PLAYGROUND_NS" -o name 2>/dev/null | grep -q .; then echo lsd; fi
}
# Where MCP servers are registered: "mlflow" (3.6: the MLflow MCP registry, per workspace) or
# "configmap" (3.4: Gen AI studio's list, ConfigMap gen-ai-aa-mcp-servers in redhat-ods-applications)
MCP_CM="gen-ai-aa-mcp-servers"
APPS_NS="redhat-ods-applications"
registry_kind() {
  local code
  code=$("${CURL[@]}" -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $(token)" \
         -H "X-MLFLOW-WORKSPACE: ${PLAYGROUND_NS}" "$(mlflow_url)/api/3.0/mlflow/mcp-servers" || true)
  [[ "$code" == 200 ]] && echo mlflow || echo configmap
}
cm_key() { echo "coffee-stock-${1}"; }   # 3.4: server name in Gen AI studio

preflight() {
  need oc; need curl; need jq
  oc whoami >/dev/null 2>&1 || die "not logged in: oc login ..."
  [[ -n "$(dashboard)" ]] || die "OpenShift AI dashboard not found (consolelink rhodslink): ./deploy.sh stack first"
  oc get mlflow mlflow >/dev/null 2>&1 || die "OpenShift AI MLflow not found (oc get mlflow mlflow): ./deploy.sh stack first"
  [[ -n "$(playground_kind)" ]] || die "no Gen AI playground in ${PLAYGROUND_NS}: ./deploy.sh playground"
}

# ----------------------------------------------------------------------------- build + deploy
apply_manifests() {
  step "Namespace ${NS}, builds, trace collector, MCP servers"
  oc apply -k "${MS_DIR}/openshift" >/dev/null
  ok "manifests applied (stack/mcp-servers/openshift)"
}

# Binary builds of ../python and ../java, in parallel; a failed one is retried once on its own
# (a small node can run out of ephemeral storage with several builds at once).
build() {
  local targets=("${@:-${SERVERS[@]}}") s pids=() failed="" i=0
  step "Building on the cluster: ${targets[*]} (Java: first Gradle build downloads dependencies, ~5 min)"
  for s in "${targets[@]}"; do
    oc start-build "coffee-stock-mcp-${s}" -n "$NS" --from-dir="${MS_DIR}/${s}" --wait \
      >"${TMPDIR:-/tmp}/coffee-mcp-build-${s}.log" 2>&1 &
    pids+=("$!")
  done
  for s in "${targets[@]}"; do
    if wait "${pids[$i]}"; then ok "image coffee-stock-mcp-${s}"; else failed+=" $s"; fi
    i=$((i + 1))
  done
  for s in $failed; do
    warn "build ${s} failed, retrying once (log: ${TMPDIR:-/tmp}/coffee-mcp-build-${s}.log)"
    oc start-build "coffee-stock-mcp-${s}" -n "$NS" --from-dir="${MS_DIR}/${s}" --wait \
      >"${TMPDIR:-/tmp}/coffee-mcp-build-${s}.log" 2>&1 \
      || { tail -25 "${TMPDIR:-/tmp}/coffee-mcp-build-${s}.log" | sed 's/^/      /'; die "build ${s} failed: oc logs -n ${NS} bc/coffee-stock-mcp-${s}"; }
    ok "image coffee-stock-mcp-${s} (retry)"
  done
}

wait_servers() {
  local s
  for s in "${SERVERS[@]}"; do
    wait_until 600 "coffee-stock-mcp-${s} ready" oc rollout status "deployment/coffee-stock-mcp-${s}" -n "$NS" --timeout=10s \
      || { oc get pods -n "$NS" -l "app=coffee-stock-mcp-${s}"; die "coffee-stock-mcp-${s} not ready"; }
  done
  wait_until 300 "trace collector ready" oc rollout status deployment/mcp-traces-collector -n "$NS" --timeout=10s || true
}

# ----------------------------------------------------------------------------- tracing
# MLflow experiment in the playground's workspace, the collector pointed at it, and the playground's
# OGX server pointed at the collector. Gen AI studio creates the playground with tracing on
# (opentelemetry-instrument), but on 3.6.0-ea its OTLP endpoint stays empty: no platform collector
# routes to MLflow. This demo's collector is that route.
tracing() {
  step "Tracing: playground + MCP servers -> collector -> MLflow (workspace ${PLAYGROUND_NS}, experiment ${EXPERIMENT})"
  local exp
  exp=$(mlflow_curl GET "/api/2.0/mlflow/experiments/get-by-name?experiment_name=${EXPERIMENT}" | jq -r '.experiment.experiment_id // empty')
  [[ -n "$exp" ]] || exp=$(mlflow_curl POST /api/2.0/mlflow/experiments/create "{\"name\":\"${EXPERIMENT}\"}" | jq -r '.experiment_id // empty')
  [[ -n "$exp" ]] || die "could not create MLflow experiment ${EXPERIMENT} in workspace ${PLAYGROUND_NS}"
  ok "MLflow experiment ${EXPERIMENT} (id ${exp})"
  local current
  current=$(oc get configmap mcp-traces-mlflow -n "$NS" -o jsonpath='{.data.MLFLOW_EXPERIMENT_ID}' 2>/dev/null || true)
  oc create configmap mcp-traces-mlflow -n "$NS" \
    --from-literal=MLFLOW_OTLP_TRACES_ENDPOINT="$(mlflow_url)/v1/traces" \
    --from-literal=MLFLOW_EXPERIMENT_ID="$exp" --from-literal=MLFLOW_WORKSPACE="$PLAYGROUND_NS" \
    --dry-run=client -o yaml | oc apply -f - >/dev/null
  if [[ "$current" != "$exp" ]]; then
    oc rollout restart deployment/mcp-traces-collector -n "$NS" >/dev/null 2>&1 || true
  fi
  ok "collector mcp-traces -> $(mlflow_url)/v1/traces + Tempo"

  if [[ "$(playground_kind)" == ogx ]]; then tracing_ogx; else tracing_lsd; fi
}

COLLECTOR_OTLP="http://mcp-traces-collector.${NS}.svc.cluster.local:4318"

# 3.6: the OGXServer Gen AI studio created (with tracing on): OTLP endpoint = this collector
tracing_ogx() {
  local ogx want="$COLLECTOR_OTLP" idx env_json
  ogx=$(oc get ogxserver -n "$PLAYGROUND_NS" -o jsonpath='{.items[0].metadata.name}')
  env_json=$(oc get ogxserver "$ogx" -n "$PLAYGROUND_NS" -o json | jq -c '.spec.workload.overrides.env // []')
  if ! oc get ogxserver "$ogx" -n "$PLAYGROUND_NS" -o jsonpath='{.spec.workload.overrides.command}' | grep -q opentelemetry-instrument; then
    warn "the playground runs without tracing: recreate it with ./deploy.sh playground (it turns tracing on)"
  fi
  idx=$(jq '[.[].name] | index("OTEL_EXPORTER_OTLP_ENDPOINT")' <<<"$env_json")
  if [[ "$idx" != "null" && "$(jq -r ".[${idx}].value // empty" <<<"$env_json")" == "$want" ]]; then
    ok "playground ${PLAYGROUND_NS}/${ogx} already exports its traces to the collector"
  elif [[ "$idx" != "null" ]]; then
    oc patch ogxserver "$ogx" -n "$PLAYGROUND_NS" --type=json \
      -p "[{\"op\":\"replace\",\"path\":\"/spec/workload/overrides/env/${idx}\",\"value\":{\"name\":\"OTEL_EXPORTER_OTLP_ENDPOINT\",\"value\":\"${want}\"}}]" >/dev/null
    ok "playground ${PLAYGROUND_NS}/${ogx}: OTEL_EXPORTER_OTLP_ENDPOINT=${want} (restarts the playground)"
  else
    oc patch ogxserver "$ogx" -n "$PLAYGROUND_NS" --type=json \
      -p "[{\"op\":\"add\",\"path\":\"/spec/workload/overrides/env/-\",\"value\":{\"name\":\"OTEL_EXPORTER_OTLP_ENDPOINT\",\"value\":\"${want}\"}}]" >/dev/null
    ok "playground ${PLAYGROUND_NS}/${ogx}: OTEL_EXPORTER_OTLP_ENDPOINT=${want} (restarts the playground)"
  fi
  wait_until 600 "playground running" bash -c \
    "oc rollout status deployment -n ${PLAYGROUND_NS} -l app.kubernetes.io/instance=${ogx} --timeout=10s 2>/dev/null \
     || oc rollout status deployment/${ogx} -n ${PLAYGROUND_NS} --timeout=10s" || true
}

# 3.4: the LlamaStackDistribution of the stack (platform/60-playground). Its image ships the
# OpenTelemetry auto-instrumentation (httpx, FastAPI): run the server under opentelemetry-instrument
# with this collector as endpoint, the same way Gen AI studio does it for OGX on 3.6.
# Note: re-applying the playground (./deploy.sh stack | oc | playground) undoes this; run
# ./deploy.sh mcp-servers tracing again afterwards.
LSD_TRACED_CMD='opentelemetry-instrument --traces_exporter=otlp_proto_http --metrics_exporter=none --logs_exporter=none llama stack run /etc/llama-stack/config.yaml'
tracing_lsd() {
  local lsd spec env_json want_env cmd
  lsd=$(oc get llamastackdistribution -n "$PLAYGROUND_NS" -o jsonpath='{.items[0].metadata.name}')
  spec=$(oc get llamastackdistribution "$lsd" -n "$PLAYGROUND_NS" -o json | jq -c '.spec.server.containerSpec')
  cmd=$(jq -r '.command // [] | join(" ")' <<<"$spec")
  want_env=$(jq -nc --arg ep "$COLLECTOR_OTLP" '[
      {name:"OTEL_EXPORTER_OTLP_ENDPOINT", value:$ep},
      {name:"OTEL_SERVICE_NAME", value:"llama-stack"},
      {name:"OTEL_SEMCONV_STABILITY_OPT_IN", value:"http"},
      {name:"OTEL_INSTRUMENTATION_GENAI_CAPTURE_MESSAGE_CONTENT", value:"true"},
      {name:"OTEL_PYTHON_FASTAPI_EXCLUDED_URLS", value:"health,version,metadata"},
      {name:"OTEL_PYTHON_DISABLED_INSTRUMENTATIONS", value:"sqlite3,sqlalchemy,openai"}]')
  # openai is off on purpose: the openai-v2 instrumentation of this image fails on streamed tool calls
  # ("sequence item 0: expected str instance, NoneType found") and the response never completes.
  # Llama Stack's own telemetry still records the inference calls.
  env_json=$(jq -c --argjson want "$want_env" '[(.env // [])[] | select(.name | startswith("OTEL_") | not)] + $want' <<<"$spec")
  if [[ "$cmd" == *opentelemetry-instrument* ]] \
     && [[ "$(jq -c '[(.env // [])[] | select(.name | startswith("OTEL_"))]' <<<"$spec")" == "$want_env" ]]; then
    ok "playground ${PLAYGROUND_NS}/${lsd} (Llama Stack) already traces to the collector"
  else
    oc patch llamastackdistribution "$lsd" -n "$PLAYGROUND_NS" --type=merge -p "$(jq -nc \
      --arg c "$LSD_TRACED_CMD" --argjson env "$env_json" \
      '{spec:{server:{containerSpec:{command:["/bin/sh","-c",$c], env:$env}}}}')" >/dev/null
    ok "playground ${PLAYGROUND_NS}/${lsd} (Llama Stack): runs under opentelemetry-instrument -> collector (restarts it)"
  fi
  wait_until 600 "playground running" oc rollout status "deployment/${lsd}" -n "$PLAYGROUND_NS" --timeout=10s || true
}

# ----------------------------------------------------------------------------- MCP registry
# MCP calls from this machine go through a pod in the cluster (the services have no route).
mcp_call() {  # mcp_call <python|java> <json-rpc body>: initialize (session) + the call, prints the JSON result
  local url; url=$(svc_url "$1")
  oc exec -i -n "$NS" deploy/coffee-stock-mcp-python -c server -- python - "$url" "$2" <<'EOF'
import json, sys, urllib.request
url, body = sys.argv[1], sys.argv[2]
hdr = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream"}
def post(payload, extra=None):
    req = urllib.request.Request(url, json.dumps(payload).encode(), {**hdr, **(extra or {})})
    with urllib.request.urlopen(req, timeout=30) as r:
        text = r.read().decode()
        sid = r.headers.get("Mcp-Session-Id")
    if text.startswith("event:") or text.startswith("data:"):
        text = [l[5:] for l in text.splitlines() if l.startswith("data:")][-1]
    return (json.loads(text) if text.strip() else None), sid
_, sid = post({"jsonrpc": "2.0", "id": 0, "method": "initialize", "params": {
    "protocolVersion": "2025-06-18", "capabilities": {}, "clientInfo": {"name": "mcp-servers.sh", "version": "1"}}})
extra = {"Mcp-Session-Id": sid} if sid else {}
if sid:
    post({"jsonrpc": "2.0", "method": "notifications/initialized"}, extra)
result, _ = post(json.loads(body), extra)
print(json.dumps(result))
EOF
}

register() {
  if [[ "$(registry_kind)" == configmap ]]; then register_configmap; else register_mlflow; fi
}

# 3.4: Gen AI studio's MCP server list, ConfigMap gen-ai-aa-mcp-servers (key = server name, value =
# JSON url / description / transport), managed by the platform admin. Our two keys are merged in;
# other servers in the list stay.
register_configmap() {
  step "MCP servers in Gen AI studio (OpenShift AI 3.4: ConfigMap ${APPS_NS}/${MCP_CM}; no MLflow MCP registry yet)"
  local s title tools patch='{}'
  oc get configmap "$MCP_CM" -n "$APPS_NS" >/dev/null 2>&1 || oc create configmap "$MCP_CM" -n "$APPS_NS" >/dev/null
  for s in "${SERVERS[@]}"; do
    [[ "$s" == python ]] && title="Coffee stock (Python, MCP SDK)" || title="Coffee stock (Java, Quarkus)"
    tools=$(mcp_call "$s" '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | jq -r '[.result.tools[].name] | join(", ")')
    [[ -n "$tools" ]] || die "coffee-stock-mcp-${s} lists no tools"
    patch=$(jq -c --arg k "$(cm_key "$s")" --arg v "$(jq -nc --arg u "$(svc_url "$s")" \
        --arg d "${title}: stock levels of the coffee shops (demo 18). Tools: ${tools}." \
        '{url:$u, transport:"streamable-http", description:$d}')" '.[$k] = $v' <<<"$patch")
    ok "$(cm_key "$s") -> $(svc_url "$s") (${tools})"
  done
  oc patch configmap "$MCP_CM" -n "$APPS_NS" --type=merge -p "{\"data\":${patch}}" >/dev/null
  oc label configmap "$MCP_CM" -n "$APPS_NS" app.kubernetes.io/part-of=coffee-mcp-demo --overwrite >/dev/null
  ok "Gen AI studio > AI asset endpoints > MCP servers lists them (every project)"
}

register_mlflow() {
  step "MCP registry (MLflow, workspace ${PLAYGROUND_NS}): both servers, version ${SERVER_VERSION}, active"
  local s name url tools title body resp
  for s in "${SERVERS[@]}"; do
    name=$(registry_name "$s"); url=$(svc_url "$s")
    [[ "$s" == python ]] && title="Coffee stock (Python, MCP SDK)" || title="Coffee stock (Java, Quarkus)"
    tools=$(mcp_call "$s" '{"jsonrpc":"2.0","id":1,"method":"tools/list"}' | jq -c '[.result.tools[] | {name, description, inputSchema}]')
    [[ "$(jq length <<<"$tools")" -gt 0 ]] || die "coffee-stock-mcp-${s} lists no tools"
    if ! mlflow_curl GET "/api/3.0/mlflow/mcp-servers/${name}" | jq -e '.name' >/dev/null 2>&1; then
      resp=$(mlflow_curl POST /api/3.0/mlflow/mcp-servers \
        "$(jq -nc --arg n "$name" --arg d "${title}: stock levels of the coffee shops (demo 18)" '{name:$n, description:$d}')")
      jq -e '.name' >/dev/null 2>&1 <<<"$resp" || die "registry: could not create ${name}: $(head -c 300 <<<"$resp")"
    fi
    if ! mlflow_curl GET "/api/3.0/mlflow/mcp-servers/${name}/versions" | jq -e --arg v "$SERVER_VERSION" \
         '[.. | objects | select(.version? == $v)] | length > 0' >/dev/null 2>&1; then
      body=$(jq -nc --arg n "$name" --arg v "$SERVER_VERSION" --arg t "$title" --arg u "$url" --argjson tools "$tools" \
                    --arg repo "$(repo_url)" \
        '{server_json: {name:$n, version:$v, title:$t,
            description:"Stock of the coffee shops: list_shops, get_stock, find_low_stock. Hard-coded data, traced like PostgreSQL queries.",
            remotes:[{type:"streamable-http", url:$u}],
            repository:{url:$repo, source:"git", subfolder:"stack/mcp-servers"}},
          status:"active", source:"demo 18", tools:$tools}')
      resp=$(mlflow_curl POST "/api/3.0/mlflow/mcp-servers/${name}/versions" "$body")
      jq -e '.version' >/dev/null 2>&1 <<<"$resp" || die "registry: could not create ${name} ${SERVER_VERSION}: $(head -c 300 <<<"$resp")"
    fi
    if ! mlflow_curl GET "/api/3.0/mlflow/mcp-servers/${name}/endpoints" | grep -q "$url"; then
      resp=$(mlflow_curl POST "/api/3.0/mlflow/mcp-servers/${name}/endpoints" \
        "$(jq -nc --arg v "$SERVER_VERSION" --arg u "$url" '{server_version:$v, url:$u, transport_type:"streamable-http"}')")
      grep -q "$url" <<<"$resp" || die "registry: could not add the endpoint of ${name}: $(head -c 300 <<<"$resp")"
    fi
    ok "${name} ${SERVER_VERSION} -> ${url} ($(jq -r '[.[].name] | join(", ")' <<<"$tools"))"
  done
}

# ----------------------------------------------------------------------------- playground
# One question through Gen AI studio's API (what the Playground page calls): model on MaaS, the MCP
# server by URL, streaming (a non-streamed answer of the CPU model can exceed the route timeout).
ask() {
  local q=${1:-"Which coffee shops are low on oat milk?"} server=${2:-python} model=${3:-qwen} body out
  # 3.6 routes MaaS models through Gen AI studio (genai-bff-proxy/...: needs model_source_type and the
  # subscription); 3.4's playground calls MaaS itself with its own keys
  body=$(jq -nc --arg q "$q" --arg m "$(model_id "$model")" --arg s "$SUBSCRIPTION" --arg i "$INSTRUCTIONS" \
              --arg label "coffee-stock-${server}" --arg url "$(svc_url "$server")" \
    '{input:$q, model:$m, instructions:$i, stream:true, temperature:0,
      mcp_servers:[{server_label:$label, server_url:$url}]}
     + (if ($m | startswith("genai-bff-proxy/")) then {model_source_type:"maas", subscription:$s} else {} end)')
  info "Q (${model}, coffee-stock-${server}): ${q}"
  out=$(curl -sk -N --max-time 300 -X POST -H "Authorization: Bearer $(token)" -H "Content-Type: application/json" \
          "$(genai_api)/lsd/responses?namespace=${PLAYGROUND_NS}" -d "$body" || true)
  # SSE: keep the final response object
  local final
  final=$(sed -n 's/^data: //p' <<<"$out" | jq -c 'select(.type? == "response.completed") | .response' 2>/dev/null | tail -1 || true)
  if [[ -z "$final" ]]; then
    warn "no completed response: $(head -c 400 <<<"$out")"; return 1
  fi
  jq -r '.output[]? | select(.type=="mcp_call")
         | "    tool  \(.server_label // "")/\(.name)(\(.arguments)) -> \((.output // .error // "") | tostring | gsub("\\s+"; " ") | .[0:180])"' <<<"$final" || true
  # Qwen3 thinks out loud (<think>...</think>) before the answer: show the answer only
  jq -r '[.output[]? | select(.type=="message") | .content[]?.text] | join(" ")
         | gsub("(?s)<think>.*?</think>"; "") | gsub("\\s+"; " ") | ltrimstr(" ") | "    A     " + .[0:600]' <<<"$final"
  LAST_TOOLS=$(jq '[.output[]? | select(.type=="mcp_call")] | length' <<<"$final")
}

prepare() {
  step "Sample questions in the playground (they become traces in MLflow)"
  local failed=0
  ask "Which coffee shops are low on oat milk?" python qwen || failed=1
  ask "What is the stock of espresso beans in Brussels?" java qwen || failed=1
  ask "List our coffee shops." java qwen || failed=1
  ask "Which items need to be reordered urgently, below 50% of their reorder level?" python qwen || failed=1
  (( failed == 0 )) || warn "some questions failed (CPU model busy?): retry with ./deploy.sh mcp-servers prepare"
  info "traces: $(urls_traces)"
}

latest_trace_spans() {  # span names of the newest conversation trace (> 1 s) in the experiment
  local exp tid
  exp=$(mlflow_curl GET "/api/2.0/mlflow/experiments/get-by-name?experiment_name=${EXPERIMENT}" | jq -r '.experiment.experiment_id // empty')
  tid=$(mlflow_curl POST /api/3.0/mlflow/traces/search \
        "{\"locations\":[{\"type\":\"MLFLOW_EXPERIMENT\",\"mlflow_experiment\":{\"experiment_id\":\"${exp}\"}}],\"filter\":\"trace.execution_time_ms > 1000\",\"order_by\":[\"timestamp_ms DESC\"],\"max_results\":1}" \
        | jq -r '.traces[0].trace_id // empty')
  [[ -n "$tid" ]] || return 0
  mlflow_curl GET "/ajax-api/3.0/mlflow/get-trace-artifact?request_id=${tid}" | jq -r '.spans[].name' 2>/dev/null || true
}

urls_traces() {
  local exp; exp=$(mlflow_curl GET "/api/2.0/mlflow/experiments/get-by-name?experiment_name=${EXPERIMENT}" | jq -r '.experiment.experiment_id // empty')
  echo "$(mlflow_url)/#/experiments/${exp:-?}/traces  (workspace ${PLAYGROUND_NS})"
}

# ----------------------------------------------------------------------------- test / status / urls
test_demo() {
  preflight
  step "Checks"
  local s out n
  for s in "${SERVERS[@]}"; do
    if oc rollout status "deployment/coffee-stock-mcp-${s}" -n "$NS" --timeout=10s >/dev/null 2>&1; then ok "coffee-stock-mcp-${s} running"
    else fail "coffee-stock-mcp-${s} not running: oc get pods -n ${NS}"; fi
    out=$(mcp_call "$s" '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"find_low_stock","arguments":{"max_percent":50}}}' 2>/dev/null || true)
    if jq -e '[.result.content[]?.text] | join(" ") | contains("oat milk")' >/dev/null 2>&1 <<<"$out"; then ok "${s}: tools/call find_low_stock answers"
    else fail "${s}: tools/call find_low_stock: $(head -c 200 <<<"$out")"; fi
  done
  local kind prefix tools_q
  kind=$(registry_kind)
  if [[ "$kind" == mlflow ]]; then prefix="${REGISTRY_PREFIX}-"; tools_q="server_name=$(registry_name java)"
  else prefix="coffee-stock-"; tools_q="server_url=$(jq -rn --arg u "$(svc_url java)" '$u|@uri')"; fi
  out=$("${CURL[@]}" -H "Authorization: Bearer $(token)" "$(genai_api)/aaa/mcps?namespace=${PLAYGROUND_NS}" || true)
  n=$(grep -o "\"${prefix}\(python\|java\)\"" <<<"$out" | sort -u | wc -l | tr -d ' ')
  if (( n >= 2 )); then ok "Gen AI studio lists both servers (AI asset endpoints > MCP servers, from the ${kind})"
  else fail "Gen AI studio does not list both servers (${kind}): $(head -c 300 <<<"$out")"; fi
  out=$("${CURL[@]}" -H "Authorization: Bearer $(token)" "$(genai_api)/mcp/tools?namespace=${PLAYGROUND_NS}&${tools_q}" || true)
  if grep -q get_stock <<<"$out"; then ok "Gen AI studio reads the tools of the Java server"
  else fail "tools of the Java server via Gen AI studio: $(head -c 300 <<<"$out")"; fi
  LAST_TOOLS=0
  if ask "Which coffee shops are low on oat milk?" python qwen && (( LAST_TOOLS > 0 )); then ok "playground + qwen called the MCP tool"
  else fail "the playground answer used no MCP tool"; fi
  # the conversation's trace: playground (OGX / Llama Stack) -> model -> MCP tool -> server -> "database"
  local spans
  sleep 15   # collector batch + MLflow ingestion
  spans=$(latest_trace_spans)
  if grep -q "/v1/responses" <<<"$spans" && grep -q "SELECT coffee_inventory" <<<"$spans"; then
    ok "MLflow trace: $(grep -cE . <<<"$spans") spans, from the playground through the MCP tool to the database ($(urls_traces))"
  else fail "no MLflow trace with the MCP tool and database spans yet ($(urls_traces)): $(tr '\n' ',' <<<"$spans" | head -c 300)"; fi
  (( FAILED == 0 )) && ok "demo 18 ready" || die "some checks failed"
}

status() {
  oc get pods -n "$NS" 2>/dev/null || true
  oc get builds -n "$NS" 2>/dev/null | tail -4 || true
  info "playground: $(playground_kind), MCP servers registered in: $(registry_kind)"
  mlflow_curl GET /api/3.0/mlflow/mcp-servers 2>/dev/null | jq -r '.mcp_servers[]? // .servers[]? | "registry: \(.name)"' 2>/dev/null || true
  oc get configmap "$MCP_CM" -n "$APPS_NS" -o jsonpath='{.data}' 2>/dev/null | jq -r 'keys[] | "Gen AI studio list: \(.)"' 2>/dev/null || true
}

urls() {
  step "URLs"
  info "Gen AI playground : $(dashboard)/gen-ai-studio/playground/${PLAYGROUND_NS}   (OpenShift AI > Gen AI studio > Playground)"
  info "MCP servers       : OpenShift AI > Gen AI studio > AI asset endpoints > MCP servers (project ${PLAYGROUND_NS})"
  if [[ "$(registry_kind)" == mlflow ]]; then
    info "MCP registry      : $(mlflow_url)/#/mcp-registry   (MLflow > MCP Registry, workspace ${PLAYGROUND_NS})"
  else
    info "MCP server list   : ConfigMap ${APPS_NS}/${MCP_CM} (OpenShift AI 3.4: no MLflow MCP registry yet)"
  fi
  info "MLflow traces     : $(urls_traces)"
  info "Tempo             : console > Observe > Traces (services ogx-server / llama-stack, coffee-stock-mcp-python, coffee-stock-mcp-java)"
  info "Endpoints         : $(svc_url python)   |   $(svc_url java)"
}

destroy() {
  step "Removing demo 18"
  local s
  for s in "${SERVERS[@]}"; do
    mlflow_curl DELETE "/api/3.0/mlflow/mcp-servers/$(registry_name "$s")" >/dev/null 2>&1 || true
  done
  oc delete rolebinding coffee-mcp-traces-mlflow-integration coffee-mcp-traces-mlflow-operator-integration \
    -n "$PLAYGROUND_NS" --ignore-not-found >/dev/null
  oc delete namespace "$NS" --ignore-not-found --wait=false >/dev/null
  # the playground's OTLP endpoint back to what Gen AI studio created (empty)
  local ogx idx
  ogx=$(oc get ogxserver -n "$PLAYGROUND_NS" -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
  if [[ -n "$ogx" ]]; then
    idx=$(oc get ogxserver "$ogx" -n "$PLAYGROUND_NS" -o json | jq '[.spec.workload.overrides.env[]?.name] | index("OTEL_EXPORTER_OTLP_ENDPOINT")')
    [[ "$idx" != null ]] && oc patch ogxserver "$ogx" -n "$PLAYGROUND_NS" --type=json \
      -p "[{\"op\":\"replace\",\"path\":\"/spec/workload/overrides/env/${idx}\",\"value\":{\"name\":\"OTEL_EXPORTER_OTLP_ENDPOINT\"}}]" >/dev/null || true
  fi
  # 3.4: our keys out of Gen AI studio's list, the Llama Stack playground back to platform/60-playground
  local k
  for k in $(cm_key python) $(cm_key java); do
    oc patch configmap "$MCP_CM" -n "$APPS_NS" --type=json -p "[{\"op\":\"remove\",\"path\":\"/data/${k}\"}]" >/dev/null 2>&1 || true
  done
  if oc get llamastackdistribution -n "$PLAYGROUND_NS" -o name 2>/dev/null | grep -q .; then
    oc apply --server-side --force-conflicts --field-manager=maas-deploy -k "${ROOT_DIR}/platform/60-playground" >/dev/null 2>&1 || true
  fi
  ok "registry entries, namespace ${NS} removed, playground tracing reset (the MLflow experiment and its traces stay)"
}

deploy() {
  preflight
  apply_manifests
  # images are built once; ./deploy.sh mcp-servers build rebuilds them (after a code change)
  local s missing=()
  for s in "${SERVERS[@]}"; do
    oc get istag "coffee-stock-mcp-${s}:latest" -n "$NS" >/dev/null 2>&1 || missing+=("$s")
  done
  if (( ${#missing[@]} )); then build "${missing[@]}"; else ok "images already built (rebuild: ./deploy.sh mcp-servers build)"; fi
  wait_servers
  tracing
  register
  prepare
  urls
}

cmd=${1:-help}; shift || true
case "$cmd" in
  deploy)   deploy ;;
  build)    preflight; apply_manifests; build "$@"; wait_servers ;;
  tracing)  preflight; tracing ;;
  register) preflight; register ;;
  ask)      preflight; step "Playground question"; ask "$@" ;;
  prepare)  preflight; prepare ;;
  test)     test_demo ;;
  status)   status ;;
  urls)     urls ;;
  destroy)  destroy ;;
  *) awk '/^# =+$/ { if (++n == 2) exit; next } n == 1 { sub(/^# ?/, ""); print }' "${BASH_SOURCE[0]}" || true
     [[ "$cmd" == help || "$cmd" == -h ]] || exit 1 ;;
esac
