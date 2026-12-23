#!/bin/bash
# Prepare node for Kubernetes: images, kubeadm/kubelet. Cluster is initialized on first boot via k8s-first-boot.service.
set -e

if [ -z "${CLOUD_PIPELINE_DISTRO_DIR:-}" ]; then
  echo "WARNING: CLOUD_PIPELINE_DISTRO_DIR is not set, falling back to /var/lib/cloud-pipeline/deploy" >&2
  CLOUD_PIPELINE_DISTRO_DIR="/var/lib/cloud-pipeline/deploy"
fi

_CP_BUILD_VERSION=$(tr -d '[:space:]' < "${CLOUD_PIPELINE_DISTRO_DIR}/helm/CP_BUILD_VERSION.txt")
_K8S_VERSION="1.37.1"
_K8S_MINOR="1.37"
_CALICO_VERSION="v3.33.0"
_CALICO_CANAL_SHA256="07cb3eaab0cd11c96e6c223c02fc7651c6fc1283337004973ee763d81c2d14e7"
_CRI_SOCKET="unix:///run/cri-dockerd.sock"

# kubelet/kubeadm/kubectl/cri-tools from the official public Kubernetes community package repo
cat > /etc/yum.repos.d/kubernetes.repo <<EOF
[kubernetes]
name=Kubernetes
baseurl=https://pkgs.k8s.io/core:/stable:/v${_K8S_MINOR}/rpm/
enabled=1
gpgcheck=1
gpgkey=https://pkgs.k8s.io/core:/stable:/v${_K8S_MINOR}/rpm/repodata/repomd.xml.key
EOF
yum install -y kubelet-${_K8S_VERSION} kubeadm-${_K8S_VERSION} kubectl-${_K8S_VERSION} cri-tools

systemctl start docker || { journalctl -xeu docker.service --no-pager >&2; journalctl -xeu containerd.service --no-pager >&2; exit 1; }
systemctl daemon-reload
systemctl enable docker
systemctl enable cri-docker.socket
systemctl enable kubelet
systemctl start cri-docker.socket
systemctl start kubelet

for _bootstrap in kubeadm-init-config.yaml.raw; do
  if [ ! -f "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/${_bootstrap}" ]; then
    echo "ERROR: missing ${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/${_bootstrap} (Packer file provisioner failed?)" >&2
    exit 1
  fi
done
export CP_KUBE_FLANNEL_CIDR="${CP_KUBE_FLANNEL_CIDR:-10.244.0.0/16}"
export CP_KUBE_NODE_CIDR_MASK="${CP_KUBE_NODE_CIDR_MASK:-26}"
export CP_KUBE_KUBELET_PORT="${CP_KUBE_KUBELET_PORT:-10250}"
envsubst '${CP_KUBE_FLANNEL_CIDR} ${CP_KUBE_KUBELET_PORT} ${CP_KUBE_NODE_CIDR_MASK}' < "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/kubeadm-init-config.yaml.raw" > "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/kubeadm-init-config.yaml"

# Upstream canal manifest, pinned by version + checksum (bump both together when upgrading Calico)
_CANAL_RAW="${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/canal.yaml.raw"
curl -fsSL "https://raw.githubusercontent.com/projectcalico/calico/${_CALICO_VERSION}/manifests/canal.yaml" -o "$_CANAL_RAW"
echo "${_CALICO_CANAL_SHA256}  ${_CANAL_RAW}" | sha256sum -c -
# upstream hardcodes the flannel network as 10.244.0.0/16
sed 's#"Network": "10.244.0.0/16"#"Network": "'"${CP_KUBE_FLANNEL_CIDR}"'"#' "$_CANAL_RAW" > "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/canal.yaml"
grep -qF "\"Network\": \"${CP_KUBE_FLANNEL_CIDR}\"" "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/canal.yaml" || { echo "ERROR: failed to set flannel network in canal.yaml" >&2; exit 1; }

chmod +x "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/patch-coredns.sh"

# Pre-pull images at build time so first boot has no internet dependency.
# Core control-plane images (kube-apiserver, kube-controller-manager, kube-scheduler, kube-proxy, etcd, coredns, pause):
kubeadm config images pull --kubernetes-version "v${_K8S_VERSION}" --cri-socket "${_CRI_SOCKET}"

# CNI images, parsed out of the rendered canal.yaml (Calico + Flannel):
grep -oE 'image: [^[:space:]]+' "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/canal.yaml" | awk '{print $2}' | sort -u | while read -r _image; do
  docker pull "$_image" || { echo "ERROR: failed to pull CNI image $_image"; exit 1; }
done

# cp-dns-hosts-sync sidecar images used by patch-coredns.sh; not fatal at build time since the
# exact dns-hosts-sync tag is only known once CP_BUILD_VERSION is substituted at first boot.
docker pull "busybox:1.36" || echo "WARNING: failed to pre-pull busybox:1.36" >&2
docker pull "quay.io/lifescience/cloud-pipeline:dns-hosts-sync-${_CP_BUILD_VERSION}" || echo "WARNING: failed to pre-pull dns-hosts-sync-${_CP_BUILD_VERSION}" >&2

