#!/usr/bin/env bash

# Usage:
#   patch-coredns.sh [OPTIONS]
#
# Options:
#   --node-selector-label <label>[,<label>...]   One or more key=value node labels for coredns
#                                                 pod scheduling.Two or more, comma-separated, are OR'd via node
#                                                 affinity instead -- coredns can schedule on any
#                                                 node carrying at least one of them.
#                                         Default: node-role.kubernetes.io/master=,node-role.kubernetes.io/control-plane=
#   --dns-hosts-sync-image-version <ver>  Cloud Pipeline build version for the dns-hosts-sync image.
#                                         Needs a version carrying epam/cloud-pipeline#5187 (CoreDNS
#                                         support); earlier ones only work with dnsmasq/kube-dns.
#                                         Default: 0.26
#
# Examples:
#   patch-coredns.sh
#   patch-coredns.sh --node-selector-label node-role.kubernetes.io/master=
#   patch-coredns.sh --node-selector-label node-role.kubernetes.io/master=,node-role.kubernetes.io/control-plane=
#   patch-coredns.sh --node-selector-label=kubernetes.io/hostname=my-node
#   patch-coredns.sh --node-selector-label kubernetes.io/hostname=my-node
#   patch-coredns.sh --dns-hosts-sync-image-version 0.26

set -e

_parse_args() {
  _COREDNS_NODE_SELECTOR_LABEL="node-role.kubernetes.io/master=,node-role.kubernetes.io/control-plane="
  _DNS_HOSTS_SYNC_IMAGE_VERSION="0.26"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --node-selector-label=*)          _COREDNS_NODE_SELECTOR_LABEL="${1#*=}" ;;
      --node-selector-label)            _COREDNS_NODE_SELECTOR_LABEL="$2"; shift ;;
      --dns-hosts-sync-image-version=*) _DNS_HOSTS_SYNC_IMAGE_VERSION="${1#*=}" ;;
      --dns-hosts-sync-image-version)   _DNS_HOSTS_SYNC_IMAGE_VERSION="$2"; shift ;;
      *) echo "WARNING: unknown argument '$1', ignoring" >&2 ;;
    esac
    shift
  done
  _DNS_HOSTS_SYNC_IMAGE="quay.io/lifescience/cloud-pipeline:dns-hosts-sync-${_DNS_HOSTS_SYNC_IMAGE_VERSION}"
}

_parse_args "$@"

# coredns's ServiceAccount needs to read Pod objects for the dns-hosts-sync sidecar
# (mirrors the "view" binding previously granted to the kube-dns ServiceAccount).
kubectl create clusterrolebinding coredns-viewer-binding \
                                            --clusterrole view \
                                            --user system:serviceaccount:kube-system:coredns

# Static hosts entries, patched in by Helm hooks across the charts (cp-edge, cp-docker-registry,
# cp-git, etc. — see lib.patchDNSScript / lib.patchDNSStaticScript). Name/key kept identical to the
# kube-dns era so none of those hooks need to change.
cat <<EOF | kubectl apply -f -
apiVersion: v1
kind: ConfigMap
metadata:
  name: cp-dnsmasq-hosts
  namespace: kube-system
data:
  hosts: ""
EOF

# Pin coredns to the requested node(s): a single label uses nodeSelector (AND match); multiple,
# comma-separated labels are OR'd via node affinity instead.
IFS=',' read -ra _COREDNS_NODE_SELECTOR_ENTRIES <<< "$_COREDNS_NODE_SELECTOR_LABEL"
if [ "${#_COREDNS_NODE_SELECTOR_ENTRIES[@]}" -le 1 ]; then
  _COREDNS_NODE_SELECTOR_KEY="${_COREDNS_NODE_SELECTOR_LABEL%%=*}"
  _COREDNS_NODE_SELECTOR_VALUE="${_COREDNS_NODE_SELECTOR_LABEL#*=}"
  kubectl patch deployment coredns \
              --namespace kube-system \
              --type=merge \
              -p="{\"spec\":{\"template\":{\"spec\":{\"nodeSelector\":{\"${_COREDNS_NODE_SELECTOR_KEY}\":\"${_COREDNS_NODE_SELECTOR_VALUE}\"}}}}}"
