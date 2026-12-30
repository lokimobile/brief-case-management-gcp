# AI Native Case Management on Google Kubernetes Engine

AI Native Case Management is case management for courts and tribunals. It runs in your own Google Cloud project, on your
Google Kubernetes Engine (GKE) cluster, and keeps its data in your Cloud SQL database and Cloud Storage bucket. One
installation serves many courts.

## What is installed

| Service     | What it does                                            |
| ----------- | ------------------------------------------------------- |
| `web`       | The web application and the one public entry to the API |
| `api`       | The application                                         |
| `worker`    | Background work: notices, queues, scheduled rounds      |
| `collab`    | Live co-authoring of documents, at `collab.<domain>`    |
| `ocr`       | Text recognition of scanned documents                   |
| `gotenberg` | Makes PDF documents                                     |
| `clamav`    | Scans uploaded files for malware                        |
| `publicapi` | The API for other systems, at `connect.<domain>`        |

A `migrate` job prepares the database. Only `web`, `collab` and `publicapi` can be reached from
outside the cluster.

## The environments

A court usually has four installations, one for each environment. Each needs a Google Cloud project, a database, a domain and an
installation of its own; they are all installed from this package.

| Environment type | What it is for                                 | Takes a configuration pack         |
| ---------------- | ---------------------------------------------- | ---------------------------------- |
| `dev`            | The configuration is made here                 | It is changed directly             |
| `test`           | The configuration is tested here               | From dev                           |
| `pre-prod`       | A full copy of production, for the last checks | Only with the sign-off of test     |
| `prod`           | The court works here                           | Only with the sign-off of pre-prod |

The type is chosen once, in the installation form. Every type but prod has a **sign-off key**: `setup.sh` makes it and prints
its public half, which you give to the next environment as **Sign-off key of the environment before this one**. If you skip test, dev can sign
off for pre-prod: an administrator turns that on in the console, under **Environment**.

## Before you install

Google bills you per user and month. From the 28th of each month the application counts everybody who can sign in, each person once, and
reports that number, and nothing else about them, to Google. That is your courts' staff, and every lawyer and member of the public with an
account for the portal, also when they did not use it that month. Only an environment of the type `prod` reports: dev, test and pre-prod
are free.

You need a Google Cloud project with billing, the Owner role in it, a domain whose DNS you manage, and these four things ready:

1. **A certificate** for `<domain>` and `*.<domain>`, as two PEM files: the full chain and the key. Every court has a name of its own under
   the domain, so it must be a wildcard certificate, which Google's managed certificates for GKE are not.
2. **Sign-in.** Two OpenID Connect clients, one for staff and one for the public, at the provider you choose. Register these addresses:
   - staff: `https://admin.<domain>/installation/auth/callback`, and `https://<court>.<domain>/api/auth/internal/callback` for every court;
   - public: `https://<court>.<domain>/api/auth/external/callback` for every court.
3. **Email.** An SMTP server that offers STARTTLS on port 587, its user name and its password.
4. **An AI provider.** One of these: a Claude model that you enable for the project in Vertex AI Model Garden; an API key from Anthropic;
   or an OpenAI model that you deployed in Azure, with its address and key. You can also install without AI.

Text messages need nothing here: each court connects its own provider in the application.

Then run [`setup.sh`](../setup.sh) in Cloud Shell. It makes everything else in your project, asks for the email server's user name and
password, and writes the answers for the form to `acm-values.yaml`:

```sh
PROJECT=<your project> DOMAIN=cms.example.org ENVIRONMENT_TYPE=dev REGION=us-central1 \
  CERT_FILE=fullchain.pem KEY_FILE=key.pem ./setup.sh
```

It takes about 15 minutes, makes only what is missing, and can be run again. `acm-values.yaml` holds passwords: keep it in your vault.
What it makes:

| What                 | Detail                                                                                                      |
| -------------------- | ----------------------------------------------------------------------------------------------------------- |
| Cluster              | GKE with Workload Identity Federation and Dataplane V2, three `e2-standard-4` nodes (one in each zone)      |
| Database             | Cloud SQL for PostgreSQL 17 on a private address, with backups and point-in-time recovery                   |
| Documents bucket     | Cloud Storage: no public access, versioned, and uploads allowed from the pages of your domain               |
| Keys and secrets     | A Cloud KMS key ring for court seals; Secret Manager secrets for links, stored credentials, email, sign-off |
| Identity of the pods | The Google service account `acm-runtime` with only the roles the application uses, and no key file          |
| Address              | A fixed public address `acm-ip`, and an SSL policy `acm-tls12` that refuses TLS older than 1.2              |