# Configure the node via EC2 user data by appending to bootstrap.env:
#
#   #!/bin/bash
#   cat >> "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/bootstrap.env" <<'EOF'
#   ROLE=application-node          # omit or set "master-node" for the control plane node
#   CP_STORAGE_ID=fs-xxxxxxxxxxxxxxxxx
#   EOF
#
cat << 'BOOTSTRAPENV' > "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/bootstrap.env"
# Node role: "master-node" (default when unset), "control-plane-node" or "application-node".
# "control-plane-node" joins an existing cluster as an additional control-plane/etcd member
# (kubeadm join --control-plane) -- use it for HA (multi-master) clusters; the first
# control-plane node is always "master-node" (runs kubeadm init).
# ROLE=application-node
#
# EFS or Lustre filesystem ID to mount at /opt.
# For EFS:
# CP_STORAGE_TYPE=efs
# CP_STORAGE_ID=fs-xxxxxxxxxxxxxxxxx
# For Lustre:
# CP_STORAGE_TYPE=lustre
# CP_STORAGE_LUSTRE_DNS=fs-xxxxxxxxxxxxxxxxx.fsx.regions.amazonaws.com
# CP_STORAGE_LUSTRE_MOUNT=x1x12xx
#
# Number of application-nodes to wait for.
# When set, master-node removes join credentials from EFS as soon as all application-nodes
# and control-plane-nodes have joined instead of waiting for the 2h timer.
# The timer still fires as a fallback if not all of them join in time.
# APPLICATION_NODE_COUNT=1
#
# Number of additional control-plane-nodes to wait for (HA clusters only). Counted the same
# way as APPLICATION_NODE_COUNT above.
# CONTROL_PLANE_NODE_COUNT=0
#
# HA clusters only: load-balanced endpoint (host:port) in front of all control-plane nodes'
# kube-apiserver, set as kubeadm's controlPlaneEndpoint on master-node. Leave unset for a
# single control-plane node.
# CP_KUBE_CONTROL_PLANE_ENDPOINT=my-cluster-kube-api.internal:6443
#
# Extra node labels applied to application-nodes at kubelet registration time (comma-separated).
# cloud-pipeline/application-node=true is always set and cannot be overridden here.
# Default: the full set of Cloud Pipeline service labels (same set master-node gets by default)
# -- so in HA clusters, a surviving application-node can take over CP's own services too, not
# just the Kubernetes control plane, if the primary control-plane node goes down.
# CP_APPLICATION_NODE_LABELS=cloud-pipeline/cp-api-srv=true,cloud-pipeline/cp-edge=true,...
#
# Node labels applied to every master node (comma-separated key=value pairs) -- the primary
# master-node after kubeadm init, plus every additional control-plane-node after it joins;
# together they form the Kubernetes control plane. cloud-pipeline/region is always additionally
# set on the primary master-node regardless.
# When set, only these labels are applied. When unset, the full default set of Cloud Pipeline
# service labels is applied -- so by default every master (control-plane) node can run every CP
# service; add application-nodes and narrow this (and CP_APPLICATION_NODE_LABELS) to spread
# services out.
# CP_MASTER_NODE_LABELS=cloud-pipeline/cp-api-srv=true,cloud-pipeline/cp-edge=true
#
# Node selector label(s) (key=value, comma-separated = OR'd) used to pin coredns to a node.
# Default: node-role.kubernetes.io/master=,node-role.kubernetes.io/control-plane=
# KUBE_DNS_NODE_SELECTOR_LABEL=node-role.kubernetes.io/master=,node-role.kubernetes.io/control-plane=
BOOTSTRAPENV

# First-boot script: run kubeadm init (master-node) or kubeadm join (application-node)
cat << 'K8SBOOT' > /usr/local/bin/k8s-first-boot.sh
#!/bin/bash
set -e

source /etc/environment 2>/dev/null || true
if [ -z "${CLOUD_PIPELINE_DISTRO_DIR:-}" ]; then
  echo "WARNING: CLOUD_PIPELINE_DISTRO_DIR not found in /etc/environment, falling back to /var/lib/cloud-pipeline/deploy" >&2
  CLOUD_PIPELINE_DISTRO_DIR="/var/lib/cloud-pipeline/deploy"
fi

