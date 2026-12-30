#!/usr/bin/env bash
set -euo pipefail

# Renders both Arcane overlays, and a copy of each in every state of a move to the
# shared PostgreSQL server, and asserts what must stay true: which role and
# password each container gets, the restricted containers, who may connect to
# whom, and that every private value is a reserved placeholder. Refuses rather
# than skips when a tool or an overlay is absent.

for tool in kubectl ruby; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "$tool is not on PATH; refusing rather than checking nothing" >&2
    exit 1
  fi
done

cd "$(dirname "$0")/../.."
temporary="$(mktemp -d)"
trap 'rm -rf -- "$temporary"' EXIT

# Nothing below asserts anything about a third overlay, so one would be
# deployable and unchecked.
overlays="$(find arcane/overlays -mindepth 1 -maxdepth 1 | sort | tr '\n' ' ')"
if [ "$overlays" != 'arcane/overlays/live arcane/overlays/test ' ]; then
  echo "arcane must have exactly two overlays, live and test; found: $overlays" >&2
  exit 1
fi

# Which servers an environment has: `own` alone, `both` once the application uses
# the shared one, and `shared` once its own server is gone. Prints the lines that
# an overlay has under `components:`.
components() { # environment, servers
  if [ "$2" != shared ]; then echo '  - ../../components/own-postgresql'; fi
  if [ "$2" != own ]; then
    echo '  - ../../components/shared-postgresql'
    if [ "$1" = test ]; then echo '  - ../../components/shared-postgresql/test'; fi
  fi
}

