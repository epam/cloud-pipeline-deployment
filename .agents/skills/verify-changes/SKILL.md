---
name: verify-changes
description: Find and run the checks a change owes, from what it touches and what that can reach. Use after editing any file, when about to call a change finished, or when asked whether something passes.
---

# Verifying a change

The Verify step. Decide what to run from the diff itself — the paths in it, and what those paths can reach.

**The checks are the pull-request workflows in `.github/workflows/`** — run locally what each one runs
for the paths it watches. Read the workflow for the exact commands and tool versions; the list below is
which one a path owes.

| Paths in the diff | Check | Workflow |
|---|---|---|
| `helm/cloud-pipeline/**` | `helm dependency update` + `helm lint` on each chart touched | `helm-lint.yaml` |
| `helm/**` | `helmfile template` from `helm/` (needs `HELM_DIFF_IGNORE_UNKNOWN_FLAGS=true` and a `CP_BUILD_VERSION.txt` — delete it afterwards, it is not tracked) | `helmfile-template.yaml` |
| `**/*.sh` | `shellcheck --severity=warning` on each script touched, outside `helm/hooks/post-deploy/assets/` | `shellcheck.yaml` |
| `packer/**` | `packer fmt --check`, `packer init`, `packer validate -syntax-only` in each build directory touched | `packer-validate.yaml` |
| `infra/terraform/**` | `terraform fmt -check -recursive` in `infra/terraform`, then `terraform init -backend=false` + `terraform validate` in each example | `terraform-validate.yaml` |
| `AGENTS.md`, `CLAUDE.md`, `.claude/`, `.cursor/`, `.cursorignore`, `.github/instructions/`, `.agents/` | `.agents/skills/modifying-instructions/scripts/verify-instructions.sh` | — |

**A `lib` chart change reaches every chart that depends on it** — lint and template them all, not
just `lib`.

**Never against a live cluster or account.** `helmfile apply`/`sync`/`diff`, `terraform plan`/`apply`
and `packer build` need credentials and change or read real infrastructure; they are not checks. Never
escalate to one because a lighter check was unavailable.

**A partial toolchain is the normal case here.** You satisfy a check by running it *or* by recording
that the tool was absent. A declared skip is a correct outcome; a silent one is not.

Where the table finds nothing — `README.md` files outside `helm/`, the scripts under
`helm/hooks/post-deploy/assets/` — nothing else will check the path later either, so reading the diff is the verification.
