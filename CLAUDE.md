# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repository does

Infrastructure-as-code for deploying [Cloud Pipeline](https://github.com/epam/cloud-pipeline) — a bioinformatics
platform — onto a Kubernetes cluster on AWS. It has three layers:

1. **`packer/`** — Builds an AWS AMI (Amazon Linux 2023) with Kubernetes pre-installed. During the build, the entire
   `helm/` directory is copied to `/var/lib/cloud-pipeline/deploy/helm` on the AMI. On first boot the instance runs
   `kubeadm init` via a systemd service (`k8s-first-boot.service`).
2. **`infra/`** — Documents (and operators provision) the AWS infrastructure: EC2 instances, EFS/FSx shared
   filesystem, VPC/security group, IAM profile, S3 buckets. Each EC2 instance receives its role via user data that
   appends to `bootstrap.env`.
3. **`helm/`** — Helmfile-driven Helm charts that deploy Cloud Pipeline into that cluster. This is the primary working
   area.

**Full deployment sequence:** build AMI (`packer build`) → provision infrastructure (EC2 + EFS) → launch instances
with user data (node role, storage ID) → `k8s-first-boot.service` runs `kubeadm init`/`join` → generate PKI secrets
(`helm/prerequisites/`) → `helmfile apply`.

---

## Helm deployment

### Commands

All commands run from `/var/lib/cloud-pipeline/deploy/helm` on the EC2 instance (or the repo's `helm/` directory
locally). The `helmfile` binary is vendored at `helm/helmfile`.

```bash
# Required env var for diff plugin compatibility
export HELM_DIFF_IGNORE_UNKNOWN_FLAGS="true"

# Render all releases without applying
helmfile template

# Preview changes before applying
helmfile diff

# Deploy all releases in dependency order
helmfile apply

# Deploy a specific release only
helmfile apply --selector name=cp-api-srv

# Target a custom values file (default: values.yaml)
HELMFILE_VALUES=my-values.yaml helmfile apply
```

Helm charts depend on the `lib` library chart (`helm/cloud-pipeline/lib/`). After adding/changing `lib`, update
dependent charts:

```bash
helm dependency update helm/cloud-pipeline/cp-api-srv
helm dependency update helm/cloud-pipeline/cp-idp
# ...repeat for each chart with a lib dependency
```

### Packer AMI build

`packer/aws/` has two independent builds:

- **`application_node`** — the cluster-node AMI (what the rest of this doc means by "the AMI"). Pre-installs:
    Docker 20.10.24 + cri-dockerd (CRI shim so kubelet 1.24+ can keep using Docker as the real engine), Helm v3.3.4,
    Helmfile v1.4.1, helm-diff v3.4.2, jq, amazon-efs-utils, lustre-client, kubeadm/kubelet/kubectl v1.37.1 (from the
    public `pkgs.k8s.io` repo). Pre-pulled images: Calico/Flannel (canal v3.33.0 — the manifest is downloaded from upstream at build time, pinned by
    version + sha256 in `common/scripts/install_kubernetes.sh`; bump both together to upgrade), core control-plane images (etcd,
    coredns, pause, kube-proxy, ...). Cluster DNS is CoreDNS (kubeadm no longer supports kube-dns), still exposed as
    the `kube-dns` Service for backward compatibility. kube-apiserver's `--service-node-port-range` is set via the
    kubeadm config file. Also configures `dnf-automatic`
    (`common/scripts/install_security_patches.sh`) to unattended-install OS security patches on a schedule,
    excluding `kube*`, `docker*`, `container*`, `runc*` packages so the pinned k8s/container-runtime stack is
    never touched. Schedule defaults to weekly (Sunday 09:00 UTC), set at build time via the
    `security_patch_schedule` packer variable (a systemd `OnCalendar` expression). To change the schedule on an
    already-running instance without rebuilding the AMI, edit
    `/etc/systemd/system/dnf-automatic.timer.d/override.conf` and run `systemctl daemon-reload`.
    AL2023's `dnf-automatic` has no native reboot-after-update support (predates upstream dnf 4.15.0), so
    `smart-restart` is installed alongside it: it detects whether an applied update actually needs a reboot and
    (via a `dnf-automatic.service.d` drop-in) hands off to `common/scripts/reboot/reboot.sh`, which runs the
    node-role-specific scripts under `pre_reboot_scripts/` (symlinked in by terraform; see
    `infra/terraform/modules/cp-cluster/pre-reboot-scripts-sync.tf`) before rebooting.

  ```bash
  cd packer/aws/application_node
  # Fill in variables.auto.pkrvars.hcl first (vpc_id, subnet_id, instance_type, security_group_id, region), then:
  packer build .
  ```

  Record the resulting AMI ID — it is needed in the EC2 launch configuration for all cluster nodes.

- **`worker_node`** — separate CPU/GPU AMIs for the compute instances Cloud Pipeline launches dynamically to
  run pipeline jobs (unrelated to the k8s cluster nodes above).

  ```bash
  cd packer/aws/worker_node
  packer init .
  packer build .                  # or -only='*.cpu' / -only='*.gpu'
  ```

  Record the resulting AMI ID(s) — needed in `CP_POST_DEPLOY_CLUSTER_NETWORKS_SPEC`
  (`postDeploy.hooks[name=ApplyClusterNetworksConfig].data`) in `values.yaml`.

---

## Infrastructure and node bootstrap

Every node determines its role at first boot from
`/var/lib/cloud-pipeline/deploy/k8s-bootstrap/bootstrap.env`. The AMI ships a commented-out skeleton; supply
real values by appending via **EC2 user data**:

```bash
#!/bin/bash
cat >> /var/lib/cloud-pipeline/deploy/k8s-bootstrap/bootstrap.env <<'EOF'
ROLE=master-node           # master-node (default), control-plane-node (HA only), or application-node
CP_STORAGE_TYPE=efs
CP_STORAGE_ID=fs-xxxxxxxxxxxxxxxxx
APPLICATION_NODE_COUNT=2   # master waits until this many nodes join, then cleans up credentials
EOF
```

Key `bootstrap.env` variables:

| Variable                                            | Default                          | Description                                                                                                    |
|-----------------------------------------------------|----------------------------------|----------------------------------------------------------------------------------------------------------------|
| `ROLE`                                              | `master-node`                    | `master-node`, `control-plane-node` (HA only) or `application-node`                                             |
| `CP_STORAGE_TYPE`                                   | `efs`                            | `efs` or `lustre`                                                                                              |
| `CP_STORAGE_ID`                                     | unset                            | EFS filesystem ID (EFS only)                                                                                   |
| `CP_STORAGE_LUSTRE_DNS` / `CP_STORAGE_LUSTRE_MOUNT` | unset                            | FSx Lustre DNS name + mount name                                                                               |
| `APPLICATION_NODE_COUNT`                            | `0`                              | Expected application nodes; master cleans up join credentials when reached, along with any `CONTROL_PLANE_NODE_COUNT` (2h fallback) |
| `CONTROL_PLANE_NODE_COUNT`                          | `0`                              | HA only: expected additional control-plane-nodes, counted the same way as `APPLICATION_NODE_COUNT`             |
| `CP_KUBE_CONTROL_PLANE_ENDPOINT`                    | unset                            | HA only: load-balanced `host:port` set as kubeadm's `controlPlaneEndpoint` on the master                       |
| `CP_MASTER_NODE_LABELS`                             | unset                            | Comma-separated `key=value` labels applied to every master node (the primary `master-node` and every additional `control-plane-node`); unset = apply full default set |
| `CP_APPLICATION_NODE_LABELS`                        | full service label set (same as `CP_MASTER_NODE_LABELS`'s default) | Extra labels applied to application nodes at join time; `cloud-pipeline/application-node=true` is always added |
| `CP_KUBE_JOIN_TIMEOUT`                              | `600`                            | Seconds an application node polls for join credentials                                                         |

**Multi-node join flow:** master writes `K8S_JOIN_ENDPOINT`, `K8S_JOIN_TOKEN`, `K8S_JOIN_CA_CERT_HASH`,
`K8S_JOIN_CERTIFICATE_KEY` (HA only, from `kubeadm init --upload-certs`) plus `admin.conf` into
`/opt/.temp_kube_join/` on the shared EFS, then touches `ready.txt`. Application nodes poll for
`ready.txt` then run `kubeadm join`; `control-plane-node`s (HA only) run `kubeadm join --control-plane
--certificate-key $K8S_JOIN_CERTIFICATE_KEY` instead, then apply `$CP_MASTER_NODE_LABELS` to
themselves, same as the master. `kube-join-watcher.service` on the master deletes the join credentials
and the bootstrap token Secret once all expected nodes have joined (or after 2h).

Node labels drive pod scheduling — every Cloud Pipeline service uses a `nodeSelector` matching
`cloud-pipeline/<service-name>=true`. "Master node" is this project's term for a control-plane
node, and there are only two node roles -- master and application -- so by default every master
node carries the full label set, and a single-node cluster (or every node of an HA control plane)
covers all services out of the box. For multi-node clusters, set `CP_MASTER_NODE_LABELS` and
`CP_APPLICATION_NODE_LABELS` explicitly to distribute services across nodes instead.

Monitor first-boot progress:

```bash
journalctl -fu k8s-first-boot.service
journalctl -fu kube-join-watcher.service
```

---

## Prerequisites: TLS and PKI secrets

Four Kubernetes secrets must exist before `helmfile apply`. The certificate material can come from two sources:

- **Organization-provided (preferred)** — place your own cert files into `helm/prerequisites/certificates/` using
  the exact filenames listed below, then run only `create-cp-secrets.sh`.
- **Script-generated (self-signed fallback)** — use the `generate-*.sh` scripts to produce self-signed material,
  then run `create-cp-secrets.sh`.

Either way, `create-cp-secrets.sh` is the final step that reads the files and creates the Kubernetes secrets.

```bash
cd helm/prerequisites
chmod +x *.sh lib/*.sh

# Option A: generate all certs (self-signed)
./generate-cp-pki-certs.sh "$API_DOMAIN" "$DEPLOYMENT_ID"   # cp-pki-secret material
./generate-cp-jwt-pki-certs.sh                               # cp-jwt-pki-secret material
./generate-idp-certs.sh "$IDP_HOST" "" "$NAMESPACE"          # cp-idp-secret material

# Option B: supply org certs — place files in ./certificates/ (see required filenames below)

# Final step (both options): create the Kubernetes secrets
./create-cp-secrets.sh "$NAMESPACE"
```

### Required files per secret

**`cp-pki-secret`** — all per-service TLS, SSO, and CA material:

| File                         | Content                                                                                                                                                          |
|------------------------------|------------------------------------------------------------------------------------------------------------------------------------------------------------------|
| `ca-private-key.pem`         | CA private key                                                                                                                                                   |
| `ca-public-cert.pem`         | CA certificate (PEM)                                                                                                                                             |
| `ssl-private-key.pem`         | cp-api-srv TLS private key (default / fallback for all services)                                                                                                 |
| `ssl-public-cert.pem`         | cp-api-srv TLS certificate chain (cert + CA cert concatenated). SANs must cover `DNS:<api-domain>`, `DNS:*.<api-domain>`                                         |
| `docker-private-key.pem`      | cp-docker-registry TLS private key. Falls back to `ssl-private-key.pem` when no separate cert is provided.                                                      |
| `docker-public-cert.pem`      | cp-docker-registry TLS certificate chain. Falls back to `ssl-public-cert.pem` when no separate cert is provided.                                                |
| `edge-private-key.pem`        | cp-edge TLS private key. Falls back to `ssl-private-key.pem` when no separate cert is provided.                                                                 |
| `edge-public-cert.pem`        | cp-edge TLS certificate chain. Falls back to `ssl-public-cert.pem` when no separate cert is provided.                                                           |
| `git-private-key.pem`         | cp-git / GitLab TLS private key. Falls back to `ssl-private-key.pem` when no separate cert is provided.                                                         |
| `git-public-cert.pem`         | cp-git / GitLab TLS certificate chain. Falls back to `ssl-public-cert.pem` when no separate cert is provided.                                                   |
| `share-srv-public-cert.pem`   | cp-share-srv TLS certificate chain. Falls back to `ssl-public-cert.pem` when no separate cert is provided. (No `share-srv-private-key.pem` key — the private key is only used locally to build `cp-share-srv-ssl.p12` below, not stored in the secret.) |
| `sso-private-key.pem`        | SSO signing private key                                                                                                                                          |
| `sso-public-cert.pem`        | SSO signing certificate                                                                                                                                          |
| `cp-api-srv-ssl.p12`         | PKCS#12 of `ssl-private-key.pem` + `ssl-public-cert.pem`, alias `ssl`, password `changeit` (override with `PKCS12_PASSWORD`)                                    |
| `cp-api-srv-sso.p12`         | PKCS#12 of `sso-private-key.pem` + `sso-public-cert.pem`, alias `sso`, same password                                                                            |
| `cp-share-srv-ssl.p12`       | PKCS#12 of `share-srv-private-key.pem` + `share-srv-public-cert.pem`, alias `ssl`, same password                                                                 |
| `cp-share-srv-sso.p12`       | PKCS#12 of `sso-private-key.pem` + `sso-public-cert.pem`, alias `sso`, same password                                                                             |

To supply separate per-service certificates, set `DOCKER_TLS_CERT`/`DOCKER_TLS_KEY`, `EDGE_TLS_CERT`/`EDGE_TLS_KEY`, `GIT_TLS_CERT`/`GIT_TLS_KEY`, or `SHARE_SRV_TLS_CERT`/`SHARE_SRV_TLS_KEY` when running `generate-cp-pki-certs.sh`. Without these, all service pairs are copies of `ssl-*.pem` (wildcard cert fallback).

`cp-share-srv-pki-secret` no longer exists as a separate secret — its former contents (`cp-share-srv-ssl.p12`, `cp-share-srv-sso.p12`, `ssl-public-cert.pem`) now live in `cp-pki-secret` (the last one renamed to `share-srv-public-cert.pem` to avoid colliding with cp-api-srv's own `ssl-public-cert.pem`).

**`cp-jwt-pki-secret`** — internal JWT signing keys (no external PKI equivalent; generate with the script):

| File              | Content                                                                  |
|-------------------|--------------------------------------------------------------------------|
| `jwt.key.private` | RSA private key material — base64 body only, no PEM headers, no newlines |
| `jwt.key.public`  | RSA public key material — same format                                    |
| `jwt.key.x509`    | PEM X.509 certificate wrapping the public key                            |

**`cp-idp-secret`** — SAML signing cert for the built-in IdP (not needed when `idp.enabled: false`):

| File                  | Content                                                                         |
|-----------------------|---------------------------------------------------------------------------------|
| `idp-private-key.pem` | SAML signing private key                                                        |
| `idp-public-cert.pem` | SAML signing certificate; must be registered with the external IdP if using one |

**`cp-api-srv-fed-metadata-secret`** — SAML federation metadata XML from the IdP (not a file in `certificates/`; created
separately or seeded automatically when `idp.enabled: true`).

---

## Prerequisite: cluster SSH key secret

A separate, non-PKI secret: `cp-cluster-ssh-key` (keys `deploy.key` / `deploy.pub`), mounted read-only by `cp-api-srv`
at `/etc/cp_ssh` (see `cp-api-srv/values.yaml`'s `CP_PREF_CLUSTER_SSH_KEY_PATH` / `CP_PREF_COMMIT_DEPLOY_KEY`). It's
the key pair `cp-api-srv` uses to SSH into dynamically launched worker/run nodes, and for the run "commit" feature.
It is **required** — `cp-api-srv` will not start without it.

- **Caller-supplied (preferred)** — point the script straight at your own private key file:

```bash
cd helm/prerequisites
./create-cp-cluster-ssh-key-secret.sh "$NAMESPACE" /path/to/your-private-key.pem
```

- **Terraform-generated (fallback)** — reuse the key pair `infra/terraform/modules/cluster-infrastructure` generates for you
automatically (its `generated_ssh_private_key_pem` output), rather than creating a separate one by hand:

```bash
cd infra/terraform/examples/complete
terraform output -raw generated_ssh_private_key_pem > key.pem
cd ../../../../helm/prerequisites
./create-cp-cluster-ssh-key-secret.sh "$NAMESPACE" ../../infra/terraform/examples/complete/key.pem
```

Either way, the public key is derived automatically via `ssh-keygen -y` — pass a third argument instead if you
already have one.

---

## Architecture: release order and dependencies

`helm/helmfile.yaml.gotmpl` is the entrypoint. It reads `helm/values.yaml` (deployment config), merges it with each
chart's own `values.yaml`, and renders releases in this strict order:

```
cp-resources → cp-idp (if idp.enabled)
             → cp-api-db (if db.type=internal)
             → cp-api-srv → [Kubernetes Jobs: register-cloud-region, register-system-folder, register-system-storage]
                          → cp-monitoring
                          → cp-docker-registry (if dockerRegistry.enabled)
                          → cp-search (if search.enabled)
                          → cp-billing-srv (if billing.enabled)
                          → cp-git → [Kubernetes Job: configure-git]
                          → cp-notifier (if notifier.enabled)
                          → cp-storage-lifecycle-service (if storageLifecycle.enabled, default true)
                          → cp-dav (if dav.enabled, default true)
                          → cp-share-srv (if shareSrv.enabled, default false)
                          → cp-run-policy-manager (if runPolicyManager.enabled, default false)
                          → cp-storage-async-task-service (if storageAsyncTaskService.enabled, default false)
                          → cp-tinyproxy (if tinyproxy.enabled, default true)
                          → cp-edge
[global cleanup hooks: wait-for-api, apply-preferences, apply-cluster-networks-config,
                       register-additional-cloud-regions, register-docker-tools,
                       configure-storage-lifecycle-regions (if storageLifecycle.enabled),
                       register-demo-pipelines, register-email-templates,
                       restart-cp-api-srv]
```

| Release              | Chart                | Purpose                                                                                                                                              |
|----------------------|----------------------|------------------------------------------------------------------------------------------------------------------------------------------------------|
| `cp-resources`       | `cp-resources`       | `cp-config-global` ConfigMap (shared config), PKI/JWT secrets (generated or pre-created), RBAC                                                       |
| `cp-idp`             | `cp-idp`             | In-cluster SAML IdP (optional).                                                                                                                      |
| `cp-api-db`          | `cp-api-db`          | Internal Postgres on hostPath `/opt/postgresql/data` (only when `db.type: internal`)                                                                 |
| `cp-api-srv`         | `cp-api-srv`         | Main API server                                                                                                                                      |
| `cp-monitoring`      | `cp-monitoring`      | Monitoring stack: cp-metrics-collector (heapster's replacement; heapster is removed) + heapster ELK, node-logger (DaemonSet), node-reporter (DaemonSet), vm-monitor; patches `cp-config-global` with the ELK endpoint and vm-monitor's deployment list |
| `cp-docker-registry` | `cp-docker-registry` | Internal Docker registry                                                                                                                             |
| `cp-search`          | `cp-search`          | Elasticsearch + search-srv (optional). Node labelling required: `cloud-pipeline/cp-search-srv` and `cloud-pipeline/cp-search-elk`                    |
| `cp-billing-srv`     | `cp-billing-srv`     | Billing report agent; syncs billing data to Elasticsearch. Requires node label `cloud-pipeline/cp-billing-srv=true`                                  |
| `cp-git`                       | `cp-git`                       | GitLab instance + optional Postgres (`cp-gitlab-db`) + optional GitLab Reader sidecar (`cp-gitlab-reader`; `git.gitlabReader.enabled`) |
| `cp-notifier`                  | `cp-notifier`                  | Email / Azure-Graph notifier (optional). Patches `cp-config-global` with `CP_NOTIFIER_*` keys                                         |
| `cp-storage-lifecycle-service` | `cp-storage-lifecycle-service` | Storage lifecycle service — schedules and executes S3 archive/restore operations; configured on cloud regions post-deploy (default on) |
| `cp-dav`                       | `cp-dav`                       | WebDAV gateway — provides WebDAV access to Cloud Pipeline data storages. Patches `cp-config-global` with `CP_DAV_*` keys (default on)  |
| `cp-share-srv`                 | `cp-share-srv`                 | Data sharing service (optional) — shares CP storages with external users over SAML SSO. Requires `shareSrv.service.host.external`      |
| `cp-run-policy-manager`        | `cp-run-policy-manager`        | Run policy manager (optional) — evaluates and enforces run lifecycle policies (pause, terminate) on a configurable polling interval     |
| `cp-storage-async-task-service` | `cp-storage-async-task-service` | Storage async task service (optional) — polls `cp-api-srv` for `DOWNLOAD_ARCHIVE` async tasks, builds the requested ZIP archive and uploads it; destination storage and limits come from the `storage.download.archive.config` platform preference |
| `cp-tinyproxy`                 | `cp-tinyproxy`                 | Tinyproxy egress proxy (default on) — optional outbound HTTP/HTTPS proxy for job containers; patches `cp-config-global` with `CP_TP_INTERNAL_HOST`/`CP_TP_INTERNAL_PORT`. Requires node label `cloud-pipeline/cp-tinyproxy=true` |
| `cp-edge`                      | `cp-edge`                      | Edge proxy/gateway                                                                                                                      |

### cp-config-global patching pattern

Every chart that needs to expose configuration to other components does so by patching the shared `cp-config-global`
ConfigMap. The pattern is:

1. The chart's `hook-patch-config-global-*.yaml` template builds a `$data` dict using individual
   `{{- set $data "KEY" value -}}` calls (one per line for readability), then renders it as a
   `configmap-to-update-<service-name>` ConfigMap.
2. The shared `lib.cpConfigGlobal.patchHookTemplate` (from `lib/templates/_hook-patch-cp-config-global.tpl`) creates a
   pre-install/pre-upgrade hook Job that reads the above ConfigMap and `kubectl patch`-es each key into
   `cp-config-global` only when the value has changed.

### Secrets

Four Kubernetes secrets are required before deployment (see `helm/prerequisites/` and the
[Prerequisites section](#prerequisites-tls-and-pki-secrets) above for required file formats):

| Secret                             | Source                                                                                                                          |
|------------------------------------|---------------------------------------------------------------------------------------------------------------------------------|
| `cp-pki-secret`                    | Org-provided or `generate-cp-pki-certs.sh` → `create-cp-secrets.sh`. Contains per-service TLS pairs: `ssl-*.pem`, `docker-*.pem`, `edge-*.pem`, `git-*.pem`. |
| `cp-jwt-pki-secret`                | `generate-cp-jwt-pki-certs.sh` → `create-cp-secrets.sh` (internal; no org PKI equivalent)                                      |
| `cp-api-srv-fed-metadata-secret`   | `idp.enabled: true`: seeded empty by cp-idp pre-install hook, patched with IdP metadata by `hook-register-api-srv-in-idp`. `idp.enabled: false`: create manually before deploy. |
| `cp-share-srv-fed-metadata-secret` | `shareSrv.enabled: true` + `idp.enabled: true`: seeded and patched by `hook-register-share-srv-in-idp`. Otherwise: create manually. |
| `cp-idp-secret`                    | Org-provided or `generate-idp-certs.sh` → `create-cp-secrets.sh`                                                               |

### Hooks overview

**Pre-deploy `prepare` hook** (bash, runs on the deploying host before any release):

- `hooks/validation/validate-values.sh` — validates `values.yaml` against per-release rules in
  `hooks/validation/releases/`. Also checks required Kubernetes secrets exist via `kubectl` (warns and skips
  if the cluster is unreachable). Fails fast on misconfigured values before any Kubernetes changes.

**Post-release Kubernetes Jobs** (run inside the cluster after each release syncs):

- After `cp-idp` (when `idp.enabled: true`):
  - `hook-register-api-srv-in-idp` — fetches IdP `/metadata` and patches `cp-api-srv-fed-metadata-secret`;
    registers cp-api-srv SAML endpoint with the IdP
  - `hook-register-share-srv-in-idp` (when `shareSrv.enabled: true`) — same for `cp-share-srv-fed-metadata-secret`;
    registers cp-share-srv SAML endpoint
  - `hook-register-gitlab-in-idp` (when `git.enabled: true`) — registers GitLab SAML endpoint

  Both hooks use two shared scripts from `cp-idp/files/hooks/`:
  - `fetch-fed-meta.sh <service-name>` — fetches IdP metadata and patches `<service-name>-fed-metadata-secret`
    (key: `<service-name>-fed-meta.xml`); skips if the secret key is already populated
  - `register-in-idp.sh <endpoint>` — runs `saml-idp add-connection <endpoint>` inside the cp-idp pod

- After `cp-api-srv`: `register-cloud-region.sh`, `register-system-folder.sh`, `register-system-storage.sh`
  (scripts live in `cp-api-srv/files/hooks/` and are mounted into hook Job pods)
- After `cp-git`: `configure-git.sh`

**Global `cleanup` hooks** (bash, run on the deploying host after all releases complete). Driven by
`postDeploy.hooks` in `values.yaml` — a list of `{name, enable, data}` entries run in list order. `name` is
looked up in the `hooks/post-deploy/hooks.yaml` registry to find the script; `data` keys are exported as env
vars (a string key ending in `_SPEC` is read from a file path and base64-encoded, other values are
JSON-encoded):

1. `WaitForApi` → `wait-for-api.sh` — polls until the Cloud Pipeline REST API is up
2. `ConfigureRunIdSeed` → `configure-run-id-seed.sh` — `kubectl exec`s into the `cp-api-db` pod and runs
   `ALTER SEQUENCE pipeline.S_PIPELINE_RUN RESTART WITH <n>` where `<n>` is `data.CP_POST_DEPLOY_RUN_ID_SEED_NUMBER`,
   against the database named by `PSG_DB` from `cp-config-global` (patched in from `apiSrv.db.db` by cp-api-srv's
   pre-install hook — the pod's own `POSTGRES_DB` env var is always the hardcoded bootstrap superuser db, not the
   app database); no-ops when the seed value is empty (default) — lets operators avoid run-ID collisions between
   separate Cloud Pipeline deployments that share a VPC/region
3. `RegisterDockerTools` → `register-docker-tools.sh` — pushes/registers Docker images from
   `hooks/post-deploy/assets/dockers-manifest/`; filtered by `data.CP_TOOLS_JSON`
4. `ApplyPreferences` → `apply-preferences.sh` — uploads system preferences to the API; loads from
   `hooks/post-deploy/assets/preferences/*.json` (defaults, split by topic: base, cluster, commit, data, etc.),
   then optionally from `data.CP_SYSTEM_PREFERENCE_CONFIG` (file or dir, wins on conflict); also sets computed
   prefs like `base.cloud.data.distribution.url`
5. `ApplyClusterNetworksConfig` → `apply-cluster-networks-config.sh` — posts `data.CP_POST_DEPLOY_CLUSTER_NETWORKS_SPEC`
   as the `cluster.networks.config` API preference
6. `RegisterAdditionalCloudRegions` → `register-additional-cloud-regions.sh` — registers any additional AWS
   regions from `data.CP_POST_DEPLOY_ADDITIONAL_CLOUD_REGIONS_SPEC`
7. `StorageLifecycleRegionsConfiguration` → `configure-storage-lifecycle-regions.sh` — registers storage-lifecycle
   region configs from `data.CP_POST_DEPLOY_SLS_REGIONS_SPEC` (relevant when `storageLifecycle.enabled`)
8. `RegisterDemoPipelines` → `register-demo-pipelines.sh` — registers pipelines from
   `hooks/post-deploy/assets/pipe-demo/` (only when `git.enabled: true`)
9. `RegisterEmailTemplates` → `register-email-templates.sh` — registers email templates from
   `hooks/post-deploy/assets/email-templates/`; filtered by `data.CP_POST_DEPLOY_EMAIL_NOTIFICATIONS_SPEC.enableOnly`
10. `RestartApiServer` → `restart-cp-api-srv.sh` — restarts cp-api-srv so applied preferences take effect

All scripts source `hooks/post-deploy/utils/cloud-pipeline-utils.sh` for shared API helpers.

### Docker tools manifest

`hooks/post-deploy/assets/dockers-manifest/` contains one directory per tool image. Directory names use Docker's
`name:tag` convention (e.g. `centos:7`, `ubuntu:18.04`) — **the colon is invalid on Windows**, so this repo cannot
be checked out on Windows. Each tool directory contains `spec.json` (tool registration metadata), optionally
`icon.png`, and `README.md`. Only tools listed in `postDeploy.dockers` in `values.yaml` are actually registered;
the full manifest directory is the superset.

### Key configuration values (`helm/values.yaml`)

- `general.namespace` — Kubernetes namespace (default: `default`)
- `resources.config.global.*` — Merged into `cp-config-global`; includes `CP_KUBE_EXTERNAL_HOST`,
  `CP_CLOUD_REGION_ID`, AWS KMS/IAM ARNs, admin credentials
- `idp.enabled` — Deploy in-cluster IdP (true) or use external SAML IdP (false)
- `apiSrv.db.type` — `external` (RDS or managed) or `internal` (in-cluster Postgres)
- `apiSrv.cloudRegion.corsRules` — S3 CORS policy for the primary region. Absent = use
  `hooks/post-deploy/assets/storage.cors.policy.json`; a path string = read JSON file at helmfile render time;
  an inline `[...]`/`{...}` string = use as-is. File-path form is not supported for `additionalCloudRegions`.
- `edge.region` — AWS region of the edge node
- `edge.externalIP` — Public IP of the edge node (used in DNS and run endpoints)
- `git.enabled` — Deploy GitLab (true/false); also controls whether `cp-edge` waits on `cp-git`
- `git.gitlabReader.enabled` — Deploy GitLab Reader sidecar (true by default); provides git content browsing API
- `search.enabled` — Deploy search stack (false by default)
- `billing.enabled` — Deploy billing agent (true by default)
- `notifier.enabled` — Deploy email/Azure notifier (false by default)
- `monitoring.enabled` — Deploy entire monitoring stack (true by default); individual components toggled via
  `monitoring.metricsCollector.enabled` (true; `cp-heapster-elk`, the metrics store, runs with it or with
  `monitoringSrv`, which writes the GPU stats there), `monitoring.nodeLogger.enabled`,
  `monitoring.nodeReporter.enabled`, `monitoring.vmMonitor.enabled`. heapster is removed: `monitoring.heapster.*` keys
  but `heapster.elk` are not read
- `storageLifecycle.enabled` — Deploy storage lifecycle service (true by default)
- `storageLifecycle.archive.startAt` — Time of day to run the archive job (HH:MM, default `23:00`)
- `storageLifecycle.restore.startEach` — Interval in minutes between restore checks (default `20`)
- `postDeploy.hooks.StorageLifecycleRegionsConfiguration.data.CP_POST_DEPLOY_SLS_REGIONS_SPEC` — Path to JSON file or inline list of region configs for post-deploy SLS setup
- `storageLifecycle.reportBucketPrefix` — S3 path prefix for SLS job reports (default: `storage-lifecycle-service/tagging-job-reports`)
- `dav.enabled` — Deploy WebDAV gateway (true by default)
- `shareSrv.enabled` — Deploy data sharing service (false by default); requires `shareSrv.service.host.external`
- `runPolicyManager.enabled` — Deploy run policy manager (false by default)
- `runPolicyManager.pollPeriodSec` — Interval between run policy evaluation cycles in seconds (default: `5`)
- `postDeploy.enabled` — Run post-deploy hooks after `helmfile apply` (true) or skip them, e.g. for
  `helmfile template`/`diff` without a live cluster (false)
- `storageAsyncTaskService.enabled` — Deploy the storage async task service (false by default); requires the
    `storage.download.archive.config` platform preference set after deploy (`destinationStorageId` at least)  
- `tinyproxy.enabled` — Deploy the tinyproxy egress proxy (true by default); `tinyproxy.config` keys (e.g.
  `CP_TP_ALLOWED_CIDR`, `CP_TP_MAX_CLIENTS`, `CP_TP_UPSTREAM`, `CP_TP_ALLOWED_DESTINATION`/`CP_TP_RESTRICTED_DESTINATION`)
  are patched into `cp-config-global` alongside the computed `CP_TP_INTERNAL_HOST`/`CP_TP_INTERNAL_PORT`
- `postDeploy.hooks` — Ordered list of `{name, enable, data}` post-deploy hooks (see
  [Hooks overview](#hooks-overview) above); `name` maps to a script via `hooks/post-deploy/hooks.yaml`. Notable
  `data` keys: `ConfigureRunIdSeed.data.CP_POST_DEPLOY_RUN_ID_SEED_NUMBER` (next value for the
  `pipeline.S_PIPELINE_RUN` sequence; empty = skip), `ApplyClusterNetworksConfig.data.CP_POST_DEPLOY_CLUSTER_NETWORKS_SPEC` (AMI IDs, subnets,
  security groups for worker node pools), `RegisterAdditionalCloudRegions.data.CP_POST_DEPLOY_ADDITIONAL_CLOUD_REGIONS_SPEC`
  (list of additional AWS regions, same fields as `apiSrv.cloudRegion` plus required `regionId`),
  `RegisterDockerTools.data.CP_TOOLS_JSON` (list of tool images to register), `ApplyPreferences.data.CP_SYSTEM_PREFERENCE_CONFIG`
  (path to a custom preferences JSON file or directory, overrides `hooks/post-deploy/assets/preferences/` defaults)

### Library chart templates (`helm/cloud-pipeline/lib/`)

Shared Go templates used by all application charts:

- `_hook-patch-cp-config-global.tpl` — Pre-install/upgrade Job that patches `cp-config-global`
- `_hook-patch-dnsmasq-hosts.tpl` — DNS patch hook
- `_hook-service-account.tpl` — RBAC for hook Jobs
- `_hook-deployment-image.tpl` — Resolves the container image used by hook Jobs
- `_backup-worker.tpl` — Backup worker sidecar template
- `_namespace.tpl` / `_cp-api-token-secret-name.tpl` — Namespace and token secret helpers

All application charts declare `lib` as a dependency (`file://../lib`). The `.tgz` in each `charts/` directory is the
packaged library and must be kept in sync with `lib/`.