assert_overlay() { # overlay, environment, namespace, port, storage, servers
  local overlay="$1"
  shift
  kubectl kustomize "$overlay" >"$temporary/rendered.yaml"
  ruby -ryaml - "$temporary/rendered.yaml" "$overlay/kustomization.yaml" "$@" <<'RUBY'
RENDERED, KUSTOMIZATION, ENVIRONMENT, NAMESPACE, PORT, STORAGE, SERVERS = ARGV
OWN_SERVER = %w[own both].include?(SERVERS)
USES_SHARED = %w[both shared].include?(SERVERS)
raise "unknown servers: #{SERVERS}" unless OWN_SERVER || USES_SHARED

IMAGE = 'ghcr.io/hannosirkel/arcane'
# A shape and not a value, so that a promotion never breaks this contract.
DIGEST = /\Asha256:[0-9a-f]{64}\z/
POSTGRESQL = %r{\Apostgres:19\.\d+-bookworm@sha256:[0-9a-f]{64}\z}
# Documentation ranges (RFC 5737) and reserved names (RFC 2606) only.
DOCUMENTATION_RANGE = %r{\A(192\.0\.2|198\.51\.100|203\.0\.113)\.0/24\z}
RESERVED_URL = %r{\Ahttps://([a-z0-9-]+\.)*example\.(com|org|net)\z}
RESERVED_EMAIL = /\A[a-z]+@example\.(com|org|net)\z/
NON_PUBLIC_RANGES = %w[
  0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
  192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24
  203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
].freeze
HARDENED = {
  'allowPrivilegeEscalation' => false, 'capabilities' => { 'drop' => ['ALL'] },
  'readOnlyRootFilesystem' => true
}.freeze
# The database, and the start of both role names.
NAME = USES_SHARED ? { 'live' => 'arcane', 'test' => 'arcane_test' }.fetch(ENVIRONMENT) : 'arcane'
HOST = USES_SHARED ? 'postgresql.postgresql.svc' : 'arcane-postgresql'
DATABASE = "#{HOST}:5432/#{NAME}?connect_timeout=10"
# The defaults of the application are the names on its own server.
ROLES = USES_SHARED ? { 'ARCANE_OWNER_ROLE' => "#{NAME}_owner", 'ARCANE_SERVICE_ROLE' => "#{NAME}_service" } : {}
DOCUMENTS = YAML.load_stream(File.read(RENDERED)).compact

INIT_SCRIPT = <<~'SCRIPT'
  #!/bin/sh
  set -eu

  psql --set=ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres <<'EOSQL'
  \getenv owner_password ARCANE_OWNER_PASSWORD
  \getenv service_password ARCANE_SERVICE_PASSWORD
  CREATE ROLE arcane_owner LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS PASSWORD :'owner_password';
  CREATE ROLE arcane_service LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOBYPASSRLS PASSWORD :'service_password';
  CREATE DATABASE arcane OWNER arcane_owner;
  REVOKE ALL ON DATABASE arcane FROM PUBLIC;
  GRANT CONNECT ON DATABASE arcane TO arcane_service;
  EOSQL
SCRIPT

def check(actual, expected, message)
  return if expected.is_a?(Regexp) ? expected.match?(actual.to_s) : actual == expected

  raise "#{ENVIRONMENT}: #{message}: #{actual.inspect}, not #{expected.inspect}"
end

def spec(kind, name)
  matches = DOCUMENTS.select { |item| item['kind'] == kind && item.dig('metadata', 'name') == name }
  check(matches.length, 1, "number of #{kind}/#{name}")
  matches.first.fetch('spec')
end

def component(*names)
  return { 'matchLabels' => { 'app.kubernetes.io/component' => names.first } } if names.one?

  { 'matchExpressions' => [{ 'key' => 'app.kubernetes.io/component', 'operator' => 'In', 'values' => names }] }
end

def tcp(port)
  { 'port' => port, 'protocol' => 'TCP' }
end

# Splits a container's settings into literal values and Secret references.
def settings(container)
  check(container.key?('envFrom'), false, 'envFrom')
  secret, literal = container.fetch('env').partition { |entry| entry.key?('valueFrom') }
  references = secret.to_h do |entry|
    reference = entry.fetch('valueFrom').fetch('secretKeyRef')
    [entry['name'], "#{reference['name']}/#{reference['key']}"]
  end
  [literal.to_h { |entry| [entry['name'], entry['value']] }, references]
end

def assert_pod(pod, user)
  check(pod['automountServiceAccountToken'], false, 'service account token')
  check(pod.keys & %w[hostNetwork hostPID hostIPC hostAliases serviceAccountName], [], 'forbidden pod settings')
  context = pod.fetch('securityContext').reject { |key, _| key == 'fsGroupChangePolicy' }
  check(context, { 'runAsNonRoot' => true, 'runAsUser' => user, 'runAsGroup' => user, 'fsGroup' => user,
                   'seccompProfile' => { 'type' => 'RuntimeDefault' } }, 'pod security context')
  (pod.fetch('initContainers', []) + pod.fetch('containers')).each do |container|
    check(container['securityContext'], HARDENED, "security context of #{container['name']}")
    check(container.fetch('resources').transform_values(&:keys),
          { 'limits' => %w[cpu memory], 'requests' => %w[cpu memory] }, "resources of #{container['name']}")
  end
end

# A Secret, a Namespace, an Ingress or an ExternalSecret shows up here.
def assert_inventory
  kinds = DOCUMENTS.map { |item| "#{item['kind']}/#{item.dig('metadata', 'name')}" }
  expected = %w[
    Deployment/arcane NetworkPolicy/allow-app-ingress
    NetworkPolicy/allow-database-egress NetworkPolicy/allow-https-egress NetworkPolicy/allow-postgresql-ingress
    NetworkPolicy/default-deny PersistentVolumeClaim/arcane-postgresql-19 Service/arcane
  ]
  own = %w[ConfigMap/arcane-postgresql-init Service/arcane-postgresql StatefulSet/arcane-postgresql]
  expected += own if OWN_SERVER
  expected << 'NetworkPolicy/allow-shared-postgresql-egress' if USES_SHARED
  check(kinds.sort, expected.sort, 'resources')
  check(DOCUMENTS.map { |item| item.dig('metadata', 'namespace') }.uniq, [NAMESPACE], 'namespaces')
end

def assert_application
  deployment = spec('Deployment', 'arcane')
  check(deployment['replicas'], 1, 'replicas')
  check(deployment['strategy'], { 'type' => 'Recreate' }, 'strategy')
  check(deployment.dig('template', 'metadata', 'labels', 'app.kubernetes.io/component'), 'app', 'component label')
  pod = deployment.dig('template', 'spec')
  assert_pod(pod, 10_001)
  check(pod['imagePullSecrets'], [{ 'name' => 'arcane-registry' }], 'pull secret')
  check(pod.fetch('initContainers').map { |item| item['name'] }, ['migrate'], 'init containers')
  check(pod.fetch('containers').map { |item| item['name'] }, ['app'], 'containers')
  migrate = pod['initContainers'].first
  app = pod['containers'].first
  check(app['image'].delete_prefix("#{IMAGE}@"), DIGEST, 'image')
  check(migrate['image'], app['image'], 'image of the migration')
  assert_migration(migrate)
  assert_service_container(app)
  check(pod['volumes'], [{ 'name' => 'tmp', 'emptyDir' => { 'sizeLimit' => '256Mi' } }], 'volumes')
end

# The owner's password reaches the migration only, and never the service.
def assert_migration(container)
  check(container['command'], %w[python3 -m alembic upgrade head], 'migration command')
  check(settings(container), [
          { 'ARCANE_OWNER_DATABASE_URL' => "postgresql+psycopg://#{NAME}_owner@#{DATABASE}", **ROLES },
          { 'PGPASSWORD' => 'arcane-database-admin/ARCANE_OWNER_PASSWORD' },
        ], 'migration settings')
end

def assert_service_container(container)
  check(container.keys & %w[command args], [], 'command of the image')
  check(container['ports'], [{ 'name' => 'http', 'containerPort' => 8000, 'protocol' => 'TCP' }], 'container port')
  %w[startupProbe readinessProbe livenessProbe].each do |probe|
    check(container.dig(probe, 'httpGet'), { 'path' => '/books/healthz', 'port' => 'http' }, probe)
  end
  literal, secret = settings(container)
  check(secret, { 'PGPASSWORD' => 'arcane-runtime-credentials/ARCANE_SERVICE_PASSWORD' }, 'service secrets')
  check(literal.delete('ARCANE_ORIGIN'), RESERVED_URL, 'origin placeholder')
  check(literal.delete('ARCANE_ACCESS_ISSUER'), RESERVED_URL, 'issuer placeholder')
  check(literal.delete('ARCANE_ADMIN_EMAILS'), RESERVED_EMAIL, 'admin placeholder')
  # ARCANE_IDENTITY=dev would switch the identity check off, so its absence counts.
  check(literal, { 'ARCANE_DATABASE_URL' => "postgresql+psycopg://#{NAME}_service@#{DATABASE}", **ROLES,
                   'ARCANE_ENVIRONMENT' => ENVIRONMENT, 'ARCANE_ACCESS_AUDIENCE' => 'unset' }, 'settings')
end

def assert_postgresql
  set = spec('StatefulSet', 'arcane-postgresql')
  check(set['replicas'], 1, 'PostgreSQL replicas')
  check(set.dig('template', 'metadata', 'labels', 'app.kubernetes.io/component'), 'postgresql', 'component label')
  pod = set.dig('template', 'spec')
  assert_pod(pod, 999)
  check(pod.fetch('containers').length, 1, 'PostgreSQL containers')
  container = pod['containers'].first
  selector = spec('Service', 'arcane-postgresql')['selector']
  check(set.dig('template', 'metadata', 'labels').slice(*selector.keys), selector, 'labels that the Service selects')
  check(container['ports'], [{ 'name' => 'postgresql', 'containerPort' => 5432, 'protocol' => 'TCP' }],
        'PostgreSQL port')
  check(container['image'], POSTGRESQL, 'PostgreSQL image')
  check(settings(container), [
          { 'POSTGRES_USER' => 'postgres', 'POSTGRES_DB' => 'postgres', 'PGDATA' => '/var/lib/postgresql/19/docker' },
          { 'POSTGRES_PASSWORD' => 'arcane-database-admin/POSTGRES_SUPERUSER_PASSWORD',
            'ARCANE_OWNER_PASSWORD' => 'arcane-database-admin/ARCANE_OWNER_PASSWORD',
            'ARCANE_SERVICE_PASSWORD' => 'arcane-runtime-credentials/ARCANE_SERVICE_PASSWORD' },
        ], 'PostgreSQL settings')
  %w[startupProbe readinessProbe livenessProbe].each do |probe|
    check(container.dig(probe, 'exec', 'command'),
          %w[pg_isready --host=127.0.0.1 --username=postgres --dbname=postgres], probe)
  end
  volumes = pod['volumes'].to_h { |item| [item['name'], item] }
  check(volumes.dig('data', 'persistentVolumeClaim'), { 'claimName' => 'arcane-postgresql-19' }, 'data volume')
  check(volumes.dig('init', 'configMap'), { 'name' => 'arcane-postgresql-init', 'defaultMode' => 0o550 }, 'init volume')
  mounts = container['volumeMounts'].to_h { |item| [item['name'], item['mountPath']] }
  check(mounts.values_at('data', 'init'), %w[/var/lib/postgresql /docker-entrypoint-initdb.d], 'mounts')
  check(spec('Service', 'arcane-postgresql'), {
          'type' => 'ClusterIP', 'selector' => { 'app.kubernetes.io/name' => 'arcane-postgresql' },
          'ports' => [{ 'name' => 'postgresql', 'port' => 5432, 'protocol' => 'TCP', 'targetPort' => 'postgresql' }]
        }, 'PostgreSQL service')
  # Word for word: row security is worth nothing if the service can act as the
  # owner, and there are too many ways to write that.
  config = DOCUMENTS.find { |item| item['kind'] == 'ConfigMap' }
  check(config['data'], { '10-arcane-roles.sh' => INIT_SCRIPT }, 'init script')
end

# The application starts after its database, its roles and the policies.
def assert_order
  late = DOCUMENTS.group_by { |item| item.dig('metadata', 'annotations', 'argocd.argoproj.io/sync-wave') }
  check(late.keys.sort, %w[-20 0], 'sync waves')
  check(late['0'].map { |item| "#{item['kind']}/#{item.dig('metadata', 'name')}" }.sort,
        %w[Deployment/arcane Service/arcane], 'resources of the last wave')
end

# Also without its server: the claim holds the books of before the move.
def assert_claim
  claim = DOCUMENTS.find { |item| item['kind'] == 'PersistentVolumeClaim' }
  check(claim.dig('metadata', 'annotations', 'argocd.argoproj.io/sync-options'), 'Prune=false', 'claim protection')
  check(claim.dig('spec', 'resources', 'requests', 'storage'), STORAGE, 'claim size')
end

def assert_service
  check(spec('Service', 'arcane'), {
          'type' => 'ClusterIP', 'externalIPs' => ['192.0.2.10'],
          'selector' => { 'app.kubernetes.io/name' => 'arcane' },
          'ports' => [{ 'name' => 'http', 'port' => Integer(PORT), 'protocol' => 'TCP', 'targetPort' => 'http' }]
        }, 'service')
end

def assert_ingress
  check(spec('NetworkPolicy', 'default-deny'), { 'podSelector' => {}, 'policyTypes' => %w[Ingress Egress] },
        'default deny')
  ingress = spec('NetworkPolicy', 'allow-app-ingress')
  # Orange replaces `/spec/ingress/0/from`; index 0 must stay the ipBlock rule.
  source = ingress.dig('ingress', 0, 'from', 0, 'ipBlock', 'cidr')
  check(source, DOCUMENTATION_RANGE, 'ingress placeholder')
  check(ingress, { 'podSelector' => component('app'), 'policyTypes' => ['Ingress'],
                   'ingress' => [{ 'from' => [{ 'ipBlock' => { 'cidr' => source } }], 'ports' => [tcp(8000)] }] },
        'application ingress')
  check(spec('NetworkPolicy', 'allow-postgresql-ingress'), {
          'podSelector' => component('postgresql'), 'policyTypes' => ['Ingress'],
          'ingress' => [{ 'from' => %w[app backup recovery].map { |name| { 'podSelector' => component(name) } },
                          'ports' => [tcp(5432)] }]
        }, 'PostgreSQL ingress')
end

def assert_egress
  dns = { 'namespaceSelector' => { 'matchLabels' => { 'kubernetes.io/metadata.name' => 'kube-system' } },
          'podSelector' => { 'matchLabels' => { 'k8s-app' => 'kube-dns' } } }
  check(spec('NetworkPolicy', 'allow-database-egress'), {
          'podSelector' => component(*(USES_SHARED ? [] : ['app']), 'backup', 'recovery'), 'policyTypes' => ['Egress'],
          'egress' => [
            { 'to' => [{ 'podSelector' => component('postgresql') }], 'ports' => [tcp(5432)] },
            { 'to' => [dns], 'ports' => [{ 'port' => 53, 'protocol' => 'UDP' }, tcp(53)] },
          ]
        }, 'database egress')
  if USES_SHARED
    server = { 'namespaceSelector' => { 'matchLabels' => { 'kubernetes.io/metadata.name' => 'postgresql' } },
               'podSelector' => { 'matchLabels' => { 'app.kubernetes.io/name' => 'postgresql',
                                                     'app.kubernetes.io/component' => 'postgresql' } } }
    check(spec('NetworkPolicy', 'allow-shared-postgresql-egress'), {
            'podSelector' => component('app'), 'policyTypes' => ['Egress'],
            'egress' => [
              { 'to' => [server], 'ports' => [tcp(5432)] },
              { 'to' => [dns], 'ports' => [{ 'port' => 53, 'protocol' => 'UDP' }, tcp(53)] },
            ]
          }, 'egress to the shared server')
  end
  https = spec('NetworkPolicy', 'allow-https-egress')
  excluded = https.dig('egress', 0, 'to', 0, 'ipBlock', 'except').to_a
  check(excluded.sort, NON_PUBLIC_RANGES.sort, 'excluded ranges')
  check(https, { 'podSelector' => component('app', 'backup'), 'policyTypes' => ['Egress'],
                 'egress' => [{ 'to' => [{ 'ipBlock' => { 'cidr' => '0.0.0.0/0', 'except' => excluded } }],
                                'ports' => [tcp(443)] }] }, 'HTTPS egress')
end

# The promotion refuses a second image entry and a second `digest:` line.
def assert_promotion
  text = File.read(KUSTOMIZATION)
  images = YAML.safe_load(text).fetch('images')
  check(images.map(&:keys), [%w[name newName digest]], 'image entry')
  check([images.first['name'], images.first['newName']], [IMAGE, IMAGE], 'image name')
  check(images.first['digest'], DIGEST, 'digest')
  check(spec('Deployment', 'arcane').dig('template', 'spec', 'containers', 0, 'image'),
        "#{IMAGE}@#{images.first['digest']}", 'image of the overlay')
  check(text.scan(/^\s*digest:/).length, 1, 'number of digest lines')
end

assert_inventory
assert_application
assert_postgresql if OWN_SERVER
assert_claim
assert_order
assert_service
assert_ingress
assert_egress
assert_promotion
puts "arcane #{ENVIRONMENT} manifest contract tests passed, servers: #{SERVERS}"
RUBY
}

# The last column is the state that the overlay has now.
while read -r environment namespace port storage servers; do
  assert_overlay "arcane/overlays/$environment" "$environment" "$namespace" "$port" "$storage" "$servers"
  for state in own both shared; do
    rm -rf -- "$temporary/arcane"
    mkdir "$temporary/arcane"
    cp -R arcane/base arcane/components arcane/overlays "$temporary/arcane/"
    copy="$temporary/arcane/overlays/$environment"
    { sed '/^components:$/,$d' "arcane/overlays/$environment/kustomization.yaml"
      echo components:
      components "$environment" "$state"
      sed '1,/^components:$/d; /^  - \.\.\/\.\.\/components\//d' "arcane/overlays/$environment/kustomization.yaml"
    } >"$copy/kustomization.yaml"
    assert_overlay "$copy" "$environment" "$namespace" "$port" "$storage" "$state"
  done
done <<'ENVIRONMENTS'
live arcane 8151 10Gi shared
test arcane-test 8152 2Gi shared
ENVIRONMENTS
