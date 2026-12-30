#!/usr/bin/env bash
# Prepares a Google Cloud project for one installation of AI Native Case Management (USER-GUIDE.md, "Before you
# install"): the cluster, the database, the bucket, the keys and secrets, the pods' identity, the address. It makes only
# what is missing, so it can be run again after a failure. It deletes nothing and installs nothing.
#
#   PROJECT=my-project DOMAIN=cms.example.org ENVIRONMENT_TYPE=dev deploy/marketplace/setup.sh
#
# Run it in Cloud Shell, as an owner of the project. Give each environment a project of its own: the secrets and the
# message topics have fixed names. It writes what the installation form asks for to acm-values.yaml, which holds
# passwords: keep it out of Git, and put it in your vault.
set -euo pipefail

: "${PROJECT:?the Google Cloud project ID}" "${DOMAIN:?the domain of the installation, for example cms.example.org}"
: "${ENVIRONMENT_TYPE:?dev, test, pre-prod or prod}"
REGION=${REGION:-us-central1}
CLUSTER=${CLUSTER:-acm}
# A region gives a node in each of three zones; a zone (us-central1-a) gives one zone, for a cheaper trial.
CLUSTER_LOCATION=${CLUSTER_LOCATION:-$REGION}
NODES=${NODES:-1}
NETWORK=${NETWORK:-default}
NAMESPACE=${NAMESPACE:-acm}
BUCKET=${BUCKET:-$PROJECT-acm-documents}
SQL_INSTANCE=${SQL_INSTANCE:-acm}
SQL_TIER=${SQL_TIER:-db-custom-2-7680}
KEY_RING=${KEY_RING:-acm-seal}
VALUES=${VALUES:-acm-values.yaml}
RUNTIME="acm-runtime@$PROJECT.iam.gserviceaccount.com"
NODE_ACCOUNT="acm-nodes@$PROJECT.iam.gserviceaccount.com"

case $ENVIRONMENT_TYPE in dev | test) SQL_AVAILABILITY=${SQL_AVAILABILITY:-zonal} ;;
pre-prod | prod) SQL_AVAILABILITY=${SQL_AVAILABILITY:-regional} ;;
*) echo "ENVIRONMENT_TYPE must be dev, test, pre-prod or prod" >&2 && exit 2 ;; esac
for tool in gcloud kubectl openssl; do
  command -v "$tool" >/dev/null || { echo "$tool is not installed" >&2 && exit 2; }
done

step() { printf '\n== %s\n' "$*"; }
g() { gcloud --project "$PROJECT" --quiet "$@"; }
# unless <a command that finds it> -- <a command that makes it>
unless() {
  local find=()
  while [ "$1" != -- ]; do find+=("$1") && shift; done
  shift
  if "${find[@]}" >/dev/null 2>&1; then echo "already there: ${find[*]:1}"; else "$@"; fi
}
# A new service account takes a few seconds to be known everywhere.
retry() {
  local n
  for n in 1 2 3 4 5 6; do "$@" >/dev/null && return 0 || sleep $((n * 3)); done
  echo "failed: $*" >&2
  return 1
}
random() { openssl rand -base64 32 | tr -d '\n'; }
password() { openssl rand -hex 32 | tr -d '\n'; }
has_secret() { g secrets versions describe latest --secret "$1" >/dev/null 2>&1; }
# secret <name>: stores standard input as the secret's value.
secret() {
  g secrets describe "$1" >/dev/null 2>&1 || g secrets create "$1" --replication-policy automatic
  g secrets versions add "$1" --data-file=- >/dev/null
  echo "stored the secret $1"
}

step "Google Cloud APIs"
g services enable compute.googleapis.com container.googleapis.com sqladmin.googleapis.com \
  servicenetworking.googleapis.com storage.googleapis.com pubsub.googleapis.com secretmanager.googleapis.com \
  cloudkms.googleapis.com aiplatform.googleapis.com iamcredentials.googleapis.com artifactregistry.googleapis.com

step "Service accounts"
unless g iam service-accounts describe "$RUNTIME" -- g iam service-accounts create acm-runtime --display-name "AI Native Case Management"
unless g iam service-accounts describe "$NODE_ACCOUNT" -- g iam service-accounts create acm-nodes --display-name "GKE nodes of AI Native Case Management"
for role in roles/container.defaultNodeServiceAccount roles/artifactregistry.reader; do
  retry g projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:$NODE_ACCOUNT" --role "$role" --condition None