Last, point `<domain>` and `*.<domain>` at the address it prints, in your DNS.

## Install

In Google Cloud Marketplace, choose **Configure**, pick the cluster, the namespace `acm` and the service account
`acm-runtime`, fill in the form with the values of `acm-values.yaml` and choose **Deploy**. The installation is ready when every
component is, which takes a few minutes: ClamAV loads its signatures first.

```sh
export NAMESPACE=acm
kubectl get application,deployment,job --namespace "$NAMESPACE"
kubectl get ingress --namespace "$NAMESPACE"
```

The load balancer takes up to 15 minutes more. Then `https://<domain>/health` and `https://<domain>/api/health` answer `ok`. A service
that does not start says why in one line: `kubectl logs deployment/<name>-api --namespace "$NAMESPACE"`.

## Set up the first court

1. The first administrator opens `https://admin.<domain>` and signs in with their staff account. They are refused, but the application now
   knows their account.
2. Give them access. `NAME` is the application's name. The first command lists who signed in, each with its issuer and subject; copy those
   two into the second:

   ```sh
   export NAME=<application name> NAMESPACE=acm
   admin() { # runs the application's own administration command as the owner of the database
     local pod="$NAME-admin-$RANDOM" image args
     image=$(kubectl get deployment "$NAME-api" --namespace "$NAMESPACE" \
       --output jsonpath='{.spec.template.spec.containers[0].image}')
     args=$(printf '"%s",' installation-admin "$@")
     kubectl create --namespace "$NAMESPACE" --filename - >/dev/null <<EOF
   {"apiVersion": "v1", "kind": "Pod",
    "metadata": {"name": "$pod", "labels": {"app.kubernetes.io/name": "$NAME", "app.kubernetes.io/component": "admin"}},
    "spec": {"restartPolicy": "Never", "automountServiceAccountToken": false, "containers": [{"name": "admin",
      "image": "$image", "args": [${args%,}], "envFrom": [{"secretRef": {"name": "$NAME-secrets"}}]}]}}
   EOF
     kubectl wait --namespace "$NAMESPACE" "pod/$pod" --timeout 90s \
       --for jsonpath='{.status.containerStatuses[0].state.terminated.reason}' >/dev/null
     kubectl logs --namespace "$NAMESPACE" "$pod"
   }
   admin list
   admin grant --issuer "<issuer>" --subject "<subject>"
   ```

   Each command leaves a finished pod, named `<name>-admin-…`, which can be removed.

3. They sign in again and use **Set up a court**.
4. Under **Environment** they choose what this environment may do. dev and test start by sending no email to anybody, and pre-prod sends it to
   one inbox, once you enter that inbox there. No restart is needed.

## Load your licence

Every part of the product works for 30 days after the installation. To go on after that, it needs a licence file from E Lex Ratio:

1. In the console, open **Licence** and copy the installation's address.
2. Send it, with your organization's name, to `renewals@courtcasemanagement.com`.
3. Load the file you receive on the same page. It works at once and needs no connection to us.

Each environment needs a licence. Without one, nothing new can be started once the 30 days are over. Records stay readable and work that is
open can be finished.

## Court seals

To seal documents, a court needs a key and a certificate of its own. Make the key `court-seal-<tenant id>` in the key ring, for asymmetric
signing with RSA 2048 PKCS#1 v1.5 and SHA-256 or larger, have a certificate issued for it, and store that as the secret
`court-seal-<tenant id>-certificate` (PEM). The tenant ID is on the court's page in the console.

## Back up and restore

Everything is in Cloud SQL and Cloud Storage. `setup.sh` turned on Cloud SQL's backups with point-in-time recovery, and
object versioning on the bucket. Keep the values of the secret `<name>-secrets` in your vault. To restore, restore the
database and the bucket to the same moment, then restart the deployments.

## Update

Back up first. Installations are not updated by themselves. The user guide of each release says how to move to it;
database changes only go forward.

## Scale

`web` and `api` can run more replicas: `kubectl scale deployment <name>-api --replicas 4 --namespace "$NAMESPACE"`. Keep
one replica of `worker` and `collab`.

## Remove

Remove the application from the Applications page of the Google Cloud console. That removes its workloads, settings and
secret. Your database, bucket, keys and secrets in Secret Manager stay until you remove them yourself.
