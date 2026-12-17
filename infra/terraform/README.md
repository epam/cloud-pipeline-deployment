# Terraform: Cloud Pipeline cluster infrastructure

Reusable Terraform for the AWS infrastructure described in [../README.md](../README.md). **Master
node is this module's (and Kubernetes') term for a control-plane node** -- there are only two node
roles: one or more master nodes (every one of them also runs platform services, by default) and
zero or more application nodes to move services off the control plane, all booted from the AMI
built in [packer](../../packer/README.md), joined via `kubeadm` (not EKS), sharing an EFS or FSx
for Lustre filesystem. `master_node_count` (default `1`) switches between a single master and a
highly-available, multi-master control plane -- see
[HA (multi-master) control plane](#ha-multi-master-control-plane) below.

Modeled after the structure and conventions of
[cloud-pipeline's own AWS/EKS Terraform](https://github.com/epam/cloud-pipeline/tree/develop/deploy/infra/aws/terraform/cloud-native),
but scoped to this repository's deployment model: no EKS, no jump-server -- a single `kubeadm`
master plus application nodes.

```
infra/terraform/
├── modules/
│   ├── cluster-infrastructure/  # raw AWS infrastructure -- no backend/provider blocks
│   ├── helm-deployment-values/  # renders a full helm/values.yaml from that infrastructure
│   └── ssm-run-command/         # internal: used by cluster-infrastructure, not called directly
└── examples/
    ├── complete/             # calls both modules: infrastructure + a generated helm/values.yaml
    └── infrastructure-only/  # calls only cluster-infrastructure, no Cloud Pipeline app values
```

## Prerequisites

1. **An AMI** built from [`packer/aws/application_node`](../../packer/README.md). Record its ID.
2. **A VPC and subnet(s)** that all cluster nodes and the shared filesystem can reach, with
   connectivity back to your network (VPN, Direct Connect, or a bastion/jump host of your own).
3. **Terraform >= 1.5** and the AWS CLI configured with credentials for the target account.
4. **A remote state backend** (strongly recommended for anything beyond a personal test). An S3
   bucket + DynamoDB lock table, created once, up front:

   ```bash
   aws s3api create-bucket --bucket <state-bucket-name> --region <region> \
     --create-bucket-configuration LocationConstraint=<region>   # omit --create-bucket-configuration for us-east-1

   aws dynamodb create-table --table-name <lock-table-name> \
     --attribute-definitions AttributeName=LockID,AttributeType=S \
     --key-schema AttributeName=LockID,KeyType=HASH \
     --billing-mode PAY_PER_REQUEST --region <region>
   ```

5. If you intend to launch worker/compute nodes as EC2 Spot instances from Cloud Pipeline itself,
   the `AWSServiceRoleForEC2Spot` service-linked role must exist in the account for Spot launches
   to actually succeed. The module's KMS key policy always grants that role access (unconditional,
   matching `cloud-pipeline`'s own `cloud-native` terraform) regardless of whether the role exists
   yet or Spot is ever used -- but AWS itself still needs the role present when it launches the
   instance. See
   [the AWS docs](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/service-linked-roles-spot-instance-requests.html).

## Usage

Pick an example based on how much you want Terraform to manage:

- [`examples/complete`](examples/complete) -- calls `cluster-infrastructure` and
  `helm-deployment-values` together, wiring the latter's inputs from the former's outputs. Produces
  a fully configured `helm_values_yaml` output, ready for `helmfile apply` (see
  [below](#from-infrastructure-to-a-running-cluster)).
- [`examples/infrastructure-only`](examples/infrastructure-only) -- calls only
  `cluster-infrastructure` (EC2 nodes, shared filesystem, IAM, S3, KMS); no Cloud Pipeline
  application hostnames, admin credentials, or generated `values.yaml` at all, since
  `helm-deployment-values` is never invoked.

Copy the chosen example into your own repository (or reference the modules directly over git),
fill in `terraform.tfvars`, uncomment the `backend "s3" {}` block in `versions.tf`, and run:

```bash
cd examples/complete   # or examples/infrastructure-only
cp terraform.tfvars.example terraform.tfvars   # then edit it
terraform init
terraform plan
terraform apply
```

Calling the modules directly looks like this:

```hcl
module "cluster_infrastructure" {
  source = "git::https://github.com/epam/cloud-pipeline-deployment//infra/terraform/modules/cluster-infrastructure?ref=<tag-or-commit>"

  deployment_name = "cloud-pipeline"
  deployment_env  = "prod"

  vpc_id     = "vpc-xxxxxxxxxxxxxxxxx"
  subnet_ids = ["subnet-xxxxxxxxxxxxxxxxx"]

  ami_id = "ami-xxxxxxxxxxxxxxxxx"

  application_node_count = 2
  storage_type            = "efs"
}

module "helm_values" {
  source = "git::https://github.com/epam/cloud-pipeline-deployment//infra/terraform/modules/helm-deployment-values?ref=<tag-or-commit>"

  aws_region                     = "us-east-1"
  deployment_id                  = module.cluster_infrastructure.deployment_id
  master_node_private_ip  = module.cluster_infrastructure.control_plane_host
  kms_key_arn                 = module.cluster_infrastructure.kms_key_arn
  ssh_key_name                = module.cluster_infrastructure.ssh_key_name
  s3_via_sts_role_arn         = module.cluster_infrastructure.s3_via_sts_role_arn
  docker_registry_bucket_name = module.cluster_infrastructure.docker_registry_bucket_name
  system_bucket_name          = module.cluster_infrastructure.system_bucket_name
  subnet_ids                  = ["subnet-xxxxxxxxxxxxxxxxx"]
  security_group_ids          = module.cluster_infrastructure.security_group_ids

  api_srv_host         = "cp.example.com"
  docker_registry_host = "docker.example.com"
  edge_host            = "edge.example.com"
  git_host             = "git.example.com"
}
```

### Key inputs: `cluster-infrastructure`

| Name | Default | Description |
|---|---|---|
| `deployment_name`, `deployment_env` | — (required) | Combined into the prefix used for every created resource's name. |
| `vpc_id`, `subnet_ids` | — (required) | Network placement. The primary master node and EFS mount targets start at the first subnet; the remaining nodes spread round-robin across all of them. |
| `ami_id` | — (required) | AMI from the `packer` build. |
| `key_name` | generates one | Existing EC2 key pair name. Leave unset to have the module create one -- the private key is then returned via the sensitive `generated_ssh_private_key_pem` output. |
| `master_node_instance_type` / `master_node_volume_size` | `m5.xlarge` / `100` | Applies to every master node alike (there's no separate sizing for the primary vs. additional ones) -- every one of them runs the full Cloud Pipeline platform-service stack by default, so size accordingly. |
| `master_node_count` | `1` | `1` = single master. An odd number `>= 3` provisions a highly-available control plane (stacked etcd) behind an internal NLB -- see [below](#ha-multi-master-control-plane). |
| `application_node_instance_type` / `application_node_count` | `m5.2xlarge` / `0` | Add application nodes to move Cloud Pipeline services off the control plane instead of sizing control-plane nodes down. |
| `master_node_labels` / `application_node_labels` | full service label set (both) | Forwarded into `bootstrap.env` as `CP_MASTER_NODE_LABELS` / `CP_APPLICATION_NODE_LABELS` -- see [../README.md#node-labels](../README.md#node-labels). Both default to the same full Cloud Pipeline service label set, so by default (`application_node_count = 0`) every master node can run every CP service, and in HA clusters a surviving master node or application node can take over CP's own services too if another one goes down. `master_node_labels` applies to every master node alike -- primary and additional. |
| `storage_type` | `efs` | `efs` or `fsx`. |
| `create_s3_buckets` | `true` | Set `false` and supply `docker_registry_bucket_name` / `system_bucket_name` to reuse existing buckets instead. |
| `s3_force_destroy` | `false` | Keep `false` in production -- `true` lets `terraform destroy` delete buckets that still hold data. |
| `iam_role_permissions_boundary_arn` | `null` | Account-specific IAM permissions boundary, applied to every role this module creates. |
| `cluster_main_security_group_id` | unset (generates one) | ID of an existing security group to use as the cluster's main security group -- attached to every node, the shared filesystem mount targets, and (for HA clusters) the control-plane load balancer -- instead of creating one. Leave unset to have the module create and manage its own. `internal_access_cidr_blocks` / `kube_api_access_cidr_blocks` only apply to the module-created security group, so they're ignored when this is set. |
| `additional_security_group_ids` | `[]` | Extra, pre-existing security groups to attach to every node, on top of the main security group (e.g. for a corporate VPN or an external load balancer). |
| `internal_access_cidr_blocks` | `null` (closed) | Extra CIDRs allowed all-protocols ingress, beyond the cluster's own security group members. Leave unset to keep the cluster closed to anything outside itself. |
| `kube_api_access_cidr_blocks` | `[]` | Extra CIDRs allowed ingress to the Kubernetes API port (6443) only, e.g. for Cloud Pipeline run/worker nodes launched outside this security group. |
| `enable_ssm_run_commands` | `true` | Master switch for `security_patch_schedule` / `pre_reboot_scripts` / `custom_pre_reboot_scripts` below -- set `false` when the `aws` CLI isn't installed/authenticated wherever `terraform apply` runs; every other resource still gets created (see [below](#security-patches-and-pre-reboot-scripts)). |
| `security_patch_schedule` | `null` (skipped) | systemd `OnCalendar` expression; when set, applies it to the `dnf-automatic` security-patch timer on every already-running node via SSM Run Command in this same apply (see [below](#security-patches-and-pre-reboot-scripts)). |

Full reference: [`modules/cluster-infrastructure/variables.tf`](modules/cluster-infrastructure/variables.tf).

### Key inputs: `helm-deployment-values`

| Name | Default | Description |
|---|---|---|
| `aws_region`, `deployment_id`, `master_node_private_ip`, `kms_key_arn`, `ssh_key_name`, `s3_via_sts_role_arn`, `docker_registry_bucket_name`, `system_bucket_name`, `subnet_ids`, `security_group_ids` | — (required) | Infrastructure values -- in `examples/complete`, wired straight from the matching `cluster_infrastructure` module outputs (plus `aws_region`/`subnet_ids`, which both modules take directly). |
| `api_srv_host`, `docker_registry_host`, `edge_host`, `git_host` | — (required) | External DNS hostnames for the corresponding services. |
| `idp_host` / `share_srv_host` | unset (disabled) | Supplying a hostname enables the in-cluster IdP / data-sharing service; leaving it unset disables that service. |
| `admin_name` / `admin_email` / `admin_password` | `pipe_admin` / `""` / generated | Default Cloud Pipeline administrator account. Leave `admin_password` unset to have the module generate one. |
| `db_password` / `gitlab_root_password` | generated | Internal Postgres and GitLab root passwords. Leave unset to have the module generate them. |
| `enable_search` / `enable_billing` / `enable_notifier` / `enable_monitoring` / `enable_storage_lifecycle` / `enable_dav` / `enable_run_policy_manager` / `enable_post_deploy` | all `true` | Set any to `false` to skip that service. All default on, so the generated `helm_values_yaml` installs the full Cloud Pipeline service set out of the box. |
| `worker_node_amis` | `[]` | AMIs (from `packer/aws/worker_node`) Cloud Pipeline launches to run pipeline jobs. Populates `CP_POST_DEPLOY_CLUSTER_NETWORKS_SPEC` in `helm_values_yaml`, along with `subnet_ids` (as the region's networks, named by AZ) and `worker_node_security_group_ids`. Left empty, this stays `{}` -- same as upstream's own placeholder -- and pipeline runs can't launch until it's set, here or by hand in `values.yaml`. |
| `worker_node_security_group_ids` | `[]` | Additional security groups attached to dynamically launched worker/run nodes, on top of `security_group_ids` (always included). Only used when `worker_node_amis` is set. In `examples/complete`, leaving this unset defaults it to the cluster's own `cluster_main_security_group_id` instead of an empty list. |

Full reference: [`modules/helm-deployment-values/variables.tf`](modules/helm-deployment-values/variables.tf).

### Key outputs

| Module | Name | Description |
|---|---|---|
| `cluster_infrastructure` | `master_node_ssm_session_command` | Ready-to-run `aws ssm start-session` command for the primary (index 0) master node. |
| `cluster_infrastructure` | `master_node_ids` / `master_node_private_ips` | Instance IDs / private IPs of every master node (index 0 is the primary). |
| `cluster_infrastructure` | `control_plane_host` | Host (no port) cluster clients should use to reach kube-apiserver -- the HA load balancer's DNS name when `master_node_count > 1`, otherwise the primary master's private IP. Feeds `helm_values`'s `master_node_private_ip` input in `examples/complete`. |
| `cluster_infrastructure` | `cluster_main_security_group_id` / `security_group_ids` | ID of the cluster's main security group (created, or supplied via `cluster_main_security_group_id`), singular and as a single-element list (the latter for backward compatibility with `helm_values`'s `security_group_ids` input). |
| `cluster_infrastructure` | `docker_registry_bucket_name`, `system_bucket_name` | S3 buckets to reference from `helm/values.yaml`. |
| `cluster_infrastructure` | `kms_key_arn`, `s3_via_sts_role_arn`, `ssh_key_name` | Values needed by `apiSrv.cloudRegion.*` in `helm/values.yaml`; also feed `helm_values`'s matching inputs in `examples/complete`. |
| `cluster_infrastructure` | `generated_ssh_private_key_pem` | Sensitive. Only populated when `key_name` was left unset. |
| `helm_values` | `rendered` | Sensitive. A full `values.yaml` with every service configured and wired to this infrastructure -- see below. |
| `helm_values` | `admin_password` / `db_password` / `gitlab_root_password` | Sensitive. Only populated for the credentials you left unset. |

Full reference: [`modules/cluster-infrastructure/outputs.tf`](modules/cluster-infrastructure/outputs.tf),
[`modules/helm-deployment-values/outputs.tf`](modules/helm-deployment-values/outputs.tf).

## From infrastructure to a running cluster

1. `terraform apply`. User data on each instance writes its role into `bootstrap.env`
   automatically -- no manual EC2 user data editing needed (contrast with the generic
   [../README.md#node-configuration](../README.md#node-configuration) flow, which this module
   implements for you).
2. Connect to the master node:

   ```bash
   terraform output -raw master_node_ssm_session_command | bash
   ```

3. Watch first boot and the join flow:

   ```bash
   journalctl -fu k8s-first-boot.service
   kubectl get nodes -o wide
   ```

4. Write out the generated values file (it replaces `helm/values.yaml` wholesale -- it already
   configures every service):

   ```bash
   terraform output -raw helm_values_yaml > values.yaml
   ```

5. Continue with [TLS/PKI prerequisites](../../README.md) and `helmfile apply` as described in the
   root [CLAUDE.md](../../CLAUDE.md) / [helm/README.md](../../helm/README.md). Point `helmfile` at
   the generated file with `HELMFILE_VALUES=$(pwd)/values.yaml`.

## Design notes

- **No `backend` or `provider` block in the module itself.** Both are the calling root module's
  responsibility (see `examples/complete/versions.tf`) -- a module that hardcodes either
  cannot be reused across environments or accounts.
- **Public, versioned registry modules** (`terraform-aws-modules/{kms,s3-bucket,security-group}/aws`)
  are used instead of hand-rolled resources wherever one exists, for the same reason
  `cloud-pipeline`'s own EKS Terraform does: less custom code to maintain, and the defaults already
  encode AWS best practices (KMS key rotation, S3 `BucketOwnerEnforced` ownership, etc.).
- **Everything encrypts with one customer-managed KMS key**: EBS root volumes, the shared
  filesystem, and both S3 buckets.
- **The shared filesystem backend is pluggable** (`storage_type = "efs" | "fsx"`), matching the two
  options already documented in [../README.md#shared-filesystem-options](../README.md#shared-filesystem-options).
- **`helm_values_yaml` installs the full Cloud Pipeline service set by default**, mirroring
  `helm/values.yaml`'s own schema and defaults (see
  [`templates/helm-deployment-values.yaml.tpl`](modules/helm-deployment-values/templates/helm-deployment-values.yaml.tpl)): idp,
  apiSrv, dockerRegistry (with Clair), edge, git, search, billing, notifier, monitoring,
  storageLifecycle, dav, shareSrv, runPolicyManager and postDeploy hooks are all wired up and
  enabled, with infrastructure values (KMS key, buckets, roles, master IP) filled in and
  credentials generated where you don't supply your own. Any `enable_*` variable turns a given
  service back off; anything this module doesn't expose as a variable (image tags, resource
  sizing, SMTP servers, etc.) is still a `helm/values.yaml` edit away.

## HA (multi-master) control plane

Setting `master_node_count` to an odd number `>= 3` (3 is the typical choice) switches
`cluster-infrastructure` from a single master to a highly-available control plane:

- Every control-plane node runs its own stacked `etcd` member (kubeadm's default HA topology --
  no separate etcd nodes/cluster to manage).
- An internal AWS Network Load Balancer (`aws_lb.kube_api`, TCP/6443) fronts every control-plane
  node and becomes the kube-apiserver endpoint (`control_plane_host` output,
  `kubeadm`'s `controlPlaneEndpoint`). It reuses the module's existing internal-access security
  group, so no extra security group rule is needed.
- `controlPlaneEndpoint` has to be set before the primary's `kubeadm init` ever runs (patched into
  `kubeadm-init-config.yaml` at first boot, since the NLB's DNS name is only known at `terraform
  apply` time) because kubeadm bakes it into the API server cert's SANs at that point -- certs are
  only generated once, not reissued later, and every control-plane node shares the same certs via
  `--upload-certs`.
- Only the primary control-plane node (index 0) runs `kubeadm init`; nodes `1..N-1` join as
  additional control-plane/etcd members (`kubeadm join --control-plane`, `ROLE=control-plane-node`
  in `bootstrap.env`). There are only two node roles in this module -- control-plane and
  application -- so every control-plane node, primary and additional alike, receives the same
  Cloud Pipeline platform-service labels (`master_node_labels`, or the AMI's default label
  set) by default; any one of them can run the full service set. See
  [../README.md#node-roles](../README.md#node-roles) for the full role/bootstrap.env reference.
- The existing EFS-based join-credential exchange (`/opt/.temp_kube_join/`) that application
  nodes already use is reused for control-plane joins too, extended with the
  `kubeadm init --upload-certs` certificate key.

Single-master clusters (`master_node_count = 1`, the default) are completely unaffected: no load
balancer is created, `kubeadm-init-config.yaml`'s `controlPlaneEndpoint` is left unset, and every
output keeps returning the same values as before this feature existed.

## Certificate renewal (HA control plane)

kubeadm does not auto-renew control-plane component certs in the background (see
[kubeadm certs management](https://kubernetes.io/docs/tasks/administer-cluster/kubeadm/kubeadm-certs/)).
With `master_node_count > 1` every control-plane node keeps its own independent
`/etc/kubernetes/pki/`, seeded once at join time via `kubeadm init --upload-certs` -- there is no
"renew once, it propagates everywhere" step. Renewal has to be repeated **on every control-plane
node**, including the additional (non-primary) ones. Check expiration periodically and renew well
before the default ~1 year validity runs out; the CA certs themselves (`ca`, `front-proxy-ca`,
`etcd/ca`) are untouched by this -- `kubeadm certs renew` only rotates leaf certs signed by them.

Do this **one control-plane node at a time**, confirming each one is healthy before moving to the
next -- renewing/restarting more than one at once risks a quorum-wide outage.

1. List the control-plane node instance IDs:

   ```bash
   terraform output -json master_node_ids
   ```

2. Open an SSM session on one of them (the primary's command is also available directly via
   `terraform output -raw master_node_ssm_session_command`):

   ```bash
   aws ssm start-session --region <region> --target <instance-id>
   ```

3. Check expiration, then renew every cert this node holds (apiserver, apiserver-etcd-client,
   apiserver-kubelet-client, front-proxy-client, etcd server/peer, plus the embedded certs inside
   `admin.conf`/`controller-manager.conf`/`scheduler.conf`/`kubelet.conf`):

   ```bash
   sudo kubeadm certs check-expiration
   sudo kubeadm certs renew all
   ```

4. Restart the control-plane static pods so they actually pick up the new files -- kubelet does
   not restart a static pod just because a file under it changed on disk, so the running
   containers are still serving with the old certs until forced to reload:

   ```bash
   sudo crictl --runtime-endpoint unix:///run/cri-dockerd.sock ps --name 'kube-apiserver|kube-controller-manager|kube-scheduler|etcd'
   sudo crictl --runtime-endpoint unix:///run/cri-dockerd.sock stop <container-id>   # repeat for each of the 4 containers
   ```

   kubelet immediately restarts each one (they're static pods) using the freshly-renewed files.

5. Refresh this node's own kubeconfig and verify before moving on:

   ```bash
   sudo cp /etc/kubernetes/admin.conf /root/.kube/config
   sudo kubeadm certs check-expiration   # confirm new ~1-year expiry dates
   kubectl get nodes
   kubectl get pods -n kube-system -o wide | grep -E 'kube-apiserver|kube-controller-manager|kube-scheduler|etcd'
   ```

6. Repeat steps 2-5 for every other control-plane node. Application nodes need no action here --
   their kubelet client/serving certs rotate automatically (`rotateCertificates`, on by default).

### Manual CA certificate rotation

[Manual rotation of CA certificates](https://kubernetes.io/docs/tasks/tls/manual-rotation-of-ca-certificates/)
-- kubeadm has no built-in command for this (unlike leaf-cert renewal above), it's far more
involved, and should only be needed for a CA key compromise or hitting the long-lived
`caCertificateValidityPeriod` (10 years by default). Summary:

1. Back up `/etc/kubernetes/pki/` and all kubeconfigs on every control-plane node first.
2. Generate new CA material (`ca.crt`/`ca.key`, `front-proxy-ca.crt`/`front-proxy-ca.key`) on one
   control-plane node, then copy it to the others. Easiest: move the current files aside (kubeadm
   reuses them if they're still there) and let kubeadm regenerate them with the same subject/
   conventions it always uses:

   ```bash
   cd /etc/kubernetes/pki
   sudo mv ca.crt ca.crt.old; sudo mv ca.key ca.key.old
   sudo mv front-proxy-ca.crt front-proxy-ca.crt.old; sudo mv front-proxy-ca.key front-proxy-ca.key.old
   sudo kubeadm init phase certs ca
   sudo kubeadm init phase certs front-proxy-ca
   ```

   This cluster also has a third CA -- `etcd-ca` (stacked etcd) -- which the official guide doesn't
   cover; rotate it the same way if ever needed: `sudo kubeadm init phase certs etcd-ca` after
   moving aside `etcd/ca.crt`/`etcd/ca.key`. Alternatively, generate CA material with plain
   `openssl`/`cfssl` instead (e.g. for a corporate PKI's CA):

   ```bash
   openssl genrsa -out ca.key 2048
   openssl req -x509 -new -nodes -key ca.key -subj "/CN=kubernetes" -days 3650 -out ca.crt
   openssl genrsa -out front-proxy-ca.key 2048
   openssl req -x509 -new -nodes -key front-proxy-ca.key -subj "/CN=front-proxy-ca" -days 3650 -out front-proxy-ca.crt
   ```
3. Trust both the old and new CA at the same time (the key trick that avoids a hard outage):
   `kube-controller-manager --root-ca-file`, `kube-apiserver --client-ca-file` /
   `--kubelet-certificate-authority` / `--requestheader-client-ca-file`, `kube-scheduler
   --client-ca-file`, and every kubeconfig's `certificate-authority-data` all become an old+new
   bundle, then restart each component. kubeadm-specific gotcha: `--client-ca-file`/
   `--cluster-signing-cert-file` can't be a bundle -- copy the new CA to a separate file for those
   two flags ([kubeadm#1350](https://github.com/kubernetes/kubeadm/issues/1350)).

   ```bash
   cd /etc/kubernetes/pki
   # old = the files renamed *.old in step 2; new = the freshly generated ca.crt/front-proxy-ca.crt
   cat ca.crt.old ca.crt > ca-bundle.crt
   cat front-proxy-ca.crt.old front-proxy-ca.crt > front-proxy-ca-bundle.crt
   cp ca.crt ca-signing-only.crt   # new CA only, for the two flags that can't take a bundle

   # static pod manifests auto-restart their pod on change -- no manual restart needed below.
   # verify flag names first (they can shift between kubeadm versions):
   #   grep -- '-ca-file\|certificate-authority' /etc/kubernetes/manifests/kube-*.yaml
   sudo sed -i 's#--root-ca-file=.*#--root-ca-file=/etc/kubernetes/pki/ca-bundle.crt#' \
     /etc/kubernetes/manifests/kube-controller-manager.yaml
   sudo sed -i 's#--cluster-signing-cert-file=.*#--cluster-signing-cert-file=/etc/kubernetes/pki/ca-signing-only.crt#' \
     /etc/kubernetes/manifests/kube-controller-manager.yaml
   sudo sed -i 's#--client-ca-file=.*#--client-ca-file=/etc/kubernetes/pki/ca-bundle.crt#' \
     /etc/kubernetes/manifests/kube-apiserver.yaml
   sudo sed -i 's#--kubelet-certificate-authority=.*#--kubelet-certificate-authority=/etc/kubernetes/pki/ca-bundle.crt#' \
     /etc/kubernetes/manifests/kube-apiserver.yaml
   sudo sed -i 's#--requestheader-client-ca-file=.*#--requestheader-client-ca-file=/etc/kubernetes/pki/front-proxy-ca-bundle.crt#' \
     /etc/kubernetes/manifests/kube-apiserver.yaml
   sudo sed -i 's#--client-ca-file=.*#--client-ca-file=/etc/kubernetes/pki/ca-bundle.crt#' \
     /etc/kubernetes/manifests/kube-scheduler.yaml

   # every kubeconfig's certificate-authority-data -> base64 of the bundle
   for f in /etc/kubernetes/admin.conf /etc/kubernetes/controller-manager.conf \
            /etc/kubernetes/scheduler.conf /var/lib/kubelet/kubeconfig; do
     sudo sed -i "s#certificate-authority-data:.*#certificate-authority-data: $(base64 -w0 ca-bundle.crt)#" "$f"
   done
   ```

   Test this on a non-production cluster first -- flag names/paths above match a typical kubeadm
   layout but can vary by version, and a typo here affects every control-plane node's trust.
4. Wait for ServiceAccount token Secrets to pick up both CAs; restart in-cluster-config pods
   (kube-proxy, CoreDNS) and confirm healthy.
5. Roll the control-plane nodes one at a time: update each kubelet's CA trust and restart it,
   restart `kube-apiserver` using new-CA-signed leaf certs (`apiserver.crt`,
   `apiserver-kubelet-client.crt`, `front-proxy-client.crt`), restart `kube-scheduler`, check logs
   for TLS errors before moving to the next node.
6. Roll workload pods so they pick up the new trust bundle too -- annotate all
   Deployments/DaemonSets/StatefulSets to trigger a rolling replacement, bounded by a
   PodDisruptionBudget.
7. Update the `cluster-info` ConfigMap in `kube-public` with the new CA (needed for any future
   bootstrap-token joins).
8. Drop the old CA from every bundle in step 3 once everything is confirmed healthy on the new CA
   alone, and verify.

This is why the official guide assumes an HA control plane: while both CAs are trusted (steps
3-6), clients only see a brief reconnect as each apiserver restarts one at a time, since the other
control-plane nodes stay reachable through the NLB the whole time. A single-apiserver cluster
would see real downtime during that restart instead.

## Security patches and pre-reboot scripts

The AMI bakes in unattended OS security patching via `dnf-automatic`
(`packer/common/scripts/install_security_patches.sh`), excluding the pinned `kube*`/`docker*`/
`container*`/`runc*` packages, on a schedule set at build time by the packer
`security_patch_schedule` variable (default: weekly, Sunday 09:00 UTC). AL2023's
`dnf-automatic` can't reboot on its own, so the AMI also installs `smart-restart` plus a
`dnf-automatic.service` drop-in that runs `/var/lib/cloud-pipeline/system-updates/reboot.sh`
whenever a patch actually required a reboot. Before rebooting, `reboot.sh` runs every script it
finds in `pre_reboot_scripts/<role>/` for this node's role -- see
[../README.md#platform-configuration](../README.md#platform-configuration) for the full
mechanism and how those directories are populated.

Three module variables let you manage all of this on already-running nodes, without rebuilding
the AMI or replacing any instance:

| Variable | What it does |
|---|---|
| `security_patch_schedule` | A systemd `OnCalendar` expression (e.g. `"Sun *-*-* 09:00:00"`) re-applied to the `dnf-automatic` timer on every node. Unset by default, which skips this entirely. |
| `pre_reboot_scripts` | Per-role `map(map(bool))` toggling the AMI's built-in grace-shutdown scripts on or off -- `true` symlinks `<name>.sh` into that role's `pre_reboot_scripts/` directory, `false` removes the symlink. |
| `custom_pre_reboot_scripts` | Per-role `map(list(string))` of local file paths. Each file's content is pushed to every matching node, made executable, and symlinked in the same way -- for scripts that aren't baked into the AMI at all. |

All three are implemented the same way, in `modules/cluster-infrastructure/security-patch-schedule.tf` and
`modules/cluster-infrastructure/pre-reboot-scripts-sync.tf`: each resolves to a list of shell commands (a
`sed`/`systemctl` pair for the schedule; `ln -sf`/`rm -f` for built-in scripts; `echo | base64 -d`
+ `chmod` + `ln -sf` for custom ones) and hands them to the reusable
[`modules/ssm-run-command`](modules/ssm-run-command) module -- one instance per target node,
keyed by `triggers` so changing a value and re-applying is enough to roll it out everywhere.
`ssm-run-command` itself just waits for the instance to register with SSM, then runs
`aws ssm send-command` / `aws ssm wait command-executed` through a `local-exec` provisioner.
A node is only ever targeted when it actually has something to do: `security_patch_schedule`
is skipped entirely while unset, and `pre_reboot_scripts_sync` skips any node whose resolved
command list ends up empty (e.g. an `application` node with every `pre_reboot_scripts` toggle
`false` and no `custom_pre_reboot_scripts` entries for that role).

This requires the `aws` CLI to be installed and authenticated wherever `terraform apply` runs,
with `ssm:SendCommand` / `ssm:GetCommandInvocation` permissions -- but no SSH, no bastion, and no
VPC network path to the nodes at all, since SSM traffic goes over the AWS API using the
`AmazonSSMManagedInstanceCore` permissions every node's instance profile already has (the same
mechanism behind the `master_node_ssm_session_command` output above).

If the `aws` CLI isn't installed, this fails at `apply` time, not at `plan`/`validate` time --
Terraform never checks whether a `local-exec` command exists ahead of running it. The script shells
out to `aws` directly (rather than going through the AWS provider's own credentials/API client), so
a missing CLI surfaces as a plain `aws: command not found` from the provisioner, which fails that
`null_resource` (inside `ssm-run-command`) and the `apply` as a whole -- for whichever of the three
variables above you set. Note that `pre_reboot_scripts` ships with built-in defaults (two scripts
enabled for `master`), so this can happen even if you never touch any of these three variables
yourself.

**`enable_ssm_run_commands`** (default `true`) is the master switch for all of the above. Set it
`false` when the `aws` CLI genuinely isn't available (or wanted) wherever `terraform apply` runs:
`security_patch_schedule_targets` and `pre_reboot_sync_targets` both become empty regardless of
every other setting, so neither module ever shells out to `aws`, no matter what
`security_patch_schedule` / `pre_reboot_scripts` / `custom_pre_reboot_scripts` are set to. Every
other resource (EC2, EFS/FSx, IAM, S3, etc.) is unaffected -- you'll just need to manage the
dnf-automatic schedule and pre-reboot script symlinks another way (EC2 user data, or manually
over SSH/SSM) if you still need them.