else
  _NODE_SELECTOR_TERMS=""
  for _entry in "${_COREDNS_NODE_SELECTOR_ENTRIES[@]}"; do
    _key="${_entry%%=*}"
    _value="${_entry#*=}"
    _NODE_SELECTOR_TERMS+="{\"matchExpressions\":[{\"key\":\"${_key}\",\"operator\":\"In\",\"values\":[\"${_value}\"]}]},"
  done
  kubectl patch deployment coredns \
              --namespace kube-system \
              --type=merge \
              -p="{\"spec\":{\"template\":{\"spec\":{\"affinity\":{\"nodeAffinity\":{\"requiredDuringSchedulingIgnoredDuringExecution\":{\"nodeSelectorTerms\":[${_NODE_SELECTOR_TERMS%,}]}}}}}}}"
fi

# Wire up:
#  - a "pods" emptyDir, written by the "pods" sidecar (dns-hosts-sync, in CoreDNS mode) with the
#    static cp-dnsmasq-hosts ConfigMap entries first and the dynamic per-pod hosts after, into the
#    one file CoreDNS's hosts plugin reads (it only accepts a single file, unlike dnsmasq's
#    --hostsdir). No merger container needed: the sidecar does this itself (epam/cloud-pipeline#5187).
#  - the coredns container reading that file read-only.
kubectl patch deployment coredns \
            --namespace kube-system \
            --type='json' \
            -p="[
                    {
                        \"op\": \"add\",
                        \"path\": \"/spec/template/spec/volumes/-\",
                        \"value\": {
                            \"configMap\": {
                                \"name\": \"cp-dnsmasq-hosts\",
                                \"optional\": true
                            },
                            \"name\": \"cp-dnsmasq-hosts\"
                        }
                    },
                    {
                        \"op\": \"add\",
                        \"path\": \"/spec/template/spec/volumes/-\",
                        \"value\": {
                            \"emptyDir\": {},
                            \"name\": \"cp-dnsmasq-pods\"
                        }
                    },
                    {
                        \"op\": \"add\",
                        \"path\": \"/spec/template/spec/containers/0/volumeMounts/-\",
                        \"value\": {
                            \"mountPath\": \"/etc/hosts.d/pods\",
                            \"name\": \"cp-dnsmasq-pods\",
                            \"readOnly\": true
                        }
                    },
                    {
                        \"op\": \"add\",
                        \"path\": \"/spec/template/spec/containers/-\",
                        \"value\": {
                            \"command\": [
                                \"python\",
                                \"/sync-hosts.py\"
                            ],
                            \"image\": \"${_DNS_HOSTS_SYNC_IMAGE}\",
                            \"imagePullPolicy\": \"IfNotPresent\",
                            \"name\": \"pods\",
                            \"env\": [
                                {
                                    \"name\": \"CP_DNSMASQ_SYNC_DNS_SERVER\",
                                    \"value\": \"coredns\"
                                },
                                {
                                    \"name\": \"CP_DNSMASQ_SYNC_STATIC_HOSTS_FILE\",
                                    \"value\": \"/etc/hosts.d/static/hosts\"
                                }
                            ],
                            \"volumeMounts\": [
                                {
                                    \"mountPath\": \"/etc/hosts.d/pods\",
                                    \"name\": \"cp-dnsmasq-pods\"
                                },
                                {
                                    \"mountPath\": \"/etc/hosts.d/static\",
                                    \"name\": \"cp-dnsmasq-hosts\",
                                    \"readOnly\": true
                                }
                            ]
                        }
                    }
                ]"

# Add a "hosts" block to the Corefile so names from the sidecar's file above resolve, falling
# through to the normal kubernetes/forward chain for everything else. Plugin execution order in
# CoreDNS is fixed internally (by plugin.cfg), so where this line sits in the file doesn't matter.
# ttl is kept low since pod IPs get reused, unlike the plugin's 3600s default.
_COREFILE=$(kubectl get configmap coredns --namespace kube-system -o jsonpath='{.data.Corefile}')
if ! grep -q 'hosts /etc/hosts.d/pods/hosts' <<< "$_COREFILE"; then
  _PATCHED_COREFILE=$(awk '
    /{/ && !done { print; print "    hosts /etc/hosts.d/pods/hosts {"; print "        ttl 5"; print "        fallthrough"; print "    }"; done=1; next }
    { print }
  ' <<< "$_COREFILE")
  kubectl create configmap coredns --namespace kube-system \
              --from-literal=Corefile="$_PATCHED_COREFILE" \
              --dry-run=client -o yaml | kubectl apply -f -
  kubectl rollout restart deployment coredns --namespace kube-system
fi
