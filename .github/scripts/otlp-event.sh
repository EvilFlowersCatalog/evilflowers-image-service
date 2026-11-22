#!/usr/bin/env bash
# Send one CI event to LGTM over OTLP/HTTP JSON: a log record (Loki) and, with SPAN_NAME, a span (Tempo).
#
# Contract: knowledge Proposals/CI-Deploy-Unification §"What it sends" (proposed, 2026-11-16). The emitter is CI,
# not the deployed service: service.name=github-actions, service.namespace=ci. Attribute names follow the OTel
# CICD, VCS and deployment semantic conventions, so the shared evilflowers-actions deploy.yml can replace this
# script without changing a query.
#
# Telemetry never fails the job: every error is a ::warning:: and exit 0.
#
# Env (required): EVENT_NAME (deployment | dependency.update), OUTCOME (succeeded | failed | unchanged), BODY,
#                 NAMESPACE (target k8s namespace), ENVIRONMENT (development | production).
# Env (optional): ATTRS       newline-separated key=value pairs added to the log record and the span
#                 SPAN_NAME   also send a span of that name (closed set: deploy)
#                 START_NS    span start, Unix ns (default: now); the end is now
#                 OTLP_FALLBACK_SELECTOR  pod label selector in NAMESPACE whose node's Alloy receives the event
#                             when the runner pod has neither ELVIRA_OTLP_HTTP_ENDPOINT nor HOST_IP (needs kubectl)
#
# Endpoint, first that is set: $ELVIRA_OTLP_HTTP_ENDPOINT (roles/github_runner, once applied), http://$HOST_IP:4318,
# http://<hostIP of a pod matching OTLP_FALLBACK_SELECTOR>:4318 (alloy-node runs on every node, host network).

set -uo pipefail

warn() { echo "::warning::otlp-event: $*"; exit 0; }

: "${EVENT_NAME:?}" "${OUTCOME:?}" "${BODY:?}" "${NAMESPACE:?}" "${ENVIRONMENT:?}"

endpoint="${ELVIRA_OTLP_HTTP_ENDPOINT:-}"
if [ -z "$endpoint" ] && [ -n "${HOST_IP:-}" ]; then
  endpoint="http://${HOST_IP}:4318"
fi
if [ -z "$endpoint" ] && [ -n "${OTLP_FALLBACK_SELECTOR:-}" ] && command -v kubectl >/dev/null; then
  node_ip=$(kubectl -n "$NAMESPACE" get pods -l "$OTLP_FALLBACK_SELECTOR" \
    -o jsonpath='{.items[0].status.hostIP}' 2>/dev/null || true)
  [ -n "$node_ip" ] && endpoint="http://${node_ip}:4318"
fi
[ -n "$endpoint" ] || warn "no OTLP endpoint (ELVIRA_OTLP_HTTP_ENDPOINT, HOST_IP, fallback pod); event not sent"
endpoint="${endpoint%/}"

# JSON string escaping for the few characters our values can carry.
esc() { local s=${1//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\t'/\\t}; printf '%s' "$s"; }
kv() { printf '{"key":"%s","value":{"stringValue":"%s"}}' "$(esc "$1")" "$(esc "$2")"; }
hex() { od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'; }

now_ns=$(date +%s%N)
start_ns="${START_NS:-$now_ns}"
trace_id=$(hex 16)
span_id=$(hex 8)

resource=$(printf '[%s,%s,%s,%s]' \
  "$(kv service.name github-actions)" \
  "$(kv service.namespace ci)" \
  "$(kv deployment.environment.name "$ENVIRONMENT")" \
  "$(kv k8s.namespace.name "$NAMESPACE")")

server="${GITHUB_SERVER_URL:-https://github.com}"
run_url="${server}/${GITHUB_REPOSITORY:-}/actions/runs/${GITHUB_RUN_ID:-}"
attrs=$(printf '%s,%s,%s,%s,%s,%s,%s,%s' \
  "$(kv event.name "$EVENT_NAME")" \
  "$(kv evilflowers.outcome "$OUTCOME")" \
  "$(kv vcs.repository.url.full "${server}/${GITHUB_REPOSITORY:-}")" \
  "$(kv vcs.ref.head.name "${GITHUB_REF_NAME:-}")" \
  "$(kv vcs.ref.head.revision "${GITHUB_SHA:-}")" \
  "$(kv cicd.pipeline.name "${GITHUB_WORKFLOW:-}")" \
  "$(kv cicd.pipeline.run.id "${GITHUB_RUN_ID:-}")" \
  "$(kv cicd.pipeline.run.url.full "$run_url")")
while IFS= read -r line; do
  [ -n "$line" ] || continue
  attrs="${attrs},$(kv "${line%%=*}" "${line#*=}")"
done <<< "${ATTRS:-}"

if [ "$OUTCOME" = failed ]; then sev_num=17 sev_text=ERROR span_status=2; else sev_num=9 sev_text=INFO span_status=1; fi
scope='{"name":"evilflowers-image-service/ci"}'

logs=$(printf '{"resourceLogs":[{"resource":{"attributes":%s},"scopeLogs":[{"scope":%s,"logRecords":[{"timeUnixNano":"%s","observedTimeUnixNano":"%s","severityNumber":%s,"severityText":"%s","body":{"stringValue":"%s"},"attributes":[%s],"traceId":"%s","spanId":"%s"}]}]}]}' \
  "$resource" "$scope" "$now_ns" "$now_ns" "$sev_num" "$sev_text" "$(esc "$BODY")" "$attrs" "$trace_id" "$span_id")

post() {
  curl -fsS --max-time 10 -o /dev/null -H 'Content-Type: application/json' --data-binary @- "${endpoint}/v1/$1"
}

echo "$logs" | post logs || warn "POST ${endpoint}/v1/logs failed; event not recorded in Loki"

if [ -n "${SPAN_NAME:-}" ]; then
  spans=$(printf '{"resourceSpans":[{"resource":{"attributes":%s},"scopeSpans":[{"scope":%s,"spans":[{"traceId":"%s","spanId":"%s","name":"%s","kind":1,"startTimeUnixNano":"%s","endTimeUnixNano":"%s","attributes":[%s],"status":{"code":%s}}]}]}]}' \
    "$resource" "$scope" "$trace_id" "$span_id" "$(esc "$SPAN_NAME")" "$start_ns" "$now_ns" "$attrs" "$span_status")
  echo "$spans" | post traces || warn "POST ${endpoint}/v1/traces failed; span not recorded in Tempo"
fi

echo "otlp-event: ${EVENT_NAME} ${OUTCOME} → ${endpoint} (trace ${trace_id})"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  echo "LGTM event \`${EVENT_NAME}\` (${OUTCOME}), trace \`${trace_id}\`." >> "$GITHUB_STEP_SUMMARY"
fi
