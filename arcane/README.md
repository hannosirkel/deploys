# Arcane GitOps State

This application root holds the Kubernetes resources of Arcane, a bookkeeping
application. Its source and image build live in the private repository
`hannosirkel/arcane`.

These manifests describe desired state only. Orange declares the Argo CD
Applications that reconcile them.

## Two environments

| Overlay | Namespace | Port | Database claim | Holds |
| --- | --- | --- | --- | --- |
| `live` | `arcane` | 8151 | 10Gi | Real books |
| `test` | `arcane-test` | 8152 | 2Gi | Invented companies only |

The contract test checks both overlays and refuses a third directory under
`overlays/`.

## The database server

Each overlay chooses its server under `components:`.

| Components | Meaning |
| --- | --- |
| `own-postgresql` | The environment has its own server and uses it |
| `own-postgresql` and `shared-postgresql` | The application uses the shared server. Its own keeps running for the way back, and only backup and recovery pods reach it |
| `shared-postgresql` | The own server is gone. The claim stays declared in the base |

`shared-postgresql` is the server `postgresql` in the namespace `postgresql`, which
Orange runs. The component changes both addresses, sets `ARCANE_OWNER_ROLE` and
`ARCANE_SERVICE_ROLE`, and moves the application's egress. The passwords come from
the same Secrets.

| Overlay | Lines under `components:` for the shared server | Database | Roles |
| --- | --- | --- | --- |
| `live` | `shared-postgresql` | `arcane` | `arcane_owner`, `arcane_service` |
| `test` | `shared-postgresql`, then `shared-postgresql/test` | `arcane_test` | `arcane_test_owner`, `arcane_test_service` |

`test` first needs a build of Arcane that reads the two role settings: an older one
accepts only the names of `live`, and its migration fails.

These lines point the application at the other server. They move no data. The last
column of the table at the end of `tests/manifests.sh` says what each overlay uses
now (`own`, `both` or `shared`), and changes with it. The test renders all three for
both overlays.

## What is here

- **The application** is one Deployment with one replica and strategy `Recreate`.
  The old version stops before the init container `migrate` changes the schema.
- **Two database roles.** `migrate` connects as the owner, the service as the
  service role. On its own server the superuser creates both once, and later only
  the backup pod uses it. The service cannot change the schema, and row security
  applies to it. The service container never sees the owner's password.
- **The own server**, PostgreSQL 19, is a StatefulSet with its data on the claim
  `arcane-postgresql-19`. Its Service has no external address. An init script
  creates the roles and the database once, on an empty data directory. **A later
  change of a password in the Secret does not change the role:** run `ALTER ROLE`
  in the database as well. **If the script fails, a restart does not run it again:**
  PostgreSQL looks ready, and `migrate` or the service cannot connect. Compare both
  roles, the owner of the database and its grants with the script. Then run the
  missing statements by hand as the superuser. Do not delete the claim.
- **Containers** run as a fixed non-root user with a read-only root file system,
  no privilege escalation, no capabilities and the `RuntimeDefault` seccomp
  profile. The application writes only to `/tmp`, for large uploads.
- **The Service** of the application is `ClusterIP` with one `externalIP`. There is
  no Ingress, NodePort or LoadBalancer.

## Who may connect

The policies deny every other connection between pods and to or from outside.

| From | To |
| --- | --- |
| The source ranges that Orange patches in | The application on 8000 |
| The application | The PostgreSQL server that it uses, on 5432, and cluster DNS |
| The backup and recovery pods | The own server on 5432, and cluster DNS |
| The application; the backup pod | TCP 443 on public addresses |

The application needs HTTPS for the signing keys of Cloudflare Access. A
NetworkPolicy cannot match a host name. So the rule allows public addresses and
excludes the private ranges and the other blocks that the policy lists. They cover
the cluster's own networks.

**What the policies cannot do.** Kubernetes always lets the node reach the pods
that it hosts. A process on the node, or a pod in the node's own network, can open
a connection to the application and to PostgreSQL. There, only the identity check
and the database password protect them; `/books/healthz` answers without identity. These manifests cannot change that: who may run a process on the node, and
its firewall, are Orange's. The node's own public addresses stay reachable on 443
until Orange excludes them.

## What the platform supplies

`orange` owns everything below. The values come from its private inventory and
from OpenBao, and never enter this repository.

| Supplied | Where | Detail |
| --- | --- | --- |
| Namespaces | `arcane`, `arcane-test` | With the Restricted Pod Security labels |
| Secret `arcane-database-admin` | Each namespace | Keys `POSTGRES_SUPERUSER_PASSWORD` and `ARCANE_OWNER_PASSWORD` |
| Secret `arcane-runtime-credentials` | Each namespace | Key `ARCANE_SERVICE_PASSWORD` |
| Secret `arcane-registry` | Each namespace | Type `kubernetes.io/dockerconfigjson`, read access to the private package |
| Service address | Service `arcane` | JSON patch: replace `/spec/externalIPs/0` with the WireGuard address |
| Ingress source ranges | NetworkPolicy `allow-app-ingress` | JSON patch: replace `/spec/ingress/0/from` |
| Node addresses | NetworkPolicy `allow-https-egress` | JSON patch: append each public IPv4 address of the node, as a `/32`, to `/spec/egress/0/to/0/ipBlock/except` |
| Settings | Deployment `arcane`, container `app` | Strategic merge on `env`: `ARCANE_ORIGIN`, `ARCANE_ACCESS_ISSUER`, `ARCANE_ACCESS_AUDIENCE`, `ARCANE_ADMIN_EMAILS`, and `ARCANE_ACCESS_SERVICE_TOKENS` when a machine needs access |
| Ports | 8151 live, 8152 test | To be reserved in the platform's port list |
| Shared server | Namespace `postgresql` | Service and pods as `shared-postgresql` names them, with the database and roles, and ingress from the pods with component label `app` |
| Backup and recovery pods | Each namespace with an own server | Component labels `backup` and `recovery`. The backup dumps as `postgres`, because row security hides rows from other roles. The restore runs as `arcane_owner`, or the restored tables get the wrong owner |

The tracked values are reserved placeholders. Without the patches the
ingress rule admits only a documentation range, and no sign-in can pass.

## Promotion

Two workflows of the application write the digests, each in its own overlay:

- `deploy-test.yml`, when the `deploy-test` label is applied to a pull request:
  `arcane/overlays/test/kustomization.yaml`.
- `release.yml`, on a milestone tag of the application's `main`:
  `arcane/overlays/live/kustomization.yaml`.

Never edit a digest by hand. The image entry carries exactly `name`, `newName`
and `digest`, and the file has one `digest:` line; the workflow refuses anything
else.

**Rollback** promotes an earlier digest again. It does not undo a migration. If the
older version cannot run on the newer schema, restore the backup from before the
promotion.

## Validate

```bash
bash arcane/tests/manifests.sh
kubectl kustomize arcane/overlays/live | kubeconform -strict -summary
kubectl kustomize arcane/overlays/test | kubeconform -strict -summary
```
