<div align="center">

<a href="https://libredevops.org">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://libredevops.org/assets/libre-devops-white.png">
    <img alt="Libre DevOps" src="https://libredevops.org/assets/libre-devops-black.png" width="300">
  </picture>
</a>

# Terraform for Azure

A single GitHub Action to plan, apply, and destroy Terraform on Azure, with tflint and trivy gating.

[![CI](https://github.com/libre-devops/terraform-azure/actions/workflows/ci.yml/badge.svg)](https://github.com/libre-devops/terraform-azure/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/libre-devops/terraform-azure?sort=semver&label=release)](https://github.com/libre-devops/terraform-azure/releases/latest)
[![Last commit](https://img.shields.io/github/last-commit/libre-devops/terraform-azure)](https://github.com/libre-devops/terraform-azure/commits)
[![License](https://img.shields.io/github/license/libre-devops/terraform-azure)](./LICENSE)

</div>

---

## Overview

`terraform-azure` is one composite GitHub Action that runs the full Terraform lifecycle against
Azure: init, validate, lint, scan, plan, apply, and destroy, driven by `run-*` toggles. It replaces
the separate `terraform-plan-azure`, `terraform-plan-destroy-azure`, `terraform-apply-azure`, and
`terraform-destroy-azure` actions. It authenticates to Azure with OIDC, gates configuration with
[tflint](https://github.com/terraform-linters/tflint) and
[trivy](https://github.com/aquasecurity/trivy), and checks the plan with
[conftest](https://github.com/open-policy-agent/conftest). It builds on the
[LibreDevOpsHelpers](https://www.powershellgallery.com/packages/LibreDevOpsHelpers) PowerShell
module and follows the [Libre DevOps Terraform standard](https://libredevops.org/docs/documents/terraform-standards).

## Usage

```yaml
jobs:
  terraform:
    runs-on: ubuntu-latest
    permissions:
      id-token: write   # required for Azure OIDC
      contents: read
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false

      - name: Terraform plan
        uses: libre-devops/terraform-azure@98bac201c32535f458f5fcd1ce844c045828bb3d # v1.2.0
        with:
          terraform-code-location: examples
          terraform-stack-to-run-json: '["complete"]'
          run-terraform-plan: true
          arm-client-id: ${{ vars.AZURE_CLIENT_ID }}
          arm-tenant-id: ${{ vars.AZURE_TENANT_ID }}
          arm-subscription-id: ${{ vars.AZURE_SUBSCRIPTION_ID }}
          # The remote state account is firewalled. The action opens this runner's IP before the
          # run and always closes it after (on by default). These come from the org secrets the
          # tenant bootstrap sets.
          firewall-storage-account-name: ${{ secrets.TFSTATE_STORAGE_ACCOUNT }}
          firewall-storage-resource-group: ${{ secrets.TFSTATE_RESOURCE_GROUP }}
          # Where the state lives, for a stack that declares an empty azurerm backend.
          terraform-init-extra-args-json: >-
            ["-reconfigure",
            "-backend-config=resource_group_name=${{ secrets.TFSTATE_RESOURCE_GROUP }}",
            "-backend-config=storage_account_name=${{ secrets.TFSTATE_STORAGE_ACCOUNT }}",
            "-backend-config=container_name=${{ secrets.TFSTATE_BLOB_CONTAINER }}"]
```

A moving `v1` tag exists, but the examples here use a pinned commit. Add `run-terraform-apply: true`
to apply the saved plan. A destroy is a run of its own: `run-terraform-plan: false`,
`run-terraform-plan-destroy: true` and `run-terraform-destroy: true`. The lint, scan and policy
checks are skipped on a destroy run.

### Sign-in

The action signs in with [`azure/login`](https://github.com/Azure/login) and the job's OIDC token.
The application or managed identity behind `arm-client-id` needs a federated credential for the
repository. Every way to sign in needs `arm-subscription-id`, and these also need
`use-azure-oidc-login: false`:

- **Client secret**: `use-azure-client-secret-login: true`, with `azure-credentials` (the JSON block
  that `azure/login` reads) and `arm-client-id`, `arm-tenant-id` and `arm-client-secret` (which
  Terraform reads).
- **Managed identity**, on a self-hosted runner that has one:
  `use-azure-managed-identity-login: true`, with `arm-client-id` for a user-assigned identity and
  without it for the system-assigned one.
- **None**: Terraform uses the Azure CLI session an earlier step opened.

### State

The action gives `terraform init` a state key for each stack: the repository name, then the stack's
path with hyphens, such as `terraform-azure-examples-minimal.tfstate`. When the code location is more
than one folder deep, the key starts at the folder two levels above the stack instead, so set
`terraform-init-create-backend-state-file-prefix` to keep repositories that share a container apart.
`terraform-workspace` (default `dev`) separates environments within that key. The backend signs in
with Entra ID, not an account key, unless `backend-use-azure-ad-auth` is false.

Init runs with `-reconfigure` and no `-upgrade`, so a stack's `.terraform.lock.hcl` decides the
provider versions. To take the newest the constraints allow, set `terraform-init-extra-args-json` to
`'["-reconfigure", "-upgrade"]'`. What you set there replaces the default, so keep `-reconfigure` in it.

### Variables

A stack's variables get their values in three ways, and none of them needs the extra arguments.

- **Files Terraform reads by itself.** A `terraform.tfvars` or `*.auto.tfvars` in a stack's folder is
  loaded with nothing to set.
- **Files you name.** `terraform-var-files-json` is a JSON array of variable files, in the order
  Terraform is to read them (a later file wins). A relative path is looked for in each stack's own
  folder, so `["dev.tfvars"]` gives every stack its own `dev.tfvars`, and a stack that has none is
  planned without it, with a line in the log saying so. A full path, such as
  `${{ github.workspace }}/common.tfvars`, goes to every stack. A file that is in no stack of the run
  fails it before anything is planned. The same files go to `plan` and to `plan-destroy`, which needs
  the values the plan had.
- **Single values.** Set `TF_VAR_name` in the step's `env:`. It stays off the command line, a secret
  in it is masked in the log as any other is, and a stack that does not declare the variable ignores
  it, where a `-var` it does not declare is an error.

```yaml
      - uses: libre-devops/terraform-azure@v1
        env:
          TF_VAR_admin_object_id: ${{ secrets.ADMIN_OBJECT_ID }}
        with:
          terraform-stack-to-run-json: '["all"]'
          terraform-var-files-json: '["dev.tfvars"]'
```

Terraform reads the environment first, then `terraform.tfvars`, then the `*.auto.tfvars` files, and
last the files named here and any `-var` in the extra arguments, each overriding the ones before.
Naming files needs a LibreDevOpsHelpers newer than 3.9.0, whose plan takes `-VarFile`.

### Conftest

`run-conftest` is on by default. It checks the plan against the Rego policies in
[`terraform-rego-policies`](https://github.com/libre-devops/terraform-rego-policies), cloned from
`main` on each run. A `deny` finding fails the run. A `warn` finding, such as a name that breaks the
naming convention, is only printed unless `conftest-fail-on-warn` is true. To use your own policies,
set `conftest-policies-path` (a folder in the checkout) or `conftest-policies-repo` and
`conftest-policies-ref` (a repository with a `policies` folder, and its branch or tag).

### Terraform policy

`libre-devops/terraform-azure/policy` checks [Terraform policies](https://developer.hashicorp.com/terraform/policy)
(`.policy.hcl`) and their tests (`.policytest.hcl`) with `tfpolicy`: the format, the
[Libre DevOps standard](https://libredevops.org/docs/documents/terraform-policy-standards), the attributes
they read against the provider schemas, and the tests, which have to prove something. It signs in to
nothing, so it can run on every pull request. It needs `terraform` on the path.

```yaml
      - name: Check the Terraform policies
        uses: libre-devops/terraform-azure/policy@98bac201c32535f458f5fcd1ce844c045828bb3d # v1.2.0
        with:
          policies-path: policies
          tests-path: tests   # empty when the tests are beside the policies
```

The main action does the same with `run-tfpolicy: true`, after it signs in and before it plans. Neither
judges a real plan: that takes HCP Terraform or Terraform Enterprise, with the folder attached as a policy set.
Without one, `terraform plan -policies=...` reports an error, judges nothing and still exits 0.

## Inputs

Every input is optional, and booleans are the strings `true` and `false`. The main ones are below with
their defaults; [`action.yaml`](./action.yaml) and [`policy/action.yaml`](./policy/action.yaml)
describe them all. Neither action has outputs.

- **Stacks**: `terraform-code-location` (`examples`), `terraform-stack-to-run-json` (`["complete"]`,
  or `["all"]` for every numbered stack) and `terraform-workspace` (`dev`, created when it is missing).
- **Steps, on by default**: `run-terraform-init`, `run-terraform-validate`, `run-terraform-plan`,
  `run-tflint`, `run-trivy` and `run-conftest`. `terraform fmt -check` runs on every stack.
- **Steps, off by default**: `run-terraform-apply`, `run-terraform-plan-destroy`,
  `run-terraform-destroy` and `run-tfpolicy`.
- **Terraform version**: `terraform-version` (`latest`) takes a full version such as `1.17.3`, a prefix
  such as `1.17` for its newest patch, `latest` or `latest-1`. With `install-tenv-terraform: false` the
  action uses the `terraform` on the path.
- **Extra arguments**, as JSON arrays: `terraform-init-extra-args-json` (`["-reconfigure"]`), and the
  same for `plan`, `plan-destroy`, `apply`, `destroy`, `tflint` and `trivy` (`[]`), such as
  `terraform-plan-extra-args-json` and `tflint-extra-args-json`.
- **Variable files**: `terraform-var-files-json` (`[]`), for `plan` and `plan-destroy` alike. See
  [Variables](#variables).
- **Findings**: `tflint-softfail`, `trivy-softfail` and `tfpolicy-softfail` (`false`) log findings
  instead of failing. `trivy-skip-checks` lists check ids to skip, and is not used when the repository
  has a Trivy ignore file.
- **Firewalls**: `add-current-ip-to-storage-before-tf-run` (`true`, skipped with a warning until the
  account and its resource group are named), `add-current-ip-to-key-vault-before-tf-run` (`false`) and
  `open-nsp-for-runner` (`false`, for a network security perimeter) let the runner in before the run
  and always close after it. The action waits `firewall-propagation-seconds` (`30`) after opening one.
- **Locks**: `remove-resource-group-locks-before-tf-run` (`false`) takes the locks off the plan's
  resource groups before an apply or a destroy, and puts them back after an apply.
- **Logs**: `log-level` (`INFO`), `log-format` (`Text`, or `Json` for structured records) and
  `debug-mode` (`false`).

The policy action takes `policies-path` (`policies`), `tests-path` (`tests`), `install-tfpolicy`
(`true`), `tfpolicy-version` (`0.5.0`), `exclude-rules-json` (`[]`), `soft-fail` (`false`),
`log-level` and `log-format`.

## Requirements

- An Azure identity federated for OIDC (no stored secrets), with the roles its Terraform needs, and
  `permissions: id-token: write` on the job.
- A storage container for the state, which the identity can read and write. To open the account's
  firewall, the identity also has to be able to change its network rules.
- PowerShell 7 and the Azure CLI on the runner. The `ubuntu-latest` runner has both.
- Terraform (installed by the action via tenv), and tflint, trivy and conftest (installed by the
  action when they run). On a self-hosted runner without tenv, the action installs it with Homebrew,
  or with Chocolatey on Windows.
- `tfpolicy`, when checking Terraform policies, is installed by the action. It is free to use under
  HashiCorp's own licence agreement, not an open source one.

## Developing and releasing

Local development and releases use **PowerShell 7+** and **[`just`](https://github.com/casey/just)**
(`brew install just`, or `uv tool add rust-just` then `uv run just <recipe>`), since the recipes
wrap the same [LibreDevOpsHelpers](https://www.powershellgallery.com/packages/LibreDevOpsHelpers)
module the action runs. `just update-ldo-pwsh` installs or force-updates that module from PSGallery;
`just validate` and `just test` run the checks (with `just scan` for Trivy only and `just pwsh-analyze`
for PSScriptAnalyzer only); to release, bump and publish with
`just increment-release [patch|minor|major]`, then move the major alias with `just force-push-tag v1`.

## Contributing

Issues and pull requests are welcome. Please read the
[Libre DevOps standards](https://libredevops.org/docs/documents) and keep changes consistent with
them. Run the repository checks before opening a pull request.

## License

Released under the [MIT License](./LICENSE).

---

<div align="center">
<sub>
Part of <a href="https://libredevops.org">Libre DevOps</a>: free, open, and opinionated DevOps
tooling and standards. This project is provided as-is, without warranty; review and test it
against your own requirements before use in production.
</sub>
</div>
