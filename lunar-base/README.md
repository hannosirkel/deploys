# Lunar Base GitOps State

This application root holds the namespaced Kubernetes resources for the Lunar
Base online card game. The game's source and its image build live in
[`plepicgames/lunar-base`](https://github.com/plepicgames/lunar-base).

These manifests describe desired state only. Orange's Argo CD Applications
`lunar-base` and `lunar-base-test` reconcile the two overlays.

## Two environments

The game has two environments, live and test. Test came back by the operator's
decision of 2026-12-05, which replaces the one-environment decision of
2026-10-11. Test receives one pull request's own build when the application's
`deploy-test` label is applied, and is served at `/play/lunar-base` on the
shop's test hostname.

The contract test checks both overlays and refuses a third directory under
`overlays/`, so another overlay cannot appear without its own assertions.

## What is here

`base/` defines one Deployment, its Service, the claim for the game logs, and
two NetworkPolicies: default-deny, and ingress to the game. The two overlays
are the deployable roots:

| Overlay | Namespace | Port on the WireGuard address | Jev | Egress |
| --- | --- | --- | --- | --- |
| `live` | `lunar-base` | 8141 | on, key from the Secret `lunar-base-jev` | DNS, and TCP 443 to public addresses |
| `test` | `lunar-base-test` | 8142 | off: no Secret is referenced | none |

- **One replica, strategy `Recreate`.** The lobby and every game live in the
  memory of one process. There is no autoscaler and no PodDisruptionBudget.
  Each deployment ends the games in progress. See the application's decision
  [0005](https://github.com/plepicgames/lunar-base/blob/main/docs/decisions/0005-run-one-replica-with-recreate.md).
- **Game logs.** The claim `lunar-base-games` (1Gi) is mounted at
  `/var/lib/lunar-base/games`, the only writable path. The server deletes a
  log after 30 days.
- **The container** runs as user and group 10001 with a read-only root
  filesystem, no privilege escalation, no capabilities and the `RuntimeDefault`
  seccomp profile. The image must run under that numeric user.
- **The Service** is `ClusterIP` and declares only the Orange WireGuard address
  as an `externalIP`. There is no Ingress, NodePort or LoadBalancer.
- **HTTPS egress is wide on purpose.** A NetworkPolicy cannot match a host
  name, and the Jev service publishes no fixed range. The rule allows TCP 443
  to public addresses only: it excludes every special-use IPv4 block, and the
  private-range exclusions cover the cluster's own networks.

## What the platform supplies

`orange` owns everything below. The values come from `orange-inventory` and
never enter this repository. The contract test never sees them.

| Supplied | Where | Detail |
| --- | --- | --- |
| Namespaces | `lunar-base`, `lunar-base-test` | With the Restricted Pod Security labels. This root declares no Namespace |
| Jev Secret | namespace `lunar-base` only | An External Secrets projection that creates the Secret `lunar-base-jev` with the key `api-key`. The live Deployment cannot start without it. Test needs none |
| Ingress source ranges | NetworkPolicy `allow-game-ingress` | JSON patch: replace `/spec/ingress/0/from`. The tracked `192.0.2.0/24` is a documentation range (RFC 5737), so an unpatched Application admits nobody |
| Allowed origins | Deployment `lunar-base`, container `game` | Strategic-merge patch on `env`, keyed on `name`: `LUNAR_ALLOWED_ORIGINS`, as a literal `value`. The tracked `https://example.com` is a reserved name that matches no real browser |
| Ports | 8141 live, 8142 test | Reserved in the platform's port list; each public route points at its port |

## Promotion

The overlay begins on the all-zero SHA-256 sentinel. It names an image that
was never built, so a workload that reaches a cluster on it fails to pull.

Two workflows of `plepicgames/lunar-base` write the digests, each in its own
overlay and nowhere else. Both rewrite the one `digest:` line of the `images:`
entry for `ghcr.io/plepicgames/lunar-base`:

- `release.yml`, on a merge to the application's `main`:
  `lunar-base/overlays/live/kustomization.yaml`.
- `deploy-test.yml`, when the `deploy-test` label is applied to a pull request:
  `lunar-base/overlays/test/kustomization.yaml`.

The entry carries exactly `name`, `newName` and `digest`, in that order, and
the contract test refuses a fourth key. Never edit a digest by hand. Roll back
by promoting a known-good digest.

The contract test asserts a digest shape, not a digest value, so the sentinel
and a promoted digest both pass.

## Validate

```bash
bash lunar-base/tests/manifests.sh
kubectl kustomize lunar-base/overlays/live >/dev/null
kubectl kustomize lunar-base/overlays/test >/dev/null
```