_BOOTSTRAP_ENV=${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/bootstrap.env
if [ -f "$_BOOTSTRAP_ENV" ]; then
  source "$_BOOTSTRAP_ENV"
fi

# Persist ROLE in /etc/environment so later, independently-launched processes (e.g. the
# dnf-automatic reboot hook, reboot.sh) can tell this node's role apart without re-reading
# bootstrap.env.
if ! grep -q '^ROLE=' /etc/environment 2>/dev/null; then
  echo "ROLE=${ROLE:-master-node}" >> /etc/environment
fi

CP_STORAGE_MOUNTED=0
CP_STORAGE_TYPE="${CP_STORAGE_TYPE:-efs}"
_CP_STORAGE_MOUNT_TIMEOUT="${CP_STORAGE_MOUNT_TIMEOUT:-300}"
_CP_STORAGE_MOUNT_POLL_INTERVAL=10
_CP_STORAGE_MOUNT_ITERATIONS=$(( _CP_STORAGE_MOUNT_TIMEOUT / _CP_STORAGE_MOUNT_POLL_INTERVAL ))

# Mount can fail on first boot if DNS/networking for the filesystem endpoint isn't fully
# up yet, even though network-online.target has already been reached. Retry for a while
# before giving up, and never let a failed mount take down the rest of first-boot.
_cp_mount_with_retry() {
  local _desc="$1"; shift
  local _i
  for _i in $(seq 1 "$_CP_STORAGE_MOUNT_ITERATIONS"); do
    if mount "$@" 2>&1; then
      return 0
    fi
    echo "WARNING: ${_desc} mount attempt ${_i}/${_CP_STORAGE_MOUNT_ITERATIONS} failed, retrying in ${_CP_STORAGE_MOUNT_POLL_INTERVAL}s..." >&2
    sleep "$_CP_STORAGE_MOUNT_POLL_INTERVAL"
  done
  return 1
}

if mountpoint -q /opt; then
  echo "/opt is already mounted, skipping mount (re-run of first-boot script?)"
  CP_STORAGE_MOUNTED=1
elif [ "${CP_STORAGE_TYPE}" == "efs" ]; then
  if [ -n "${CP_STORAGE_ID:-}" ]; then
    echo "Waiting up to ${_CP_STORAGE_MOUNT_TIMEOUT}s for EFS ${CP_STORAGE_ID} to become mountable at /opt..."
    if _cp_mount_with_retry "EFS ${CP_STORAGE_ID}" -t efs -o tls "${CP_STORAGE_ID}:/" /opt; then
      echo "EFS ${CP_STORAGE_ID} mounted at /opt"
      if ! grep -q "${CP_STORAGE_ID}" /etc/fstab; then
        echo "${CP_STORAGE_ID}:/ /opt efs _netdev,tls 0 0" >> /etc/fstab
      fi
      CP_STORAGE_MOUNTED=1
    else
      echo "ERROR: failed to mount EFS ${CP_STORAGE_ID} at /opt after ${_CP_STORAGE_MOUNT_TIMEOUT}s — continuing WITHOUT shared storage." >&2
      echo "  Kubernetes install/init will proceed, but join credentials and kubeconfig will not be published to EFS," >&2
      echo "  so application-nodes will not be able to auto-join. Investigate the mount manually, then re-run:" >&2
      echo "  sudo /usr/local/bin/k8s-first-boot.sh" >&2
    fi
  else
    echo "CP_STORAGE_ID not set; skipping core EFS mount"
  fi
elif [ "${CP_STORAGE_TYPE}" == "lustre" ]; then
  if [ -n "${CP_STORAGE_LUSTRE_DNS}" ] && [ -n "${CP_STORAGE_LUSTRE_MOUNT}" ]; then
    _lustre_mount_url="${CP_STORAGE_LUSTRE_DNS}@tcp:/${CP_STORAGE_LUSTRE_MOUNT}"
    echo "Waiting up to ${_CP_STORAGE_MOUNT_TIMEOUT}s for Lustre ${_lustre_mount_url} to become mountable at /opt..."
    if _cp_mount_with_retry "Lustre ${_lustre_mount_url}" -t lustre "$_lustre_mount_url" /opt -o defaults,noatime,flock,_netdev; then
      echo "Lustre ${_lustre_mount_url} mounted at /opt"
      if ! grep -q "${_lustre_mount_url}" /etc/fstab; then
        echo "${_lustre_mount_url} /opt lustre defaults,noatime,flock,_netdev 0 0" >> /etc/fstab
      fi
      CP_STORAGE_MOUNTED=1
    else
      echo "ERROR: failed to mount Lustre ${_lustre_mount_url} at /opt after ${_CP_STORAGE_MOUNT_TIMEOUT}s — continuing WITHOUT shared storage." >&2
      echo "  Kubernetes install/init will proceed, but join credentials and kubeconfig will not be published to the shared filesystem," >&2
      echo "  so application-nodes will not be able to auto-join. Investigate the mount manually, then re-run:" >&2
      echo "  sudo /usr/local/bin/k8s-first-boot.sh" >&2
    fi
  else
    echo "CP_STORAGE_LUSTRE_DNS and/or CP_STORAGE_LUSTRE_MOUNT not set; skipping core Lustre mount"
  fi
fi

if [ "${ROLE:-master-node}" = "application-node" ]; then
  if [ -f /etc/kubernetes/kubelet.conf ]; then
    echo "Node already joined, skipping first-boot join"
    exit 0
  fi

  _KUBE_JOIN_SECRETS_DIR="/opt/.temp_kube_join"
  _KUBE_JOIN_SECRETS_ENV="${_KUBE_JOIN_SECRETS_DIR}/join.env"
  _KUBE_JOIN_SECRETS_READY="${_KUBE_JOIN_SECRETS_DIR}/ready.txt"
  _KUBE_JOIN_POLL_INTERVAL=10
  _KUBE_JOIN_TIMEOUT="${CP_KUBE_JOIN_TIMEOUT:-600}"
  _KUBE_JOIN_ITERATIONS=$(( _KUBE_JOIN_TIMEOUT / _KUBE_JOIN_POLL_INTERVAL ))
  echo "Waiting up to ${_KUBE_JOIN_TIMEOUT}s for master-node to write join credentials to EFS (${_KUBE_JOIN_SECRETS_READY})..."
  for _i in $(seq 1 "$_KUBE_JOIN_ITERATIONS"); do
    [ -f "$_KUBE_JOIN_SECRETS_READY" ] && break
    sleep "$_KUBE_JOIN_POLL_INTERVAL"
  done
  if [ ! -f "$_KUBE_JOIN_SECRETS_READY" ]; then
    echo "WARNING: timed out after ${_KUBE_JOIN_TIMEOUT}s waiting for ${_KUBE_JOIN_SECRETS_READY}" >&2
    echo "  Possible causes: master-node not yet initialized, shared filesysted mount to /opt failed on master-node" >&2
    echo "  Continuing — join will fail below if credentials are still missing" >&2
  fi
  if [ -f "$_KUBE_JOIN_SECRETS_ENV" ]; then
    echo "Sourcing join credentials from EFS: ${_KUBE_JOIN_SECRETS_ENV}"
    source "$_KUBE_JOIN_SECRETS_ENV"
  else
    echo "WARNING: ${_KUBE_JOIN_SECRETS_ENV} not found on EFS — kubeadm join will fail" >&2
  fi

  # Set node labels via kubelet dropin before join so they are applied at node registration time.
  # CP_APPLICATION_NODE_LABELS can be set in bootstrap.env to override the default extra labels.
  # Default is the full CP service label set (same as master-node's default) so a surviving
  # application-node can take over CP's own services too if the primary goes down (HA clusters).
  _CP_DEFAULT_SERVICE_LABELS="cloud-pipeline/cp-api-srv=true,cloud-pipeline/cp-edge=true,cloud-pipeline/cp-idp=true,cloud-pipeline/cp-docker-registry=true,cloud-pipeline/cp-api-db=true,cloud-pipeline/cp-git=true,cloud-pipeline/cp-gitlab-db=true,cloud-pipeline/cp-git-sync=true,cloud-pipeline/cp-gitlab-reader=true,cloud-pipeline/cp-notifier=true,cloud-pipeline/cp-clair=true,cloud-pipeline/cp-docker-comp=true,cloud-pipeline/cp-search-elk-curator=true,cloud-pipeline/cp-search-elk=true,cloud-pipeline/cp-search-srv=true,cloud-pipeline/cp-heapster-elk=true,cloud-pipeline/cp-heapster=true,cloud-pipeline/cp-vm-monitor=true,cloud-pipeline/cp-monitoring-srv=true,cloud-pipeline/cp-billing-srv=true,cloud-pipeline/cp-redis=true,cloud-pipeline/cp-storage-lifecycle-service=true,cloud-pipeline/cp-dav=true,cloud-pipeline/cp-share-srv=true,cloud-pipeline/cp-run-policy-manager=true,cloud-pipeline/cp-storage-async-task-service=true,cloud-pipeline/cp-tinyproxy=true"
  _CP_APPLICATION_NODE_LABELS="${CP_APPLICATION_NODE_LABELS:-$_CP_DEFAULT_SERVICE_LABELS}"
  _CP_APPLICATION_NODE_LABELS_VALID=true
  IFS=',' read -ra _label_list <<< "$_CP_APPLICATION_NODE_LABELS"
  for _label in "${_label_list[@]}"; do
    _label_key="${_label%%=*}"
    _label_val="${_label#*=}"
    if [ "$_label_key" = "$_label" ]; then
      echo "WARNING: CP_APPLICATION_NODE_LABELS: '${_label}' is missing '=' separator, skipping" >&2
      _CP_APPLICATION_NODE_LABELS_VALID=false
      continue
    fi
    if ! echo "$_label_key" | grep -qE '^([a-zA-Z0-9][a-zA-Z0-9._-]{0,251}[a-zA-Z0-9]/)?[a-zA-Z0-9][a-zA-Z0-9._-]{0,61}[a-zA-Z0-9]$|^[a-zA-Z0-9]$'; then
      echo "WARNING: CP_APPLICATION_NODE_LABELS: key '${_label_key}' contains invalid characters or format, skipping" >&2
      _CP_APPLICATION_NODE_LABELS_VALID=false
      continue
    fi
    if [ -n "$_label_val" ] && ! echo "$_label_val" | grep -qE '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,61}[a-zA-Z0-9]$|^[a-zA-Z0-9]$'; then
      echo "WARNING: CP_APPLICATION_NODE_LABELS: value '${_label_val}' for key '${_label_key}' contains invalid characters, skipping" >&2
      _CP_APPLICATION_NODE_LABELS_VALID=false
      continue
    fi
  done
  if [ "$_CP_APPLICATION_NODE_LABELS_VALID" = false ]; then
    echo "WARNING: CP_APPLICATION_NODE_LABELS has invalid entries; falling back to the default service label set" >&2
    _CP_APPLICATION_NODE_LABELS="$_CP_DEFAULT_SERVICE_LABELS"
  fi
  echo "KUBELET_EXTRA_ARGS=--node-labels=cloud-pipeline/application-node=true,${_CP_APPLICATION_NODE_LABELS}" \
    >> /etc/sysconfig/kubelet
  systemctl daemon-reload

  # --node-name is intentionally omitted: on AL2023 kubeadm defaults to the EC2
  # private DNS hostname (ip-x-x-x-x.region.compute.internal), which is unique
  # and resolvable within the VPC — no override needed.
  kubeadm join "$K8S_JOIN_ENDPOINT" \
    --token "$K8S_JOIN_TOKEN" \
    --discovery-token-ca-cert-hash "$K8S_JOIN_CA_CERT_HASH" \
    --cri-socket unix:///run/cri-dockerd.sock \
    --ignore-preflight-errors=all

  # Point DNS at the cluster DNS (coredns, still exposed as the "kube-dns" Service for
  # backward compatibility) ClusterIP so in-cluster names resolve on this node.
  KUBE_CLUSTER_DNS="${K8S_DNS_IP:-10.96.0.10}"
  if [ -f /etc/systemd/resolved.conf ] && \
     systemctl list-unit-files 2>/dev/null | grep -q '^systemd-resolved\.service'; then
    if grep -qE '^[[:space:]]*#DNS=' /etc/systemd/resolved.conf; then
      sed -i "s/^[[:space:]]*#DNS=.*/DNS=${KUBE_CLUSTER_DNS}/" /etc/systemd/resolved.conf
    elif grep -qE '^[[:space:]]*DNS=' /etc/systemd/resolved.conf; then
      sed -i "s/^[[:space:]]*DNS=.*/DNS=${KUBE_CLUSTER_DNS}/" /etc/systemd/resolved.conf
    else
      awk -v d="DNS=${KUBE_CLUSTER_DNS}" \
        '/^\[Resolve\]/ { print; print d; next } { print }' \
        /etc/systemd/resolved.conf > /tmp/resolved.conf.new \
        && mv /tmp/resolved.conf.new /etc/systemd/resolved.conf
    fi
    systemctl restart systemd-resolved || true
  elif ! grep -q "nameserver ${KUBE_CLUSTER_DNS}" /etc/resolv.conf 2>/dev/null; then
    chattr -i /etc/resolv.conf 2>/dev/null || true
    sed -i '/^nameserver/d' /etc/resolv.conf
    echo "nameserver ${KUBE_CLUSTER_DNS}" >> /etc/resolv.conf
  fi

  if [ -f "${_KUBE_JOIN_SECRETS_DIR}/admin.conf" ]; then
    mkdir -p /root/.kube
    cp "${_KUBE_JOIN_SECRETS_DIR}/admin.conf" /root/.kube/config
    chmod 600 /root/.kube/config
    echo "Kubeconfig copied from EFS ${_KUBE_JOIN_SECRETS_DIR}/admin.conf"
  else
    echo "WARNING: ${_KUBE_JOIN_SECRETS_DIR}/admin.conf not found; skipping kubeconfig copy" >&2
  fi

  exit 0
fi

if [ "${ROLE:-master-node}" = "control-plane-node" ]; then
  if [ -f /etc/kubernetes/pki/ca.crt ]; then
    echo "Node already joined as control-plane, skipping first-boot join"
    exit 0
  fi

  _KUBE_JOIN_SECRETS_DIR="/opt/.temp_kube_join"
  _KUBE_JOIN_SECRETS_ENV="${_KUBE_JOIN_SECRETS_DIR}/join.env"
  _KUBE_JOIN_SECRETS_READY="${_KUBE_JOIN_SECRETS_DIR}/ready.txt"
  _KUBE_JOIN_POLL_INTERVAL=10
  _KUBE_JOIN_TIMEOUT="${CP_KUBE_JOIN_TIMEOUT:-600}"
  _KUBE_JOIN_ITERATIONS=$(( _KUBE_JOIN_TIMEOUT / _KUBE_JOIN_POLL_INTERVAL ))
  echo "Waiting up to ${_KUBE_JOIN_TIMEOUT}s for master-node to write join credentials to EFS (${_KUBE_JOIN_SECRETS_READY})..."
  for _i in $(seq 1 "$_KUBE_JOIN_ITERATIONS"); do
    [ -f "$_KUBE_JOIN_SECRETS_READY" ] && break
    sleep "$_KUBE_JOIN_POLL_INTERVAL"
  done
  if [ ! -f "$_KUBE_JOIN_SECRETS_READY" ]; then
    echo "WARNING: timed out after ${_KUBE_JOIN_TIMEOUT}s waiting for ${_KUBE_JOIN_SECRETS_READY}" >&2
    echo "  Possible causes: master-node not yet initialized, shared filesysted mount to /opt failed on master-node" >&2
    echo "  Continuing — join will fail below if credentials are still missing" >&2
  fi
  if [ -f "$_KUBE_JOIN_SECRETS_ENV" ]; then
    echo "Sourcing join credentials from EFS: ${_KUBE_JOIN_SECRETS_ENV}"
    source "$_KUBE_JOIN_SECRETS_ENV"
  else
    echo "WARNING: ${_KUBE_JOIN_SECRETS_ENV} not found on EFS — kubeadm join will fail" >&2
  fi

  # --node-name is intentionally omitted: on AL2023 kubeadm defaults to the EC2
  # private DNS hostname (ip-x-x-x-x.region.compute.internal), which is unique
  # and resolvable within the VPC — no override needed.
  kubeadm join "$K8S_JOIN_ENDPOINT" \
    --token "$K8S_JOIN_TOKEN" \
    --discovery-token-ca-cert-hash "$K8S_JOIN_CA_CERT_HASH" \
    --cri-socket unix:///run/cri-dockerd.sock \
    --control-plane \
    --certificate-key "$K8S_JOIN_CERTIFICATE_KEY" \
    --ignore-preflight-errors=all

  # Point DNS at kube-dns ClusterIP so in-cluster names resolve on this node.
  KUBE_CLUSTER_DNS="${K8S_DNS_IP:-10.96.0.10}"
  if [ -f /etc/systemd/resolved.conf ] && \
     systemctl list-unit-files 2>/dev/null | grep -q '^systemd-resolved\.service'; then
    if grep -qE '^[[:space:]]*#DNS=' /etc/systemd/resolved.conf; then
      sed -i "s/^[[:space:]]*#DNS=.*/DNS=${KUBE_CLUSTER_DNS}/" /etc/systemd/resolved.conf
    elif grep -qE '^[[:space:]]*DNS=' /etc/systemd/resolved.conf; then
      sed -i "s/^[[:space:]]*DNS=.*/DNS=${KUBE_CLUSTER_DNS}/" /etc/systemd/resolved.conf
    else
      awk -v d="DNS=${KUBE_CLUSTER_DNS}" \
        '/^\[Resolve\]/ { print; print d; next } { print }' \
        /etc/systemd/resolved.conf > /tmp/resolved.conf.new \
        && mv /tmp/resolved.conf.new /etc/systemd/resolved.conf
    fi
    systemctl restart systemd-resolved || true
  elif ! grep -q "nameserver ${KUBE_CLUSTER_DNS}" /etc/resolv.conf 2>/dev/null; then
    chattr -i /etc/resolv.conf 2>/dev/null || true
    sed -i '/^nameserver/d' /etc/resolv.conf
    echo "nameserver ${KUBE_CLUSTER_DNS}" >> /etc/resolv.conf
  fi

  mkdir -p /root/.kube
  \cp /etc/kubernetes/admin.conf /root/.kube/config
  chmod 600 /root/.kube/config

  # Apply the same CP service labels as master-node, to this node only (self-hostname, no
  # race with other nodes still joining) -- see CP_MASTER_NODE_LABELS in bootstrap.env.
  _JOINED_NODE_NAME="$(hostname)"
  _CP_DEFAULT_SERVICE_LABELS="cloud-pipeline/cp-api-srv=true,cloud-pipeline/cp-edge=true,cloud-pipeline/cp-idp=true,cloud-pipeline/cp-docker-registry=true,cloud-pipeline/cp-api-db=true,cloud-pipeline/cp-git=true,cloud-pipeline/cp-gitlab-db=true,cloud-pipeline/cp-git-sync=true,cloud-pipeline/cp-gitlab-reader=true,cloud-pipeline/cp-notifier=true,cloud-pipeline/cp-clair=true,cloud-pipeline/cp-docker-comp=true,cloud-pipeline/cp-search-elk-curator=true,cloud-pipeline/cp-search-elk=true,cloud-pipeline/cp-search-srv=true,cloud-pipeline/cp-heapster-elk=true,cloud-pipeline/cp-heapster=true,cloud-pipeline/cp-vm-monitor=true,cloud-pipeline/cp-monitoring-srv=true,cloud-pipeline/cp-billing-srv=true,cloud-pipeline/cp-redis=true,cloud-pipeline/cp-storage-lifecycle-service=true,cloud-pipeline/cp-dav=true,cloud-pipeline/cp-share-srv=true,cloud-pipeline/cp-run-policy-manager=true,cloud-pipeline/cp-storage-async-task-service=true,cloud-pipeline/cp-tinyproxy=true"

  if [ -n "${CP_MASTER_NODE_LABELS:-}" ]; then
    _CP_MASTER_NODE_LABELS_VALID=true
    IFS=',' read -ra _label_list <<< "$CP_MASTER_NODE_LABELS"
    for _label in "${_label_list[@]}"; do
      _label_key="${_label%%=*}"
      _label_val="${_label#*=}"
      if [ "$_label_key" = "$_label" ]; then
        echo "WARNING: CP_MASTER_NODE_LABELS: '${_label}' is missing '=' separator, skipping" >&2
        _CP_MASTER_NODE_LABELS_VALID=false
        continue
      fi
      if ! echo "$_label_key" | grep -qE '^([a-zA-Z0-9][a-zA-Z0-9._-]{0,251}[a-zA-Z0-9]/)?[a-zA-Z0-9][a-zA-Z0-9._-]{0,61}[a-zA-Z0-9]$|^[a-zA-Z0-9]$'; then
        echo "WARNING: CP_MASTER_NODE_LABELS: key '${_label_key}' contains invalid characters or format, skipping" >&2
        _CP_MASTER_NODE_LABELS_VALID=false
        continue
      fi
      if [ -n "$_label_val" ] && ! echo "$_label_val" | grep -qE '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,61}[a-zA-Z0-9]$|^[a-zA-Z0-9]$'; then
        echo "WARNING: CP_MASTER_NODE_LABELS: value '${_label_val}' for key '${_label_key}' contains invalid characters, skipping" >&2
        _CP_MASTER_NODE_LABELS_VALID=false
        continue
      fi
    done
    if [ "$_CP_MASTER_NODE_LABELS_VALID" = false ]; then
      echo "WARNING: CP_MASTER_NODE_LABELS has invalid entries; falling back to default labels" >&2
      CP_MASTER_NODE_LABELS=""
    fi
  fi

  if [ -n "${CP_MASTER_NODE_LABELS:-}" ]; then
    echo "Applying custom control-plane-node labels: ${CP_MASTER_NODE_LABELS}"
    IFS=',' read -ra _label_list <<< "$CP_MASTER_NODE_LABELS"
    for _label in "${_label_list[@]}"; do
      kubectl label node "$_JOINED_NODE_NAME" "$_label" --overwrite
    done
  else
    IFS=',' read -ra _label_list <<< "$_CP_DEFAULT_SERVICE_LABELS"
    for _label in "${_label_list[@]}"; do
      kubectl label node "$_JOINED_NODE_NAME" "$_label" --overwrite
    done
  fi

  exit 0
fi

# master-node path (ROLE=master-node or unset)
if [ -f /etc/kubernetes/pki/ca.crt ]; then
  echo "Kubernetes already initialized, skipping first-boot init"
  exit 0
fi

_KUBEADM_INIT_CONFIG="${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/kubeadm-init-config.yaml"
# HA clusters only: kubeadm bakes the load-balanced endpoint into the API server's own cert
# SANs, so this must happen before kubeadm init runs. Left out entirely for single
# control-plane clusters (CP_KUBE_CONTROL_PLANE_ENDPOINT unset) -- no behavior change there.
if [ -n "${CP_KUBE_CONTROL_PLANE_ENDPOINT:-}" ]; then
  sed -i "/^kind: ClusterConfiguration/a controlPlaneEndpoint: \"${CP_KUBE_CONTROL_PLANE_ENDPOINT}\"" "$_KUBEADM_INIT_CONFIG"
fi

_KUBEADM_INIT_LOG=/var/log/kubeadm-init.log
# --upload-certs uploads the control-plane PKI material to a time-limited (2h) Secret so
# additional control-plane-nodes can fetch it via `kubeadm join --control-plane`; the printed
# certificate key is parsed out of the log below. Harmless no-op for single control-plane
# clusters -- nothing ever reads the uploaded Secret if no other node joins as control-plane.
kubeadm init --config "$_KUBEADM_INIT_CONFIG" --upload-certs --ignore-preflight-errors=all > "$_KUBEADM_INIT_LOG" 2>&1
cat "$_KUBEADM_INIT_LOG"
_CP_CERTIFICATE_KEY="$(grep -oE '[0-9a-f]{64}' "$_KUBEADM_INIT_LOG" | head -1)"

# This node's own name, used below to scope node labels to this node only -- important in HA
# clusters, where additional control-plane-nodes may join (and already show up in `kubectl
# get nodes`) while this script is still running the steps below.
_PRIMARY_NODE_NAME="$(hostname)"

mkdir -p /root/.kube
\cp /etc/kubernetes/admin.conf /root/.kube/config

# Write join credentials to EFS so application-nodes can bootstrap automatically.
# Layout: /opt/.temp_kube_join/join.env   (sourceable env file with join vars)
#         /opt/.temp_kube_join/admin.conf (cluster-admin kubeconfig for the application-node)
#         /opt/.temp_kube_join/ready.txt  (written last; signals files are safe to read)
if [ "${CP_STORAGE_MOUNTED}" -eq 1 ]; then
  _KUBE_JOIN_SECRETS_DIR="/opt/.temp_kube_join"
  mkdir -p "$_KUBE_JOIN_SECRETS_DIR"
  chmod 700 "$_KUBE_JOIN_SECRETS_DIR"

  # --print-join-command computes token, CA hash, and endpoint in one shot.
  # Output format: kubeadm join <endpoint> --token <token> --discovery-token-ca-cert-hash sha256:<hash>
  _JOIN_CMD="$(kubeadm token create --print-join-command --ttl 24h)"
  _MASTER_NODE_ENDPOINT="$(echo "$_JOIN_CMD" | awk '{print $3}')"
  _JOIN_TOKEN="$(echo "$_JOIN_CMD"      | sed 's/.*--token \([^ ]*\).*/\1/')"
  _CA_HASH="$(echo "$_JOIN_CMD"         | sed 's/.*--discovery-token-ca-cert-hash \([^ ]*\).*/\1/')"

  cat > "$_KUBE_JOIN_SECRETS_DIR/join.env" <<EOF
K8S_JOIN_ENDPOINT=${_MASTER_NODE_ENDPOINT}
K8S_JOIN_TOKEN=${_JOIN_TOKEN}
K8S_JOIN_CA_CERT_HASH=${_CA_HASH}
K8S_JOIN_CERTIFICATE_KEY=${_CP_CERTIFICATE_KEY}
EOF
  chmod 600 "$_KUBE_JOIN_SECRETS_DIR/join.env"

  # Application-nodes copy this directly — no SSH needed.
  cp /root/.kube/config "$_KUBE_JOIN_SECRETS_DIR/admin.conf"
  chmod 644 "$_KUBE_JOIN_SECRETS_DIR/admin.conf"
  # Signal to application-nodes that all join files are fully written and safe to read.
  echo "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_KUBE_JOIN_SECRETS_DIR/ready.txt"
  echo "Join credentials written to EFS at ${_KUBE_JOIN_SECRETS_DIR}/join.env"

  cat > /usr/local/bin/kube-join-watcher.sh <<EOF
#!/bin/bash
_APPLICATION_NODE_COUNT=${APPLICATION_NODE_COUNT:-0}
_CONTROL_PLANE_NODE_COUNT=${CONTROL_PLANE_NODE_COUNT:-0}
_OTHER_NODE_COUNT=\$(( _APPLICATION_NODE_COUNT + _CONTROL_PLANE_NODE_COUNT ))
_EXPECTED_TOTAL=\$(( _OTHER_NODE_COUNT + 1 ))
_DIR=${_KUBE_JOIN_SECRETS_DIR}
_TIMEOUT=7200
_POLL=10
_elapsed=0

_do_cleanup() {
  if [ -f "\$_DIR/join.env" ]; then
    _token=\$(grep '^K8S_JOIN_TOKEN=' "\$_DIR/join.env" | cut -d= -f2-)
    _token_id=\${_token%%.*}
    if [ -n "\$_token_id" ]; then
      kubectl delete secret "bootstrap-token-\${_token_id}" -n kube-system 2>/dev/null \
        && echo "kube-join-watcher: deleted bootstrap token \${_token_id}" \
        || echo "WARNING: kube-join-watcher: failed to delete bootstrap token \${_token_id}" >&2
    fi
  fi
  rm -rf "\$_DIR"
}

# Counts every node in the cluster (application-nodes and, for HA clusters, additional
# control-plane-nodes) rather than filtering by a label -- simpler, and equivalent to the old
# application-node-only label count whenever _CONTROL_PLANE_NODE_COUNT is 0.
while [ \$_elapsed -lt \$_TIMEOUT ]; do
  if [ "\$_OTHER_NODE_COUNT" -gt 0 ]; then
    _joined=\$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
    if [ "\$_joined" -ge "\$_EXPECTED_TOTAL" ]; then
      echo "kube-join-watcher: all \$_OTHER_NODE_COUNT node(s) joined the master-node — removing \$_DIR"
      _do_cleanup
      exit 0
    fi
  fi
  sleep \$_POLL
  _elapsed=\$(( _elapsed + _POLL ))
done

if [ "\$_OTHER_NODE_COUNT" -gt 0 ]; then
  _joined=\$(kubectl get nodes --no-headers 2>/dev/null | wc -l | tr -d ' ')
  echo "WARNING: kube-join-watcher: 2h elapsed — only \$_joined/\$_EXPECTED_TOTAL node(s) joined; removing \$_DIR anyway" >&2
else
  echo "kube-join-watcher: 2h elapsed — removing \$_DIR"
fi
_do_cleanup
EOF
  chmod +x /usr/local/bin/kube-join-watcher.sh

  systemctl start kube-join-watcher.service || echo "WARNING: kube-join-watcher failed to start; join credentials will remain on EFS until manual cleanup" >&2
  if { [ -n "${APPLICATION_NODE_COUNT:-}" ] && [ "${APPLICATION_NODE_COUNT}" -gt 0 ] 2>/dev/null; } || { [ -n "${CONTROL_PLANE_NODE_COUNT:-}" ] && [ "${CONTROL_PLANE_NODE_COUNT}" -gt 0 ] 2>/dev/null; }; then
    echo "Join credential watcher started (expecting ${APPLICATION_NODE_COUNT:-0} application-node(s) and ${CONTROL_PLANE_NODE_COUNT:-0} control-plane-node(s))"
  else
    echo "Join credential watcher started (APPLICATION_NODE_COUNT/CONTROL_PLANE_NODE_COUNT not set; will clean up after 2h)"
  fi
else
  echo "Shared filesystem is not mounted, see mount errors above; skipping join credential generation"
fi

kubectl apply -f "${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/canal.yaml"

_KUBE_DNS_NODE_SELECTOR_LABEL="${KUBE_DNS_NODE_SELECTOR_LABEL:-node-role.kubernetes.io/master=,node-role.kubernetes.io/control-plane=}"
# Only needed for a single custom label -- kubeadm already applies both default labels itself.
if [[ "$_KUBE_DNS_NODE_SELECTOR_LABEL" != *,* ]]; then
  _KUBE_DNS_NODE_SELECTOR_KEY="${_KUBE_DNS_NODE_SELECTOR_LABEL%%=*}"
  _KUBE_DNS_NODE_SELECTOR_VALUE="${_KUBE_DNS_NODE_SELECTOR_LABEL#*=}"
  kubectl label nodes --all "${_KUBE_DNS_NODE_SELECTOR_KEY}=${_KUBE_DNS_NODE_SELECTOR_VALUE}" --overwrite
fi

"${CLOUD_PIPELINE_DISTRO_DIR}/k8s-bootstrap/patch-coredns.sh" --node-selector-label="${_KUBE_DNS_NODE_SELECTOR_LABEL}" --dns-hosts-sync-image-version="__CP_DNS_HOSTS_SYNC_IMAGE_VERSION__"

echo "Wait for kube-dns Service ClusterIP to be available"
for _i in $(seq 1 60); do
  KUBE_CLUSTER_DNS=$(kubectl get svc -n kube-system kube-dns -o jsonpath='{.spec.clusterIP}' 2>/dev/null || true)
  [ -n "$KUBE_CLUSTER_DNS" ] && break
  sleep 2
done
KUBE_CLUSTER_DNS="${KUBE_CLUSTER_DNS:-10.96.0.10}"

if [ -f /etc/systemd/resolved.conf ]; then
  if grep -qE '^[[:space:]]*#DNS=' /etc/systemd/resolved.conf; then
    sed -i "s/^[[:space:]]*#DNS=.*/DNS=${KUBE_CLUSTER_DNS}/" /etc/systemd/resolved.conf
  elif grep -qE '^[[:space:]]*DNS=' /etc/systemd/resolved.conf; then
    sed -i "s/^[[:space:]]*DNS=.*/DNS=${KUBE_CLUSTER_DNS}/" /etc/systemd/resolved.conf
  else
    awk -v d="DNS=${KUBE_CLUSTER_DNS}" '/^\[Resolve\]/ { print; print d; next } { print }' /etc/systemd/resolved.conf > /tmp/resolved.conf.new \
      && mv /tmp/resolved.conf.new /etc/systemd/resolved.conf
  fi
  if systemctl list-unit-files 2>/dev/null | grep -q '^systemd-resolved\.service'; then
    systemctl restart systemd-resolved || true
  fi
fi

kubectl create clusterrolebinding owner-cluster-admin-binding \
    --clusterrole cluster-admin \
    --user system:serviceaccount:default:default

for _i in $(seq 1 90); do
  if kubectl get nodes --request-timeout=10s -o name 2>/dev/null | grep -q '^node/'; then
    break
  fi
  sleep 2
done
kubectl label node "$_PRIMARY_NODE_NAME" "cloud-pipeline/region=__CP_NODE_REGION__" --overwrite

# kubeadm no longer applies this deprecated label itself; kept for backward compatibility.
kubectl label node "$_PRIMARY_NODE_NAME" node-role.kubernetes.io/master= --overwrite

if [ -n "${CP_MASTER_NODE_LABELS:-}" ]; then
  _CP_MASTER_NODE_LABELS_VALID=true
  IFS=',' read -ra _label_list <<< "$CP_MASTER_NODE_LABELS"
  for _label in "${_label_list[@]}"; do
    _label_key="${_label%%=*}"
    _label_val="${_label#*=}"
    if [ "$_label_key" = "$_label" ]; then
      echo "WARNING: CP_MASTER_NODE_LABELS: '${_label}' is missing '=' separator, skipping" >&2
      _CP_MASTER_NODE_LABELS_VALID=false
      continue
    fi
    if ! echo "$_label_key" | grep -qE '^([a-zA-Z0-9][a-zA-Z0-9._-]{0,251}[a-zA-Z0-9]/)?[a-zA-Z0-9][a-zA-Z0-9._-]{0,61}[a-zA-Z0-9]$|^[a-zA-Z0-9]$'; then
      echo "WARNING: CP_MASTER_NODE_LABELS: key '${_label_key}' contains invalid characters or format, skipping" >&2
      _CP_MASTER_NODE_LABELS_VALID=false
      continue
    fi
    if [ -n "$_label_val" ] && ! echo "$_label_val" | grep -qE '^[a-zA-Z0-9][a-zA-Z0-9._-]{0,61}[a-zA-Z0-9]$|^[a-zA-Z0-9]$'; then
      echo "WARNING: CP_MASTER_NODE_LABELS: value '${_label_val}' for key '${_label_key}' contains invalid characters, skipping" >&2
      _CP_MASTER_NODE_LABELS_VALID=false
      continue
    fi
  done
  if [ "$_CP_MASTER_NODE_LABELS_VALID" = false ]; then
    echo "WARNING: CP_MASTER_NODE_LABELS has invalid entries; falling back to default labels" >&2
    CP_MASTER_NODE_LABELS=""
  fi
fi

if [ -n "${CP_MASTER_NODE_LABELS:-}" ]; then
  echo "Applying custom master-node labels: ${CP_MASTER_NODE_LABELS}"
  IFS=',' read -ra _label_list <<< "$CP_MASTER_NODE_LABELS"
  for _label in "${_label_list[@]}"; do
    kubectl label node "$_PRIMARY_NODE_NAME" "$_label" --overwrite
  done
else
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-api-srv=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-edge=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-idp=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-docker-registry=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-api-db=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-git=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-gitlab-db=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-git-sync=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-gitlab-reader=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-notifier=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-clair=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-docker-comp=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-search-elk-curator=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-search-elk=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-search-srv=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-heapster-elk=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-heapster=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-vm-monitor=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-monitoring-srv=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-billing-srv=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-redis=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-storage-lifecycle-service=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-dav=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-share-srv=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-run-policy-manager=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-storage-async-task-service=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/cp-tinyproxy=true --overwrite
  kubectl label node "$_PRIMARY_NODE_NAME" cloud-pipeline/application-node=true --overwrite
fi
K8SBOOT

echo "CP_CLOUD_PIPELINE_NODE_REGION: $CP_CLOUD_PIPELINE_NODE_REGION"
sed -i "s/__CP_NODE_REGION__/${CP_CLOUD_PIPELINE_NODE_REGION}/" /usr/local/bin/k8s-first-boot.sh
sed -i "s/__CP_DNS_HOSTS_SYNC_IMAGE_VERSION__/${_CP_BUILD_VERSION}/" /usr/local/bin/k8s-first-boot.sh
chmod +x /usr/local/bin/k8s-first-boot.sh

# Systemd unit: run once after network is up
cat << 'K8SSVC' > /etc/systemd/system/k8s-first-boot.service
[Unit]
Description=Kubernetes first-boot init (kubeadm init)
After=network-online.target docker.service cri-docker.socket kubelet.service remote-fs.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
User=root
ExecStart=/usr/local/bin/k8s-first-boot.sh
TimeoutStartSec=1800

[Install]
WantedBy=multi-user.target
K8SSVC
cat > /etc/systemd/system/kube-join-watcher.service <<'WATCHERSVC'
[Unit]
Description=Watch for all Kubernetes application-nodes to join then clean up join credentials

[Service]
Type=simple
Environment=KUBECONFIG=/root/.kube/config
ExecStart=/usr/local/bin/kube-join-watcher.sh
WATCHERSVC

systemctl daemon-reload
systemctl enable k8s-first-boot.service