done
for role in roles/pubsub.editor roles/secretmanager.secretAccessor roles/aiplatform.user; do
  retry g projects add-iam-policy-binding "$PROJECT" --member "serviceAccount:$RUNTIME" --role "$role" --condition None
done
# It signs the links of browser uploads as itself.
retry g iam service-accounts add-iam-policy-binding "$RUNTIME" --member "serviceAccount:$RUNTIME" \
  --role roles/iam.serviceAccountTokenCreator

step "Database network"
unless g compute addresses describe "google-managed-services-$NETWORK" --global -- \
  g compute addresses create "google-managed-services-$NETWORK" --global --purpose VPC_PEERING --prefix-length 16 --network "$NETWORK"
if ! g services vpc-peerings list --network "$NETWORK" --format 'value(peering)' | grep -q servicenetworking; then
  g services vpc-peerings connect --service servicenetworking.googleapis.com \
    --ranges "google-managed-services-$NETWORK" --network "$NETWORK"
fi

step "Cluster and database (up to 15 minutes, made at the same time)"
unless g container clusters describe "$CLUSTER" --location "$CLUSTER_LOCATION" -- \
  g container clusters create "$CLUSTER" --location "$CLUSTER_LOCATION" --network "$NETWORK" --num-nodes "$NODES" \
  --machine-type e2-standard-4 --service-account "$NODE_ACCOUNT" --workload-pool "$PROJECT.svc.id.goog" \
  --enable-dataplane-v2 --enable-ip-alias --release-channel regular --async
unless g sql instances describe "$SQL_INSTANCE" -- \
  g sql instances create "$SQL_INSTANCE" --database-version POSTGRES_17 --edition enterprise --tier "$SQL_TIER" \
  --region "$REGION" --network "projects/$PROJECT/global/networks/$NETWORK" --no-assign-ip --ssl-mode ENCRYPTED_ONLY \
  --availability-type "$SQL_AVAILABILITY" --storage-auto-increase --backup-start-time 03:00 --enable-point-in-time-recovery
status=
for _ in $(seq 90); do
  status=$(g container clusters describe "$CLUSTER" --location "$CLUSTER_LOCATION" --format 'value(status)')
  case $status in RUNNING | ERROR | DEGRADED) break ;; esac
  sleep 10
done
[ "$status" = RUNNING ] || { echo "the cluster is $status, not RUNNING: look at it in the console, then run this again" >&2 && exit 1; }
unless g sql databases describe acm --instance "$SQL_INSTANCE" -- g sql databases create acm --instance "$SQL_INSTANCE"
SQL_HOST=$(g sql instances describe "$SQL_INSTANCE" --format 'value(ipAddresses[0].ipAddress)')

step "Documents bucket"
unless g storage buckets describe "gs://$BUCKET" -- g storage buckets create "gs://$BUCKET" --location "$REGION" \
  --uniform-bucket-level-access --public-access-prevention
# The browser sends large files straight to the bucket, by signed links.
cors=$(mktemp)
trap 'rm -f "$cors"' EXIT
printf '[{"origin":["https://%s","https://*.%s"],"method":["PUT"],"responseHeader":["Content-Type","ETag"],"maxAgeSeconds":3600}]\n' \
  "$DOMAIN" "$DOMAIN" >"$cors"
g storage buckets update "gs://$BUCKET" --cors-file "$cors" --versioning
retry g storage buckets add-iam-policy-binding "gs://$BUCKET" --member "serviceAccount:$RUNTIME" --role roles/storage.objectAdmin

step "Court seal key ring"
unless g kms keyrings describe "$KEY_RING" --location "$REGION" -- g kms keyrings create "$KEY_RING" --location "$REGION"
for role in roles/cloudkms.signerVerifier roles/cloudkms.viewer; do
  retry g kms keyrings add-iam-policy-binding "$KEY_RING" --location "$REGION" --member "serviceAccount:$RUNTIME" --role "$role"
done

step "Secrets"
for name in download-link-signing-key tenant-secrets-key; do
  if has_secret "$name"; then echo "already there: $name"; else random | secret "$name"; fi
done
for name in smtp-user smtp-password; do
  if has_secret "$name"; then
    echo "already there: $name"
  elif [ -t 0 ]; then
    read -rsp "The email server's $name (not shown): " value && echo
    printf '%s' "$value" | secret "$name"
    unset value
  else
    echo "MISSING: the secret $name. The application does not start without it."
  fi
