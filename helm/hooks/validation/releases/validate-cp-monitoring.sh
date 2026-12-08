#!/bin/bash
# Validation for cp-monitoring release.
# Reads VALUES_JSON from env. Outputs ERROR:/WARNING: lines to stdout.

function add_error   { printf 'ERROR: %s\n' "$1"; }
function add_warning { printf 'WARNING: %s\n' "$1"; }
function jq_val      { printf '%s' "${VALUES_JSON:-}" | jq -r "${1}" 2>/dev/null || true; }

# heapster is removed: a values file from before still sets these, and nothing reads them now.
# `heapster.enabled: false` switched the node and run metrics off; the collector, enabled by default, now writes them.
[ "$(jq_val '.monitoring.heapster.enabled == false and .monitoring.metricsCollector.enabled == null')" = "true" ] \
  && add_warning "monitoring.heapster.enabled is false, which switched the node and run metrics off: cp-metrics-collector, which replaces heapster, now collects them. Set monitoring.metricsCollector.enabled: false to keep them off"
for KEY in enabled metricResolution image service; do
  [ "$(jq_val ".monitoring.heapster.${KEY} != null")" = "true" ] \
    && add_warning "monitoring.heapster.${KEY} is set, but heapster is removed and cp-metrics-collector replaces it (monitoring.metricsCollector): remove the key"
done
# `// default` would also replace an explicit false.
COLLECTOR_ENABLED=$(jq_val 'if .monitoring.metricsCollector.enabled == null then true else .monitoring.metricsCollector.enabled end')
[ "$COLLECTOR_ENABLED" = "false" ] \
  && add_warning "monitoring.metricsCollector.enabled is false: no node and run metrics are collected (cp-heapster-elk still runs for the GPU stats while monitoring.monitoringSrv.enabled is true)"

HEAPSTER_DATA_PATH=$(jq_val '.monitoring.heapster.elk.dataHostPath // ""')
[ -z "$HEAPSTER_DATA_PATH" ] && add_warning "monitoring.heapster.elk.dataHostPath is empty; heapster ELK data will use the chart default host path"

VM_MONITOR_LOGS_PATH=$(jq_val '.monitoring.vmMonitor.logsHostPath // ""')
[ -z "$VM_MONITOR_LOGS_PATH" ] && add_warning "monitoring.vmMonitor.logsHostPath is empty; vm-monitor logs will use the chart default host path"
