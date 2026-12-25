# Deploys GitOps State

This shared repository holds deployable GitOps state for multiple applications.
Each application owns a top-level `<app>/` directory containing its base,
overlays, tests, and application-specific documentation. Add future
applications as sibling roots without making the repository root a deployable
Kustomization.

The repository currently has six sibling application roots:

- `servitium/` contains the shared Servitium workload definition and its live
  and test overlays.
- `plepic/` contains the shared Plepic site-and-shop stack and isolated live
  and test overlays. See [`plepic/README.md`](plepic/README.md) for its
  ownership, exposure, secret-bootstrap, promotion, and recovery contracts.
- `lousydeal/` contains the shared Lousy Deal store stack and isolated live
  and test overlays. See [`lousydeal/README.md`](lousydeal/README.md) for its
  ownership, exposure, secret-bootstrap, and promotion contracts.
- `ai-portal/` contains the first LibreChat model policy and a live overlay.
  Its workload and Argo CD Application are not yet present, so it is inert on
  merge. See [`ai-portal/README.md`](ai-portal/README.md).
- `lunar-base/` contains the Lunar Base online card game and two overlays,
  `live` and `test`. Test receives one pull request's build on the
  application's `deploy-test` label and runs with Jev off. See
  [`lunar-base/README.md`](lunar-base/README.md).
- `arcane/` contains the Arcane bookkeeping application with its PostgreSQL, and
  two overlays, `live` and `test`. Orange has no Argo CD Application for it yet,
  so it is inert on merge. See [`arcane/README.md`](arcane/README.md).

Servitium's two deployable overlays are:

- `servitium/overlays/live` deploys the production `servitium` workload. Its
  state is merge-promoted.
- `servitium/overlays/test` deploys the isolated `servitium-test` workload.
  Its image digest is label-promoted and its overlay is replaceable.

Both overlays start on the known-good Servitium image digest so the test
Application can bootstrap independently. Later promotions update each overlay
without changing the other.

Orange/Ansible owns namespace creation and Restricted Pod Security labels;
these GitOps overlays only contain namespaced workload resources. Both use a
ClusterIP Service that declares only the node's WireGuard address
`192.168.21.2` as an `externalIP`; neither allocates a LoadBalancer or
NodePort. Their NetworkPolicies admit direct WireGuard and administrator-LAN
sources, while host firewalls restrict Mihkel to the declared endpoints and
keep TCP 8098 and 8099 out of the public allow-list. The manifest tests enforce
the environment boundaries, restricted non-root container contract,
default-deny policy, DNS egress, and MySQL-only egress.

Validate Servitium locally with:

```bash
bash servitium/tests/manifests.sh
kubectl kustomize servitium/overlays/live >/dev/null
kubectl kustomize servitium/overlays/test >/dev/null
```

Validate Plepic locally with:

```bash
bash plepic/tests/manifests.sh
kubectl kustomize plepic/overlays/live >/dev/null
kubectl kustomize plepic/overlays/test >/dev/null
```

Validate Lousy Deal locally with:

```bash
bash lousydeal/tests/manifests.sh
kubectl kustomize lousydeal/overlays/live >/dev/null
kubectl kustomize lousydeal/overlays/test >/dev/null
```

Validate Lunar Base locally with:

```bash
bash lunar-base/tests/manifests.sh
kubectl kustomize lunar-base/overlays/live >/dev/null
kubectl kustomize lunar-base/overlays/test >/dev/null
```

Validate Arcane locally with:

```bash
bash arcane/tests/manifests.sh
kubectl kustomize arcane/overlays/live >/dev/null
kubectl kustomize arcane/overlays/test >/dev/null
```

The `Validate` workflow runs all six application roots' checks for pull
requests and pushes to `main`. The repository root remains non-deployable.

## Governance

This repository is governed by
[`architecture`](https://github.com/hannosirkel/architecture), which owns the
catalogue, the shared standards, and the generated section of
[`AGENTS.md`](AGENTS.md). Read `AGENTS.md` before changing anything here.

It owns deployable desired state, the promotion and rollback rules, and the
manifest validation. It does not own application source, the Argo CD
`Application` objects and namespaces that `orange` owns, or live private values,
which `orange-inventory` holds.

**It is public and must stay safe to publish.** It carries no secret value of
any kind. The sanctioned path for a secret is named in
[`standards/gitops-and-deployment.md`](https://github.com/hannosirkel/architecture/blob/main/standards/gitops-and-deployment.md).