done
# This environment signs the configuration packs that passed here; the next one checks them with the public key.
SIGN_OFF_PUBLIC_KEY=
case $ENVIRONMENT_TYPE in dev | test | pre-prod)
  has_secret pack-signoff-signing-key || openssl genpkey -algorithm ed25519 | secret pack-signoff-signing-key
  SIGN_OFF_PUBLIC_KEY=$(g secrets versions access latest --secret pack-signoff-signing-key |
    openssl pkey -pubout -outform DER | openssl base64 -A)
  ;;
esac

step "Public address"
unless g compute addresses describe acm-ip --global -- g compute addresses create acm-ip --global
ADDRESS=$(g compute addresses describe acm-ip --global --format 'value(address)')
unless g compute ssl-policies describe acm-tls12 --global -- \
  g compute ssl-policies create acm-tls12 --global --profile MODERN --min-tls-version 1.2

step "Namespace, identity of the pods and certificate"
g container clusters get-credentials "$CLUSTER" --location "$CLUSTER_LOCATION"
unless kubectl get namespace "$NAMESPACE" -- kubectl create namespace "$NAMESPACE"
unless kubectl get serviceaccount acm-runtime --namespace "$NAMESPACE" -- kubectl create serviceaccount acm-runtime --namespace "$NAMESPACE"
kubectl annotate serviceaccount acm-runtime --namespace "$NAMESPACE" --overwrite "iam.gke.io/gcp-service-account=$RUNTIME"
retry g iam service-accounts add-iam-policy-binding "$RUNTIME" --role roles/iam.workloadIdentityUser \
  --member "serviceAccount:$PROJECT.svc.id.goog[$NAMESPACE/acm-runtime]"
if [ -n "${CERT_FILE:-}" ] && [ -n "${KEY_FILE:-}" ]; then
  kubectl create secret tls acm-tls --namespace "$NAMESPACE" --cert "$CERT_FILE" --key "$KEY_FILE" --dry-run=client --output yaml |
    kubectl apply --filename -
elif ! kubectl get secret acm-tls --namespace "$NAMESPACE" >/dev/null 2>&1; then
  echo "MISSING: the certificate. Run this again with CERT_FILE and KEY_FILE set, for $DOMAIN and *.$DOMAIN."
fi

step "The values of the form"
if [ -e "$VALUES" ]; then
  echo "$VALUES is there already: it is left as it is, and so is the database password in it."
else
  OWNER_PASSWORD=$(password)
  g sql users set-password postgres --instance "$SQL_INSTANCE" --password "$OWNER_PASSWORD"
  (
    umask 077
    cat >"$VALUES" <<EOF
# The answers to the installation form. Fill in the empty ones. Holds passwords: keep it in your vault, not in Git.
serviceAccountName: acm-runtime
domain: $DOMAIN
environmentType: $ENVIRONMENT_TYPE
ingress:
  tlsSecretName: acm-tls
  staticIpName: acm-ip
  sslPolicyName: acm-tls12
database:
  host: $SQL_HOST
  port: 5432
  name: acm
  ownerUser: postgres
  ownerPassword: $OWNER_PASSWORD
gcp:
  projectId: $PROJECT
  bucket: $BUCKET
  sealKeyRing: projects/$PROJECT/locations/$REGION/keyRings/$KEY_RING
  vertexRegion: us
ai:
  provider: gcp-vertex # or anthropic, azure-openai or 'off'
  model: claude-sonnet-5-5
  anthropicApiKey: ''
  azureEndpoint: '' # these three for azure-openai, whose model is the name of your deployment
  azureApiVersion: '2024-10-21'
  azureApiKey: ''
  readDocuments: false
signoff:
  trustedKey: '' # pre-prod and prod: the public key of the environment before this one
identity:
  internal:
    issuer: ''
    clientId: ''
    clientSecret: ''
  external:
    issuer: ''
    clientId: ''
    clientSecret: ''
    emailConfirmed: false
smtp:
  host: ''
  from: ''
# Google Cloud Marketplace makes these itself; an installation with Helm takes them from here.
generated:
  appPassword: $(password)
  queuePassword: $(password)
  sessionSecret: $(password)
  collabTicketSecret: $(password)
  collabServiceToken: $(password)
EOF
  )
  echo "wrote $VALUES"
fi

cat <<EOF

Ready. What is left for you:
  - DNS: point $DOMAIN and *.$DOMAIN at $ADDRESS.
  - Claude on Vertex AI: enable the model for the project in Model Garden (it asks you to accept terms).
  - Sign-in and email: fill in the empty values of $VALUES.
EOF
if [ -n "$SIGN_OFF_PUBLIC_KEY" ]; then
  printf '  - The sign-off key to give to the next environment (signoff.trustedKey):\n    %s\n' "$SIGN_OFF_PUBLIC_KEY"
fi
