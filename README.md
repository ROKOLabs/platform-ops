# Roko platform operations

This repository is a generated release artifact. Install from a version tag or
`latest`. The `published` branch tracks the newest release; `main` is not the
release channel. Each release includes matching Terraform, Helm and image versions.

## Contents

- [Deployment setup](#before-you-start)
- [Telemetry](#telemetry)
- [Agent nodes](#agent-nodes)
- [Security gateway](#security-gateway)
- [Live previews](#live-previews)
- [Pulling images through the Chorus registry](#pulling-images-through-the-chorus-registry)
- [Licensing](#licensing)
- [Common variations](#common-variations)
- [AWS inputs](#appendix-a-modulesaws-inputs) and [outputs](#appendix-b-modulesaws-outputs)
- [Azure inputs](#appendix-c-modulesazure-inputs) and [outputs](#appendix-d-modulesazure-outputs)
- [Updates and rollbacks](#day-two-updates-and-rollbacks)

## Deployment

One `terraform apply` produces a working deployment: network, Kubernetes
cluster, Postgres, object storage, container registries, budget, every secret,
and the Helm release that runs the platform. There is no second apply, no
`-target`, and no `helm` command.

Pick the cloud you are deploying to and follow the steps in order. Everything
you can set is in the appendices.

```mermaid
flowchart LR
  browser([Browser]) --> cf[Cloudflare]

  subgraph apply["One terraform apply"]
    direction TB
    lb[Load balancer]

    subgraph cluster["Kubernetes cluster"]
      direction TB
      subgraph service["namespace: service"]
        direction TB
        ingress[Ingress] --> api[roko-api]
        ingress --> web[roko-web]
      end
      subgraph agents["namespace: agents"]
        jobs[agent Jobs]
      end
      eso[External Secrets Operator]
    end

    pg[(Postgres)]
    uploads[(Uploads)]
    checkpoints[(Checkpoints)]
    secrets[Secret store]
    registry[(Container registry)]
  end

  cf --> lb
  lb --> ingress
  api --> pg
  api --> uploads
  api -- launches --> jobs
  jobs --> checkpoints
  secrets --> eso
  eso -- database credential, encryption key, root token --> api
```

Everything inside the box is one module and one state. Cloudflare is the only
piece Terraform does not create: you add one record to it at the end.

## Before you start

| | |
| --- | --- |
| Terraform | 1.11 or newer. |
| AWS | An account, and the `aws` CLI signed in with permission to create VPCs, EKS clusters, RDS instances, S3 buckets, IAM roles and Secrets Manager secrets. |
| Azure | A subscription, and the `az` CLI signed in with Owner, or Contributor plus Role Based Access Control Administrator. A first apply needs these rights at subscription scope because the module creates its resource group and Foundry account. The module grants Foundry User to the API identity and Network Contributor to the AKS identity on the node subnet. AzureRM 4.57 or newer is required. |
| DNS | A hostname for the deployment. Roko owns DNS and runs it in Cloudflare; you will create one record at the end. |

You do not need a certificate, and you do not need to create any secret by
hand. Terraform generates both, including the credential the cluster pulls its
images with once you set `license`, which
[Pulling images through the Chorus registry](#pulling-images-through-the-chorus-registry) covers.

## 1. Create the state backend

One-off, and deliberately outside the deployment: it creates the place the
deployment's state lives, so it cannot live there itself.

**AWS.** Write this in an empty directory and apply it. Its own state stays
local, which is why it is separate.

```hcl
module "tf_backend" {
  source      = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws/tf-backend?ref=1.8.1"
  bucket_name = "acme-prod-tfstate"
}
```

**Azure.** Three CLI commands, no Terraform.

```bash
az group create --name acme-prod-tfstate-rg --location southcentralus
az storage account create --name acmeprodtfstate --resource-group acme-prod-tfstate-rg --sku Standard_LRS
az storage container create --name tfstate --account-name acmeprodtfstate
```

## 2. Copy the deployment root

Copy one file into your own repository. It is a complete root: the `terraform`
block, the provider configuration, the module call, and the outputs Ops needs.
Nothing else has to be written.

| Cloud | Copy |
| --- | --- |
| AWS | [`examples/aws/main.tf`](platform/deploy/tf/examples/aws/main.tf) |
| Azure | [`examples/azure/main.tf`](platform/deploy/tf/examples/azure/main.tf) |

The provider blocks are in that file rather than inside the module on purpose. A
module that carries its own provider configuration is a legacy module in
Terraform's terms: callers may then not use `count`, `for_each` or `depends_on`
on it, and removing it leaves resources nothing can manage. Copying twenty lines
once is the cheaper trade.

Two details in the AWS file matter and should not be edited. The Kubernetes and
Helm providers authenticate with an `exec` block rather than
`data "aws_eks_cluster_auth"`, because a data source is read during plan and on
the first apply there is no cluster to read. And nothing anywhere uses
`kubernetes_manifest`, which fetches the API server's schema at plan time.
Together those are what make a single apply possible, so keep them if you edit
the file.

## 3. Fill in the values

Replace every value marked `CHANGE ME`, including the backend bucket or storage
account you created in step 1.

**AWS** needs `name`, `region`, `ingress_host` and `api_allowed_cidrs`. Add
`admin_principal_arns` for the people who need `kubectl`; the identity running
Terraform is granted cluster admin automatically, so the apply does not depend
on you remembering to list it.

**Azure** needs `subscription_id`, `name`, `ingress_host`, a `foundry` account
and project name, and four globally unique names Azure will not let the module
derive: `storage_account_name`, `acr_name`, `key_vault_name` and
`postgres_server_name`.

**Both** send telemetry to `https://otlp.rokolabs.ai` by default. Set
`telemetry.deployment_name` to the deployment's client name in the Deployments
Portal, and write the ingest key after the first apply.
[Telemetry](#telemetry) has the details.

Everything else has a default. Appendix A and Appendix C list all of it.

## 4. Apply

```bash
terraform init
terraform apply
```

Expect roughly 25 minutes, most of it the cluster and the database. The apply is
ordered by dependencies rather than by a person: the network, then the cluster,
then External Secrets Operator, then the platform. Run it again with no input
changes and the plan is empty.

It either finishes with a deployment that serves traffic or it fails. Helm waits
for every workload to be ready and rolls the release back if any of them is not,
and the apply then waits for the load balancer itself, so a successful apply
leaves nothing half-installed and no output empty.

While it runs, this is what Terraform generates so that nobody has to:

| Secret | Where it goes |
| --- | --- |
| Postgres master credential | Secrets Manager on AWS, or the whole `postgres://` URL into Key Vault on Azure. |
| `SECRET_ENCRYPTION_KEY` | The same store, as `{"SECRET_ENCRYPTION_KEY": "..."}`. Without it, saving a model-provider or code-host credential answers 409. |
| `ROOT_TOKEN` | The same store, as `{"ROOT_TOKEN": "..."}`: 48 random letters and digits, under `<name>/api-root-token` on AWS and `api-root-token` on Azure. It starts a root session at `/app/root`, the way in before the deployment has an Identity Provider. Read it with `terraform output -raw root_token`, which the example roots re-export. |
| Origin certificate | Self-signed for your hostname, ten-year validity. Imported into ACM on AWS; written into the TLS Secret on Azure. |

External Secrets Operator projects the first three into the namespace. The module
takes no secret as an input, so there is nothing to paste in and nothing to
leak.

## 5. Point DNS at it

```bash
terraform output hostname
terraform output ingress_hostname
```

Create one **proxied** record in Cloudflare from the first to the second: a
`CNAME` on AWS, an `A` on Azure, where the address is an IP.

One setting is done once for the whole zone, not per deployment: SSL/TLS mode
**Full**.

That is the whole TLS story. Cloudflare presents the certificate a browser
checks, so the origin's certificate only has to exist, and the module already
made one. Terraform also read Cloudflare's published address ranges during the
apply and restricted the load balancer to them, so the origin cannot be reached
around Cloudflare. That restriction is what makes an unvalidated
Cloudflare-to-origin hop acceptable, so leave it on.

## 6. Verify

```bash
curl -sSf "https://$(terraform output -raw hostname)/api/health"
```

To look inside the cluster:

```bash
# AWS
aws eks update-kubeconfig --name "$(terraform output -raw cluster_name)"
# Azure
az aks get-credentials --resource-group "$(terraform output -raw resource_group_name)" \
  --name "$(terraform output -raw cluster_name)"

kubectl get pods -n service
```

Settings, Models offers six model provider kinds on every deployment: Amazon
Bedrock, Azure OpenAI, Anthropic, OpenAI, OpenRouter and Google Vertex AI. Each
authenticates with a key the project stores, encrypted: an access key for
Bedrock, an API key and endpoint for Azure OpenAI, an API key and optional base
URL for Anthropic, OpenAI and OpenRouter, and a service account JSON key for
Vertex AI. Session pods and the API need outbound HTTPS to the provider's host:
`api.anthropic.com`, `api.openai.com`, `openrouter.ai`, or
`aiplatform.googleapis.com` and `oauth2.googleapis.com` for Vertex AI.

Bedrock and Azure OpenAI can also use the deployment's own cloud identity, with
no stored key. An operator turns this on per kind in Settings, Deployment,
Features: Bedrock cloud identity and Foundry cloud identity. Both start off. An
upgrade turns a switch on when a project already uses that identity. On Azure,
the module passes the Foundry account ID to the API and grants its managed
identity Foundry User, which the Foundry cloud identity uses. The
`foundry_openai_endpoint` output is the endpoint for an Azure OpenAI provider
with an API key.

The Azure module also creates a dedicated `${name}-tickets` managed identity
and passes its client ID to the API through Helm. Give an Azure DevOps
organization administrator these outputs:

```bash
terraform output tickets_identity_client_id
terraform output tickets_identity_principal_id
```

The administrator adds that identity to the Azure DevOps organization and
grants its project, work-item and wiki permissions. Azure DevOps returns no
secret. The API uses the client ID that Terraform already put in its Helm
values. A project's Azure DevOps connection can use this identity only while an
operator turns on Azure DevOps cloud identity in Settings, Deployment, Features.
It starts off, and an upgrade turns it on when a connection already uses the
identity. The identity publishes work items and wiki pages. Repositories still
need a personal access token.

## Telemetry

Both modules install an OpenTelemetry Collector in the `telemetry` namespace by
default. It sends to `https://otlp.rokolabs.ai`, a Cloudflare worker that
forwards OTLP/HTTP to New Relic. The worker accepts `http/protobuf` only.

```mermaid
flowchart LR
    api[roko-api] -- OTLP http :4318 --> gw
    ds[otel-node DaemonSet<br/>kubeletstats] -- OTLP grpc :4317 --> gw
    db[(RDS or Azure PG)] -- postgresql receiver --> gw
    host[CloudWatch via YACE sidecar<br/>or azuremonitor receiver] --> gw
    store[(telemetry-headers<br/>Secrets Manager or Key Vault)] -- ESO --> sec[otel-headers Secret]
    sec -- OTLP_HEADER_i --> gw
    gw[otel-gateway Deployment<br/>k8s_cluster] -- OTLP + headers --> ep[otlp.rokolabs.ai]
```

| Signal | Source | Interval |
| --- | --- | --- |
| API and web traces, metrics and logs | The API, the web app and agent pods export OTLP to `otel-gateway`. The module sets `api.otel.endpoint` and `web.otel.endpoint`; agent pods inherit the API's. | As they send |
| Request counts and latency | The gateway's `span_metrics` connector derives `traces.span.metrics.calls` and `traces.span.metrics.duration` from every server and client span, before sampling. | 60 s |
| Pod and node CPU and memory | `otel-node` DaemonSet, `kubeletstats` against its own node's kubelet. It tolerates every taint. | 60 s |
| Kubernetes cluster state | `k8s_cluster` receiver on the gateway. | 60 s |
| Postgres statistics | `postgresql` receiver, over TLS, as the master user. `blocks_read` and `operations` are off. | 300 s |
| Database host metrics, AWS | A YACE sidecar reads `AWS/RDS` from CloudWatch: CPU, freeable memory, free storage, connections, read and write latency, read and write IOPS. | 300 s |
| Database host metrics, Azure | `azuremonitor` receiver reads the Flexible Server: CPU, memory and storage percent, active connections, read and write IOPS. | 300 s |

The gateway samples traces before it exports them. It keeps every trace with an
error or a span over 1 s, and 10% of the rest. Spans and logs lose
per-process and per-object resource attributes that no query reads, such as
`process.command_args` and `k8s.pod.uid`. Sampling needs every span of a trace
in one gateway replica, so the gateway runs one replica.

From agent pods in the `agents` namespace, the gateway keeps only the agent's
own run, tool and checkpoint spans and `roko.agent.*` metrics, and log records
with just their severity and event name. It drops every other span, metric and
attribute, including URLs, repository names, paths and message text. It finds a
record's pod by its connection address, so a pod cannot pass for another
namespace. The full log lines stay in the pod log.

Every signal carries `roko.deployment`. Set `telemetry.deployment_name` to the
deployment's client name in the Deployments Portal, so the data is
identifiable. Without it, the value is `name` on AWS and `resource_prefix` (or
`name`) on Azure.

```hcl
telemetry = { deployment_name = "acme" }
```

**Set the ingest key after the first apply.** Terraform creates the secret but
never holds its value. The value is JSON keyed by header name. Take the key
from the Deployments Portal and run one of these:

| Cloud | Secret | Command |
| --- | --- | --- |
| AWS | `<name>/telemetry-headers` in Secrets Manager, created with no value | `aws secretsmanager put-secret-value --secret-id <name>/telemetry-headers --secret-string '{"api-key":"<key from the Deployments Portal>"}'` |
| Azure | `telemetry-headers` in the deployment's Key Vault, created as `{}` | `az keyvault secret set --vault-name <vault> --name telemetry-headers --value '{"api-key":"<key>"}'` |

The `telemetry_headers_secret` output names the secret. Until the value is set,
the `otel-gateway` pod waits in `CreateContainerConfigError` and nothing else
is affected. External Secrets Operator then writes the `otel-headers` Secret,
retrying with backoff and refreshing every 15 minutes, and the pod starts. A
later change to the value reaches the collector when the pod restarts:
`kubectl -n telemetry rollout restart deployment/otel-gateway`.

The gateway reads cloud metrics under its own identity. On AWS it is the IAM
role `<name>-otel-gateway` with CloudWatch read, bound by Pod Identity. On Azure
it is the managed identity `<prefix>-otel-gateway` with Monitoring Reader on the
Postgres server only, bound by workload identity. External Secrets Operator
reads the headers secret with the grant it already has: `<name>/*` on AWS, and
the whole vault on Azure. The node collector reads `nodes/stats` with `get`
only, never `nodes/proxy`.

**Send to a different backend.** Set `endpoint`, `protocol` and `header_names`,
then write one JSON property per header name to the same secret.

```hcl
telemetry = {
  endpoint     = "https://otlp.example.com:4317"
  protocol     = "grpc"
  header_names = ["authorization"]
}
```

**Turn it off.** This removes the namespace, both collectors, the cloud
identity, the headers secret, and the API's OTLP endpoint.

```hcl
telemetry = { enabled = false }
```

## Agent nodes

Every agent session runs in its own Firecracker microVM with its own kernel.
Session pods run on nodes of their own, and spare nodes stay warm between
runs. Both modules create the nodes, and nothing else lands there.

```mermaid
sequenceDiagram
    participant K as KEDA
    participant API as roko-api
    participant P as placeholder pods
    participant KP as Karpenter
    K->>API: GET /internal/agent-pool, every 15 s
    API-->>K: desired = largest burst of run starts in the last two hours
    K->>P: replicas = desired
    P->>KP: a Pending placeholder asks for a node
    Note over P,KP: A session pod preempts a placeholder and starts on its node
```

| Part | AWS | Azure with NAP | Azure before the subnet grant |
| --- | --- | --- | --- |
| Session nodes | Karpenter NodePool `session-vm`, Amazon Linux 2023, nested virtualization on | Karpenter NodePool `firecracker`, Ubuntu | The fixed AKS `agents` pool, `Standard_E4s_v5`, Ubuntu, one to three nodes |
| `/dev/kvm` for the pod | A device plugin DaemonSet | The same | The same |
| KEDA | `kedacore/keda` release at `keda_chart_version`, in the `keda` namespace | The AKS-managed add-on | None |
| `api.agents.warmPool.enabled` | `true` | `true` | `false` |
| `kubernetes_version` | 1.36, or the plan fails | 1.36 or later, or the plan fails | The same |

- The session pod has no privilege. It asks for one `roko.dev/kvm`, which the
  device plugin serves, and boots the `vm-session-base` image as the VM's
  read-only disk.
- A session pod requests its template's size, plus 250m CPU and 1 GiB of
  memory for the VM itself.
- Each placeholder repels the others across nodes, so a spare is always one
  node sized for one agent, and leaves when its placeholder goes.
- An empty node stays for `agent_node_idle_timeout`. `agent_node_cpu_limit`
  caps the vCPUs of all session nodes together, and by default nothing does.
  Check that the account's EC2 or Azure quota covers the sessions you expect.
- On AWS, EKS Auto Mode cannot start a node with nested virtualization. The
  module installs its own Karpenter beside Auto Mode for these nodes, and an
  admission policy keeps it off Auto Mode's. It also installs the VPC CNI,
  kube-proxy, Pod Identity and CoreDNS add-ons the nodes need.
- On Azure, the region needs a D, E or F series size that supports nested
  virtualization, and the subscription needs quota for it.
- The AKS add-on version is confirmed on the first NAP apply: the warm pool's
  fallback needs KEDA 2.17 or later. An older add-on means a `helm_release`
  of `kedacore/keda` in its place.

## Security gateway

The security gateway is a proxy that agent sessions reach the internet
through. Each session's VM has its own, which runs outside the VM. It holds the
project's network rules and refuses a connection with 403 before any TLS. Each project's members choose its mode on the
project's **Network access** page. An agent session cannot change it.

| Mode | What a session can reach |
| --- | --- |
| Off | Any public host and port |
| Blocklist | Any host on any port, except the built-in default blocklist and the hosts the project blocks. The project can unblock a host on the default blocklist. |
| Allowed hosts only | The hosts the project lists, the platform's own hosts and the project's model provider, on ports 80 and 443. The project can open another port for one host, and block one host inside a listed wildcard. |

The gateway checks a session's own internet traffic. Calls the platform
makes for a session through a connector, such as a Slack or Notion tool, go
direct and are not checked, so choose a project's connectors with that in
mind.

Every mode refuses internal addresses: private networks, `127.0.0.0/8`,
`169.254.0.0/16` (cloud metadata), `100.64.0.0/10` and `0.0.0.0/8`. Blocklist
also refuses an IP address with no host name unless the project lists it.

The VM has no network card. Every outbound connection and DNS lookup goes to
the gateway, so tools need no proxy settings, and the gateway answers only
names the project's rules allow. The VM holds no credential of the platform or
of a provider: the pod adds them outside it. For what needs a project's stored
credential, such as its model key, the pod asks the central proxy, the
Deployment `roko-central`, which the chart always installs with two replicas.

Each project starts in Off. The module also installs a shared gateway,
`roko-security-gateway`, for the images the API downloads for a project.

| `security_gateway` field | Default | Effect |
| --- | --- | --- |
| `platform_hosts` | `[]` | Hosts that Blocklist and Allowed hosts only sessions may always reach on ports 80 and 443, beside the ones the module adds: the model API, the checkpoint storage and, on AWS, STS, or on Azure, Entra ID. The API adds the host of its own file storage, which agents upload files to. |

**The cluster must enforce NetworkPolicy.** It is the second barrier around a
session. The Kubernetes NetworkPolicy `roko-agent-sessions-direct` in the
`agents` namespace allows a session's pod the public internet, the cluster's
DNS, the API, the central proxy, the telemetry collector and the project
registry, and no other address inside your network. A cluster whose network
plugin ignores NetworkPolicy accepts the policy with no error and enforces
nothing.

| Cloud | Requirement | Check |
| --- | --- | --- |
| AWS | The module turns on the EKS Auto Mode network policy controller | `kubectl -n kube-system get configmap amazon-vpc-cni -o jsonpath='{.data.enable-network-policy-controller}'` prints `true` |
| Azure | The module creates the cluster with Azure network policy | `az aks show -g <resource group> -n <cluster> --query networkProfile.networkPolicy -o tsv` prints `azure` |
| A cluster you installed another way | A network plugin that enforces egress NetworkPolicy | Your plugin's documentation |

Then check it. A pod with a session's labels must time out on the web app's
Service, and a session must print an HTTP status line:

```sh
kubectl -n agents run egress-check --rm -i --restart=Never --image=curlimages/curl \
  --labels app=roko-agent,roko.dev/egress=direct -- curl -sS -m 8 -o /dev/null http://roko-web.service
# In the session:
curl -sSI -m 8 https://example.com | head -1
```

**Read the gateway's block events.** A session's pod writes one JSON line to its
log for each refused connection. Allowed connections are not
logged. The module's telemetry collector never exports these lines, so block
events stay in your cluster and in the log system you choose.

```json
{"event":"blocked","time":"2026-12-02T10:00:00Z","project_slug":"ops","project_id":"…","session_id":"…","host":"pastebin.com","port":"443","sni":"","reason":"default-blocklist","client":"10.0.12.34"}
```

| `reason` | Meaning |
| --- | --- |
| `default-blocklist` | The host is on the built-in blocklist |
| `deny-list` | A member of the project blocked the host |
| `default-deny` | Allowed hosts only, and the host is not listed |
| `port-not-allowed` | Allowed hosts only, and a port other than 80 or 443 with no port exception |
| `address-not-listed` | Blocklist, and an IP address with no host name that the project does not list |
| `internal-address` | The host resolves to an internal address |
| `dns-failure` | The name does not resolve |
| `revoked-token` | The session has ended |
| `sni-mismatch` | The TLS name differs from the host the session asked for |

With `kubectl`:

```sh
kubectl -n agents logs -l roko.dev/egress=direct --tail=-1 --prefix --since=1h | grep '"event":"blocked"'
```

To keep them, point any collector that reads container logs at the `agents`
namespace, such as CloudWatch Container Insights on EKS or Container insights
in Azure Monitor on AKS. Filter on `"event":"blocked"`. The lines name client
hosts and projects, so give the log group the access controls you give the
platform's other logs.

## Live previews

A member opens a running copy of an app that an agent changed. Each copy runs in
a VM of its own on the session nodes, in the `previews` namespace. Previews are
off until an operator has set a domain for them and checked it.

Register a domain for previews alone, such as `acme-previews.net`. Neither it
nor a parent of it may be the domain Chorus is on, because previews run other
people's code. Then set one input, on either cloud:

```hcl
preview_domain = "acme-previews.net"
```

The example roots pass on the outputs named below. A root copied from an earlier
release needs its `preview_domain_` outputs added.

### On AWS

The apply requests an ACM certificate for `*.acme-previews.net` and waits up to
20 minutes for the DNS record that proves the domain is yours. Keep its log
open:

1. Run `terraform apply`. The log prints `Create this DNS record now`, with a
   `CNAME` record's name and value.
2. Create that record where the domain's DNS is managed. In Cloudflare, set it
   to DNS only. Keep it afterwards, because ACM renews the certificate by it.
3. When the apply has finished, create the record that
   `terraform output preview_domain_record` names: a `CNAME` from
   `*.acme-previews.net` to the load balancer.

If the 20 minutes pass, the apply fails and the deployment keeps running as it
was. `terraform output preview_domain_validation_record` names the record. Create it
and apply again.

### On Azure

The certificate follows `tls_mode`, as the one for `ingress_host` does.

1. Run `terraform apply`.
2. With `tls_mode = "provided"`, put a certificate for `*.acme-previews.net`
   from a public authority into the Secret the apply created empty. Let's Encrypt
   issues one for a wildcard by a DNS record. Repeat this when you renew it:

   ```bash
   kubectl -n service create secret tls "$(terraform output -raw preview_domain_tls_secret_id)" \
     --cert fullchain.pem --key privkey.pem --dry-run=client -o yaml | kubectl replace -f -
   ```

3. Create the record that `terraform output preview_domain_record` names: an `A`
   from `*.acme-previews.net` to the ingress address.

### Behind Cloudflare

With `restrict_origin_to_cloudflare` on, the load balancer refuses everybody but
Cloudflare. Add the preview domain to Cloudflare as a zone of its own, set the
zone's SSL/TLS mode to **Full**, and make the `*.` record **proxied**. With it
off, the record leads straight to the load balancer. On Azure that needs
`tls_mode = "provided"`, because no browser accepts a self-signed certificate.

### Turn previews on

Open **Settings → Deployment → General**, press **Set domain** under **Live
previews**, enter the same domain and press **Check**. Previews are on once it
shows **Ready**.

To move to another domain, change the input, apply, create the new records and
set the new domain in the app. To turn previews off, press **Clear** in the app
first, then remove the input.

On AWS the load balancer closes a connection that carries nothing for 75
seconds. An app that keeps a WebSocket or an event stream open has to send
something more often, as the development servers of Vite and Next.js do.

## Day two

**Upgrade to a new release.** Change the `?ref=` in your `source` and apply. One
version resolves the infrastructure, the chart and the images together, so there
is no second number to reconcile.

**Upgrade to the first release with telemetry.** The next apply turns
telemetry on with an empty headers secret. The gateway pod waits until you set
the ingest key as [Telemetry](#telemetry) describes, and nothing else is
affected. Set `telemetry = { enabled = false }` to opt out instead.

**Upgrade to the first release with Firecracker sessions.** Earlier releases
ran sessions in AWS Nitro Sandboxes or AKS Pod Sandboxing. The apply moves
every session to Firecracker, and there is no setting to keep the old one.

1. Ask members to push their work, then end the sessions that run:
   `kubectl -n agents delete jobs --all`. A session from before the upgrade
   cannot resume. Its transcript stays readable, and the member starts a new
   session.
2. Set `kubernetes_version` to 1.36, one minor version per apply.
3. Remove `agent_node_class_name`, `network_policy_enforcement`,
   `manage_agent_node_pool` and `agent_vm_isolation` from your module block if
   you set them: Terraform refuses them. It ignores `enabled` and
   `session_proxy` in `security_gateway`, because every session now uses the
   gateway.
4. If you set `image_registry` to a registry of your own, copy
   `security-gateway`, `vm-session-launcher` and `vm-session-base` of the
   release into it. Without the first the apply fails, and without the others
   no session starts.
5. If a CDN or a proxy of your own stands before Chorus and routes by path,
   send `/proxy` and everything below it to Chorus, for every method and
   without caching. Sandboxes on members' computers use Git through it.
6. Apply. The old agent nodes go first. If the apply fails after that, no new
   session starts until an apply succeeds.

**Override something the module does not expose.** Pass `chart_values`. It is
handed to Helm as a second values document, so the merge is deep and overriding
one nested key leaves its siblings alone.

```hcl
chart_values = {
  api = { nodeEnv = "development" }
}
```

**Reach a locked-down origin directly.** Add your address to
`extra_origin_cidrs` and apply. There is no console button for this, by design.

**Watch for allowlist drift.** The ranges are only as fresh as the last apply.
Cloudflare changes them rarely and announces it, but a deployment nobody has
applied since a change refuses traffic from the new range, and it presents as a
partial outage that looks like a Cloudflare fault. The `origin_allowed_cidrs`
output records what this apply allowed; a scheduled plan is the cheap way to
notice.

**Serve a certificate somebody else issued.** Set `tls_mode = "provided"`. On
AWS, pass the ACM ARN as `tls_certificate_arn`. On Azure, the module creates the
TLS Secret empty, stops managing its value, and `tls_secret_id` names it. This is
the only path for a deployment that will not sit behind Roko's Cloudflare, and
such a deployment also sets `restrict_origin_to_cloudflare = false`.

## Pulling images through the Chorus registry

`registry.buildwithchorus.com` serves the platform images and checks your
license on every pull. It is the default of `image_registry`, so a deployment
that sets nothing pulls through it. The cluster authenticates with a pull
Secret named `roko-registry-pull`, and
[the API delivers the license for it](#the-api-delivers-the-license-by-default).

The registry serves `api`, `web`, `agent`, `vm-session-launcher` and
`vm-session-base`. For stable releases using the Chorus registry and a
license Secret, the API also uses the license to get desktop VM download
links. Allow desktop clients to reach the signed storage URLs. The security gateway
image still comes from Docker Hub.

A deployment can also hand the license to Terraform. Chorus gives you a
deployment id and a license key when your deployment is enrolled:

```hcl
image_registry = "registry.buildwithchorus.com/rokoplatform"

license = {
  deployment_id = "acme-prod"
  key           = var.chorus_license_key
}
```

The module does the rest in the same apply:

| Step | What happens |
| --- | --- |
| 1 | Terraform writes `{"DEPLOYMENT_ID", "LICENSE_KEY"}` to one secret: `<name>/registry-license` in Secrets Manager on AWS, `registry-license` in Key Vault on Azure |
| 2 | The chart creates an ExternalSecret in the `service`, `agents` and `previews` namespaces, which External Secrets renders into the `roko-registry-pull` dockerconfigjson Secret |
| 3 | The API and web Deployments, the agent pre-pull DaemonSet and the `agent` ServiceAccount reference that Secret, so every platform image pull carries the license |
| 4 | A pod whose first pull arrives before the Secret stays in `ImagePullBackOff`, the kubelet retries, and the release finishes once External Secrets has synced |

Nothing else is needed: no `kubectl`, no second apply and no `-target`. The
database credential already reaches the cluster this way, so the pull
credential follows the same path.

The license passes through Terraform, so it is written to the state file in
clear text. Keep the state bucket or container encrypted and its readers
limited. A deployment that will not accept that leaves `license` unset, delivers
a `kubernetes.io/dockerconfigjson` Secret named `roko-registry-pull` to the
`service`, `agents` and `previews` namespaces itself, and names it in
`image_pull_secret_name` instead. Setting both inputs is refused.

### The API delivers the license by default

A deployment that sets neither `license` nor `image_pull_secret_name` gets the
pull Secret without any input. The API holds the license an administrator saved
in the app, and Chorus answers the deployment id on each status report. The
API writes both to the license secret, and External Secrets renders
`roko-registry-pull` from it. The license never reaches Terraform or its state
file.

The API checks its work after each write: it signs in to the registry with the
license and asks for the manifest of its own image. It logs
`registry.buildwithchorus.com serves <deployment id> with its license` when
both pass, or the reason when one does not.

| Cloud | What the module adds | What the API may do |
| --- | --- | --- |
| AWS | The secret `<name>/registry-license` with no value, and one policy on the API role | `secretsmanager:PutSecretValue` on that secret |
| Azure, `rbac` vault | The identity `<prefix>-registry-license`, which only the `roko-api` ServiceAccount can use, and Key Vault Secrets Officer on the secret `registry-license` | Read, write and delete that one secret |
| Azure, `access_policy` vault | The same identity, and an access policy with `Set` | Set any secret in the vault, and read none |

On Azure a client that grants roles itself finds the role in
`required_role_assignments` under the key `registry-license`. Until the role
exists the API logs `Cannot write the license` on each status report, and
nothing else changes.

`license_from_api = null` turns this off.

### A new deployment

A new deployment has no license saved yet, so the API has nothing to deliver
and the first pull through the registry would be refused. Choose one:

| Way | First apply | Afterwards |
| --- | --- | --- |
| Start on Docker Hub | Set `image_registry = "docker.io/rokoplatform"`, as the example root does | An administrator saves the license in the app. When `kubectl -n service get externalsecret roko-registry-pull` reports `SecretSynced`, and the same in `agents`, remove the line and apply |
| Hand the license to Terraform | Set `license`, with the key coming from a variable your secret tooling fills, never from a literal in a file you commit | Nothing |

```bash
TF_VAR_chorus_license_key="$(your-secret-tool read chorus/license)" terraform apply
```

Then check that the images come from the registry:

```bash
kubectl -n service get deploy roko-api -o jsonpath='{.spec.template.spec.containers[0].image}{"\n"}'
kubectl -n service get deploy roko-api -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="AGENT_VM_LAUNCHER_IMAGE")].value}{"\n"}'
```

### A deployment that already runs on Docker Hub

There is nothing to do. Release 1.6.17 had the API deliver the license, and
from this release the default of `image_registry` is the registry, so the next
apply moves the images. If a pull is refused, Helm rolls the release
back and the deployment keeps running on the version it had.

A root module that sets `image_registry = "docker.io/rokoplatform"` itself
stays on Docker Hub until that line is removed.

A node that already has the image layers pulls nothing, so a warm node hides a
broken credential. Before you trust the migration, wait until the session nodes
have gone, start a session, and watch its new node pull:

```bash
kubectl get nodes -l roko.dev/agent-pool
kubectl -n agents get pods -w
```

### Rotation

Chorus issues the new key before the old one stops working. Change
`license.key` and apply. Terraform writes a new version of the cloud secret,
External Secrets refreshes the pull Secret within 15 minutes, and no pod
restarts. Nothing needs to be deleted by hand, and no running workload is
interrupted.

### Revocation

A revoked or expired license stops new image pulls at the registry within
seconds and locks the running platform, which
[Licensing](#licensing) describes. Cached images on a node do not keep a
revoked deployment running.

### Rollback

| Situation | What to do |
| --- | --- |
| A release is bad | Change the `?ref=` back to the previous version and apply. The old images pull through the registry like any other version |
| The registry is unreachable and you hold Docker Hub access | Set `image_registry` back to `docker.io/rokoplatform` and apply. This needs Chorus to have kept your access to the public repositories, so ask before you rely on it |
| A pull is refused | `kubectl -n service describe pod -l app=roko-api` names the reason. An authorization failure means the license, the deployment id or the entitlement, in that order |

## Licensing

The platform sends one status report to Chorus every five minutes, with the
license as its credential, and Chorus answers what the license is entitled to.
That answer decides whether the deployment serves:

| What Chorus answers | What the deployment does |
| --- | --- |
| Active | Serves, and pulls images |
| Suspended or expired | Locks: the API answers 403 to every request except its health probe, sign-in, and the License page an operator fixes the key on |
| Does not recognize the key | Locks the same way, and the License page says the key was refused |
| Nothing, because Chorus cannot be reached | Serves for seven more days, then locks. The lock clears by itself once a report is accepted again |

Each report carries the platform version, its public URL, and where it runs:
the hosting provider, the cloud account (AWS account id or Azure
subscription id), the region, the Azure resource group, the cluster name and
the API's namespace. ROKO Labs operators use these to find the deployment in
your cloud console when they help you troubleshoot. None of them is a
credential, and the modules set them for you. A deployment installed without
the modules sends only the values set under `cloud` in the API chart values.

A lock stops agent sessions, the API and the MCP endpoints. It is not an image
problem, so a node that already holds the images does not keep a locked
deployment working.

Where the license comes from:

| How it is installed | Where the key is |
| --- | --- |
| `license` on the module | Terraform writes it to the cloud secret store, External Secrets puts it in the API's environment, and the API adopts it the first time it starts |
| By hand | An operator saves it on Settings, Deployment, License |

A key an operator saved stays in place: the module's `license` only fills an
empty slot. The License page shows the lock, the last report and its result, and
takes a replacement key while the deployment is locked.

Allow outbound HTTPS from the API pods to `deployments.rokolabs.ai`. A
deployment that cannot reach it keeps working for seven days, which is 2016
attempts, and the License page says what the failure was.

## Common variations

### AWS

#### Production sizing

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws?ref=1.8.1"

  name         = "acme-prod"
  region       = "us-east-1"
  azs          = ["us-east-1a", "us-east-1b", "us-east-1c"]
  ingress_host = "acme.rokolabs.ai"

  # A NAT gateway per zone and a standby database in a second zone.
  high_availability = true

  # Reach the API server from the office range only.
  api_allowed_cidrs = ["203.0.113.0/24"]

  db_instance_class        = "db.m7g.large"
  db_allocated_storage     = 200
  db_backup_retention_days = 30

  monthly_budget_usd   = 5000
  budget_notify_emails = ["ops@acme.example"]
}
```

#### A deployment that will not sit behind Cloudflare

`provided` is the only path that keeps a certificate somebody else issued. Turning the Cloudflare restriction off without it would leave an origin whose certificate proves nothing reachable by anyone.

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws?ref=1.8.1"

  name         = "acme-prod"
  region       = "us-east-1"
  azs          = ["us-east-1a", "us-east-1b"]
  ingress_host = "acme.example.com"

  tls_mode            = "provided"
  tls_certificate_arn = "arn:aws:acm:us-east-1:111122223333:certificate/d14ffd57-9736-42f6-a306-bb69d2f686c1"

  restrict_origin_to_cloudflare = false
}
```

#### Adopting resources that already exist

A deployment migrating off hand-written Terraform states the names it already has, so no bucket is recreated and no repository is orphaned. Import the existing resources into this module's addresses first, then apply.

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws?ref=1.8.1"

  name         = "rokolabs-dev"
  region       = "us-east-1"
  azs          = ["us-east-1a", "us-east-1b"]
  ingress_host = "platform.dev.rokolabs.ai"

  # Pin the network exactly. Changing a subnet's range replaces it and
  # everything attached to it, so an adopting deployment states what it has
  # rather than letting the module derive a layout.
  vpc_cidr             = "10.180.0.0/16"
  private_subnet_cidrs = ["10.180.0.0/20", "10.180.16.0/20"]
  public_subnet_cidrs  = ["10.180.200.0/24", "10.180.201.0/24"]

  uploads_bucket_name     = "roko-platform-uploads-dev"
  checkpoints_bucket_name = "roko-platform-agent-checkpoints-dev"
  ecr_repository_names    = { api = "roko-api", web = "roko-web", agent = "roko-agent" }

  # The certificate and the record it fronts already exist; move TLS after the
  # state is settled, not during the same apply.
  tls_mode                      = "provided"
  tls_certificate_arn           = "arn:aws:acm:us-east-1:962565294103:certificate/d14ffd57-9736-42f6-a306-bb69d2f686c1"
  restrict_origin_to_cloudflare = false
}
```

#### A lane that builds its own images

The only supported override of the version constant. It changes the images, never the chart.

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws?ref=1.8.1"

  name         = "rokolabs-dev"
  region       = "us-east-1"
  azs          = ["us-east-1a", "us-east-1b"]
  ingress_host = "platform.dev.rokolabs.ai"

  image_registry = "962565294103.dkr.ecr.us-east-1.amazonaws.com"
  image_names = {
    api                 = "roko-api"
    web                 = "roko-web"
    agent               = "roko-agent"
    security_gateway    = "roko-security-gateway"
    vm_session_launcher = "roko-vm-session-launcher"
    vm_session_base     = "roko-vm-session-base"
  }
  image_tag      = var.sha_tag

  # Anything the module does not expose. Merged deeply over the computed values,
  # so this leaves the rest of `api` alone.
  chart_values = {
    api = {
      nodeEnv = "development"
      otel    = { endpoint = "http://alloy.observability.svc.cluster.local:4318" }
    }
  }
}
```

### Azure

#### AKS node auto-provisioning

The fixed AKS system pool has two `Standard_D4s_v5` nodes and the
`CriticalAddonsOnly=true:NoSchedule` taint. AKS node auto-provisioning (NAP)
creates application nodes for `roko-api`, `roko-web`, and agent Jobs from its
default node pool. Agent Jobs take the `firecracker` Karpenter NodePool the module
creates under NAP, kept warm as [Agent nodes](#agent-nodes) describes. The
chart defaults to three concurrent Jobs, each requesting one CPU, 8Gi of
memory, and 8Gi of ephemeral storage.

The cluster uses a separate user-assigned control-plane identity. Terraform
grants it Network Contributor on the AKS subnet before creating or updating the
cluster, so fresh and existing deployments use the same apply path. The applying
principal needs permission to create a managed identity in the resource group
and `Microsoft.Authorization/roleAssignments/write` on the AKS subnet.
Check these permissions before an existing-cluster upgrade. Terraform may delete
the old `agents` pool while the new subnet role assignment is being created. If
that assignment fails, the AKS update waits, but the agent pool may already be
gone. Terraform does not roll back a partially completed apply. A principal
that cannot write role assignments must not apply this configuration directly;
follow "Clients that grant roles themselves" below instead.

On an existing deployment, the same configuration enables NAP, changes the
cluster identity, rotates the system pool, and deletes the old `agents` pool.
AzureRM does not cordon or drain pods during system-pool rotation. API and web
pods running on the old system nodes may be interrupted while Kubernetes
recreates them on NAP nodes. Running agent Jobs on the deleted pool are also
interrupted. AKS control-plane components can keep using the old identity for
several hours after the switch, so NAP node creation may be delayed. Agent runs
that fail the backend's three-minute pod health check need a retry.

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/azure?ref=1.8.1"

  name         = "acme-prod"
  location     = "southcentralus"
  ingress_host = "acme.rokolabs.ai"

  storage_account_name = "acmeproduploads"
  acr_name             = "acmeprodacr"
  key_vault_name       = "acme-prod-kv"
  postgres_server_name = "acme-prod-pg"

  api_allowed_cidrs = ["203.0.113.0/24"]

  foundry = {
    account_name            = "acme-prod-foundry"
    project_name            = "acme-prod"
    location                = "eastus2"
    gpt_deployment_capacity = 48000
  }
}
```

#### Clients that grant roles themselves

Some clients do not give the Terraform principal
`Microsoft.Authorization/roleAssignments/write` on the AKS subnet. For them,
Terraform cannot grant the new control-plane identity Network Contributor, and
the NAP upgrade fails halfway: the `agents` pool is destroyed, the grant
returns 403, and the cluster update never runs. `roles_granted_by_client`
moves that grant to the client:

- `null` (the default): Terraform creates the grant. Most deployments stay
  here and never set the variable.
- A set: the client grants by hand and records each grant by adding the
  matching `required_role_assignments` row's `key`. The only key today is
  `aks-subnet`; a module version that moves another grant to the client adds
  a key.

The `aks-subnet` key also selects the cluster shape. Azure checks the
control-plane identity's subnet access during the cluster update itself, so
until that grant exists the cluster keeps the pre-NAP shape: system-assigned
identity, the fixed `agents` pool, and no node auto-provisioning. Grants from
before this option, such as Foundry User and AcrPull, stay Terraform-managed
in every mode.

Upgrade in two applies:

1. Set `roles_granted_by_client = []` and apply. The deployment keeps running
   in the pre-NAP shape, and the apply creates the control-plane identity
   without touching role assignments. On an existing deployment this apply
   also rotates the system pool to `Standard_D4s_v5`; that resize needs no
   role assignment.
2. Read what to grant: `terraform output -json required_role_assignments`.
   The example root re-exports this output. A root copied before it existed
   adds one line first:
   `output "required_role_assignments" { value = module.roko.required_role_assignments }`.
   Grant each row in whatever way the client uses: `az`, the portal, or its
   own IaC. A custom role with `Microsoft.Network/virtualNetworks/subnets/read`
   and `Microsoft.Network/virtualNetworks/subnets/join/action` on the subnet
   satisfies the `aks-subnet` row in place of Network Contributor.
3. Verify before moving on. The loop needs only
   `Microsoft.Authorization/roleAssignments/read` on each scope:

   ```sh
   terraform output -json required_role_assignments | jq -c '.[]' | while read -r g; do
     az role assignment list \
       --assignee "$(jq -r .principal_id <<<"$g")" \
       --scope "$(jq -r .scope <<<"$g")" \
       --query "[?roleDefinitionName=='$(jq -r .role <<<"$g")']" -o tsv \
     | grep -q . || echo "MISSING: $g"
   done
   ```

   Continue when it prints nothing. A client that used a custom role for the
   subnet sees `MISSING` for that row and checks it by hand.
4. Set `roles_granted_by_client = ["aks-subnet"]` and apply. The cluster
   switches to the user-assigned identity, enables NAP, rotates the system
   pool, and removes the `agents` pool. The upgrade impact in the section
   above applies to this second apply.

Two rules keep this safe:

- Never remove a key. Removing `aks-subnet` plans the cluster back to the
  pre-NAP shape.
- Never switch a deployment from a set back to `null`. Terraform would try to
  create the grant the client already made and fail with a conflict.

#### A certificate the deployment supplies

`provided` creates the TLS Secret empty and stops managing its value, so a pipeline or a person can drop a real certificate into the name `tls_secret_id` reports.

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/azure?ref=1.8.1"

  name         = "acme-prod"
  location     = "southcentralus"
  ingress_host = "acme.example.com"

  storage_account_name = "acmeproduploads"
  acr_name             = "acmeprodacr"
  key_vault_name       = "acme-prod-kv"
  postgres_server_name = "acme-prod-pg"

  tls_mode                      = "provided"
  restrict_origin_to_cloudflare = false

  foundry = {
    account_name = "acme-prod-foundry"
    project_name = "acme-prod"
  }
}
```

#### Limit Azure role assignments

Every Azure deployment grants Foundry User to the API identity and Network
Contributor to the AKS control-plane identity, so the Terraform principal needs
`Microsoft.Authorization/roleAssignments/write` at the Foundry account and AKS
subnet scopes. The following options remove the separate Key Vault and ACR role
assignments. They do not remove the Foundry or AKS subnet requirements. For
the subnet, `roles_granted_by_client` moves the grant to the client; see
"Clients that grant roles themselves" above.

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/azure?ref=1.8.1"

  name         = "acme-prod"
  location     = "southcentralus"
  ingress_host = "acme.rokolabs.ai"

  storage_account_name = "acmeproduploads"
  key_vault_name       = "acme-prod-kv"
  postgres_server_name = "acme-prod-pg"

  key_vault_authorization = "access_policy"
  acr_enabled             = false

  foundry = {
    account_name = "acme-prod-foundry"
    project_name = "acme-prod"
  }
}
```

## Appendix A: `modules/aws` inputs

### Required

| Input | Type | Purpose |
| --- | --- | --- |
| `name` | string | Name prefix for every resource, for example `acme-prod`. Also the default stem of every bucket, repository and IAM role name. |
| `region` | string | AWS region. Must match the region the calling provider is configured for. |
| `azs` | list(string) | Availability zones. One private and one public subnet per zone, sized from `vpc_cidr`. Three rather than two: a zone is also where compute comes from, and in a constrained region the third is often what gets a node provisioned. |
| `ingress_host` | string | Public hostname the platform serves, for example `acme.rokolabs.ai`. Names the Ingress host rule and the origin certificate. |
| `api_allowed_cidrs` | list(string) | Who may reach the EKS public API endpoint. No default: an open control plane should be a decision. Terraform reaches the cluster through it, so the address applying the module has to be listed. |

### Network and cluster

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `vpc_cidr` | string | `10.0.0.0/20` | VPC range. Cannot be changed after creation. A /20 gives each zone a /22 for pods and a /24 for load balancers. |
| `private_subnet_cidrs` | list(string) | `[]` | Private subnet CIDRs, one per zone, in the order of `azs`. Empty derives them from `vpc_cidr`. Set them only to match subnets that already exist. |
| `public_subnet_cidrs` | list(string) | `[]` | Public subnet CIDRs, same rule. |
| `high_availability` | bool | `false` | On runs a NAT gateway per zone and a standby database in a second zone. Charts that support `highAvailability` also spread API and web replicas across zones and add disruption budgets. Off shares one NAT gateway and runs a single database. It decides what is duplicated across the zones in `azs`; it does not change how many zones there are. |
| `kubernetes_version` | string | `1.36` | EKS version. Only 1.36 is accepted. Standard support runs to August 2027. |
| `node_pools` | list(string) | `["general-purpose", "system"]` | The built-in Auto Mode NodePools to enable. At least one must stay on: the platform and Karpenter run on them. |
| `admin_principal_arns` | list(string) | `[]` | Principals granted cluster admin, on top of whoever applies. Roles and users both work. Use the FULL pathful ARN: EKS rejects path-stripped SSO role ARNs. |
| `plan_principal_arns` | list(string) | `[]` | Separate IAM roles for Terraform plans. Grants Kubernetes get/list/watch on named resource kinds, including Helm Secrets, but no exec or proxy subresources. AWS read permissions are managed by the caller. |
| `viewer_principal_arns` | list(string) | `[]` | Principals granted cluster-wide read access. Same pathful-ARN rule. |
| `grant_terraform_principal_admin` | bool | `true` | Grants cluster admin to the identity applying the module, resolved through its session context so an SSO role keeps its path. Turn it off only where two identities apply the same state, and list both instead. |

### TLS and origin access

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `tls_mode` | string | `self_signed` | `self_signed` generates the origin certificate during the apply and imports it into ACM. `provided` serves `tls_certificate_arn` instead and generates nothing. |
| `tls_certificate_arn` | string | `""` | ACM certificate the load balancer serves. Required when `tls_mode` is `provided`, ignored otherwise. |
| `restrict_origin_to_cloudflare` | bool | `true` | Restricts the load balancer to Cloudflare's published ranges, read at apply time. Turn it off only for a deployment that does not sit behind Cloudflare. |
| `extra_origin_cidrs` | list(string) | `[]` | Additional IPv4 CIDRs allowed to reach the load balancer, for reaching a locked-down origin directly. |
| `preview_domain` | string | `""` | A registered domain of its own that live previews are served below. Setting it requests an ACM certificate, and the apply waits for its DNS record. See [Live previews](#live-previews). |

### Database

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `db_instance_class` | string | `db.t4g.micro` | Postgres instance class. |
| `db_allocated_storage` | number | `20` | Storage in GiB. |
| `db_max_allocated_storage` | number | `null` | The size in GiB that storage autoscaling may grow the database to, with no downtime. Must be larger than `db_allocated_storage`. Null turns autoscaling off. |
| `db_engine_version` | string | `17` | Postgres major version, or a full minor version to pin one. |
| `db_apply_immediately` | bool | `false` | `true` applies an instance class, storage or credential change at once, with the reboot that implies, instead of in the maintenance window. |
| `db_backup_retention_days` | number | `7` | Automated backup retention. |
| `db_deletion_protection` | bool | `true` | Refuses to destroy the instance until turned off and applied. |
| `db_statement_timeout_seconds` | number | `null` | Seconds after which Postgres cancels a statement on the API's connection pool. Migrations and the workflow engine are not limited. Null sets no limit. |
| `db_idle_in_transaction_timeout_seconds` | number | `null` | Seconds after which Postgres ends a session of the API's connection pool that sits idle inside a transaction. Null sets no limit. |

### API

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `api_replicas` | number | `null` | API pods. Null keeps 2. |
| `api_cpu_request` | string | `null` | CPU each API pod requests, such as `250m`. Null keeps `100m`. |
| `api_db_pool_size` | number | `null` | The most database connections each API pod's pool opens. Null keeps 10. |

Each API pod opens up to `api_db_pool_size` connections and 20 more for the
workflow engine, a rolling update runs one extra pod, and the two central
proxy pods open up to 10 each. Before you raise `api_replicas` or
`api_db_pool_size`, check that the total fits the `max_connections` of
`db_instance_class`, which `show max_connections` prints. A `db.t4g.micro`
allows about 80. When one change raises both the instance class and the pool,
set `db_apply_immediately = true` for that apply, so that the database is
larger before the pods restart.

### Images and chart

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `image_registry` | string | `registry.buildwithchorus.com/rokoplatform` | Registry the chart pulls from. The default is the Chorus registry, which needs the pull Secret. A new deployment sets `docker.io/rokoplatform` for its first apply. See [Pulling images through the Chorus registry](#pulling-images-through-the-chorus-registry). |
| `image_names` | object | `{}` | Repository name per image: `api`, `web`, `agent`, `security_gateway`, `vm_session_launcher`, `vm_session_base`. Defaults are Docker Hub's. |
| `image_tag` | string | `""` | Empty means the module's own version. Set only by a lane that builds its own images. |
| `license` | object | null | `{ deployment_id, key }`, the pair Chorus issues. Sensitive: it reaches the state file. Set it to pull through the Chorus registry, and the module writes it to the cloud secret store and has the chart render the pull Secret. See [Pulling images through the Chorus registry](#pulling-images-through-the-chorus-registry). |
| `license_from_api` | object | `{}` | `{ deployment_id, registry_host }`, both optional. On by default: the API writes the license it already holds to the license secret, and the license never reaches the state file. `license`, `image_pull_secret_name` or null turns it off. `deployment_id` overrides the id Chorus answers on the status report. `registry_host` defaults to `registry.buildwithchorus.com`. See [The API delivers the license by default](#the-api-delivers-the-license-by-default). |
| `image_pull_secret_name` | string | `""` | Name of a dockerconfigjson Secret that something outside Terraform delivers to the `service`, `agents` and `previews` namespaces. Use it instead of `license`, never with it. |
| `chart_values` | any | `{}` | Merged over the computed chart values. Passed to Helm as a second values document, so the merge is deep. |
| `external_secrets_chart_version` | string | `2.8.0` | external-secrets chart version. |
| `keda_chart_version` | string | `2.20.2` | kedacore/keda chart version. KEDA scales the warm agent pool. |

### Names

Every name defaults to one derived from `name`, which is what a new deployment wants. They are overridable because a bucket name and a repository name are both force-new and a bucket holding objects cannot be renamed, so a deployment adopting resources that already exist can state their names rather than move their contents.

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `uploads_bucket_name` | string | `""` | Uploads bucket. Empty means `<name>-uploads`. |
| `checkpoints_bucket_name` | string | `""` | Agent checkpoints bucket. Empty means `<name>-agent-checkpoints`. |
| `ecr_repository_names` | object | `{}` | Repository per image: `api`, `web`, `agent`. Each unset key means `<name>-<key>`. |

### Artifacts and agents

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `artifact_cors_origins` | list(string) | `[]` | Browser origins allowed to PUT/GET the uploads bucket through presigned URLs. Empty means `https://<ingress_host>` alone. |
| `agent_bedrock_model_arns` | list(string) | any model in the account | Bedrock model and inference-profile ARNs the agent and API roles may invoke. |
| `agent_checkpoint_prefix` | string | `sessions` | Key prefix session checkpoints are written under. Must match roko-api's `CHECKPOINT_PREFIX` (`sessions`). The IAM grants for checkpoints are scoped to it. |
| `agent_checkpoint_expiration_days` | number | `30` | Days after which a checkpoint object expires. An idle session can resume for this many days less 2. |
| `agent_node_idle_timeout` | string | `5m` | How long an empty session node stays up, as a Karpenter duration. |
| `agent_node_cpu_limit` | number | `null` | The most vCPUs the session nodes may have together. A session that needs more waits. Null sets no limit. |
| `agent_warm_pool_size` | number | `null` | The warm pool's ceiling: session pods plus spare nodes kept warm never exceed it. It does not limit sessions. Null keeps 3. |

### Budget and tagging

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `monthly_budget_usd` | number | `null` | Monthly cost budget. Null creates no budget. |
| `budget_notify_emails` | list(string) | `[]` | Addresses the budget alerts. Required when `monthly_budget_usd` is set. |
| `tags` | map(string) | `{}` | Added to every taggable resource, on top of `Project` and `ManagedBy`. |

### Telemetry

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `telemetry` | object | `{}` | `enabled` (bool, `true`), `endpoint` (string, `https://otlp.rokolabs.ai`), `protocol` (`http/protobuf` or `grpc`, default `http/protobuf`), `header_names` (list(string), `["api-key"]`), `deployment_name` (string, default `name`). Header values come from the `telemetry_headers_secret` secret. See [Telemetry](#telemetry). |

### Security gateway

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `security_gateway` | object | `{}` | `platform_hosts` (list(string), `[]`). See [Security gateway](#security-gateway). |

## Appendix B: `modules/aws` outputs

| Output | Purpose |
| --- | --- |
| `cluster_name` | For `aws eks update-kubeconfig` and for CI. |
| `cluster_endpoint`, `cluster_ca_certificate` | Configure the deployment's own Kubernetes and Helm providers. |
| `db_host` | Postgres endpoint. |
| `uploads_bucket`, `checkpoints_bucket` | Object storage the Artifacts, Prototypes and agent features use. |
| `hostname` | The name this deployment serves, echoed back, so Ops knows the record to create. |
| `ingress_hostname` | The load balancer address that record points at. The apply waits for it, so it is never empty on a successful apply. |
| `preview_domain_validation_record` | The DNS record ACM looks for before it issues the certificate of `preview_domain`, as `{name, type, value}`. Null without one. |
| `preview_domain_record` | The DNS record that leads `preview_domain` to the load balancer, as `{name, type, value}`. Null without one. |
| `tls_secret_id` | The certificate the load balancer serves. Null unless `tls_mode` is `provided`. |
| `origin_allowed_cidrs` | The Cloudflare ranges this apply allowed, as `{ipv4, ipv6}`, so drift is visible in a plan. |
| `platform_version` | The release this module deploys. |
| `root_token` | Sensitive. The token that starts a root session at `/app/root`. The same value is in the secret store. |
| `api_ecr_repository_url`, `web_ecr_repository_url`, `agent_ecr_repository_url` | Registries a lane that builds its own images pushes to. |
| `telemetry_otlp_endpoint` | In-cluster OTLP/HTTP URL of the telemetry gateway. Null when telemetry is disabled. |
| `telemetry_headers_secret` | `{name, arn}` of the Secrets Manager secret the ingest key goes into. Null when telemetry is disabled. |

## Appendix C: `modules/azure` inputs

The same shape with Azure's own names. Four names are required rather than derived, because Azure makes them globally unique.

### Required

| Input | Type | Purpose |
| --- | --- | --- |
| `name` | string | The resource group's name, and the default prefix for the resources inside it. |
| `location` | string | Azure region. |
| `ingress_host` | string | Public hostname the platform serves. |
| `api_allowed_cidrs` | list(string) | Who may reach the AKS public API server. No default, for the same reason as AWS. |
| `storage_account_name` | string | Uploads storage account. Globally unique, 3-24 lowercase alphanumerics. |
| `acr_name` | string | Container registry. Globally unique, 5-50 alphanumerics. Ignored when `acr_enabled` is false. |
| `key_vault_name` | string | Key Vault. Globally unique, 3-24 alphanumerics and hyphens. |
| `postgres_server_name` | string | PostgreSQL Flexible Server. Globally unique, lowercase. |
| `foundry` | object | Foundry account, project and model deployments. See the table below. |

### Names

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `resource_prefix` | string | `""` | Name prefix for the resources inside the group, when they should not be named after it. Empty uses `name`. It feeds the VNet and its subnets, the AKS cluster and its DNS prefix, and the four managed identities; the group itself, the `Project` tag and the origin certificate's subject stay on `name`. Every name it feeds is force-new, and the Flexible Server's delegated subnet is force-new too, so setting it on a deployment that already exists rebuilds the network, the cluster and the database. It is for a deployment that has not been applied yet, or one accepting that rebuild. |

### Network and cluster

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `vnet_cidr` | string | `10.0.0.0/20` | VNet address space. Cannot be changed after creation. A /20 gives AKS a /21 and Postgres a /24. |
| `zones` | list(string) | `["1","2","3"]` | Zones for the fixed AKS system pool and database. Empty for a region with no zones. |
| `high_availability` | bool | `false` | Runs a standby database in a second zone. Needs a General Purpose or Memory Optimized `postgres_sku_name`; a Burstable server cannot run a standby, and the plan refuses rather than letting Azure refuse the create. |
| `postgres_sku_name` | string | `B_Standard_B1ms` | Flexible Server SKU. Burstable is the cheap default. |
| `aks_subnet_cidr` | string | `""` | Subnet for AKS nodes and pods. Empty derives it from `vnet_cidr`. Set it only to match a subnet that already exists. |
| `postgres_subnet_cidr` | string | `""` | Delegated subnet for the Flexible Server, same rule. |
| `kubernetes_version` | string | `1.36` | AKS version, 1.36 or later. |

### TLS and origin access

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `tls_mode` | string | `self_signed` | `self_signed` writes the generated certificate straight into the TLS Secret `ingress-nginx` reads. `provided` creates that Secret empty, ignores its value afterwards, and serves whatever is dropped in. |
| `restrict_origin_to_cloudflare` | bool | `true` | Restricts the controller's `loadBalancerSourceRanges` to Cloudflare's published ranges, read at apply time. |
| `extra_origin_cidrs` | list(string) | `[]` | Additional CIDRs allowed to reach the load balancer. |
| `preview_domain` | string | `""` | A registered domain of its own that live previews are served below. Its certificate follows `tls_mode`. See [Live previews](#live-previews). |
| `ingress_nginx_chart_version` | string | `4.11.3` | AKS ships no load balancer controller, so the module installs the one the Ingress names. |
| `ingress_nginx_external_traffic_policy` | string | `Cluster` | `externalTrafficPolicy` of the controller's Service. `Local` preserves the client address. The Service is patched in place, so changing it keeps the load balancer IP. |

### Images, chart and containers

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `image_registry` | string | `registry.buildwithchorus.com/rokoplatform` | Registry the chart pulls from. The default is the Chorus registry, which needs the pull Secret. A new deployment sets `docker.io/rokoplatform` for its first apply. See [Pulling images through the Chorus registry](#pulling-images-through-the-chorus-registry). |
| `image_names` | object | `{}` | Repository name per image: `api`, `web`, `agent`, `security_gateway`, `vm_session_launcher`, `vm_session_base`. |
| `image_tag` | string | `""` | Empty means the module's own version. |
| `license` | object | null | `{ deployment_id, key }`, the pair Chorus issues. Sensitive: it reaches the state file. Set it to pull through the Chorus registry, and the module writes it to the cloud secret store and has the chart render the pull Secret. See [Pulling images through the Chorus registry](#pulling-images-through-the-chorus-registry). |
| `license_from_api` | object | `{}` | `{ deployment_id, registry_host }`, both optional. On by default: the API writes the license it already holds to the `registry-license` secret as an identity of its own, and the license never reaches the state file. `license`, `image_pull_secret_name` or null turns it off. See [The API delivers the license by default](#the-api-delivers-the-license-by-default). |
| `image_pull_secret_name` | string | `""` | Name of a dockerconfigjson Secret that something outside Terraform delivers to the `service`, `agents` and `previews` namespaces. Use it instead of `license`, never with it. |
| `chart_values` | any | `{}` | Merged deeply over the computed chart values. |
| `uploads_container_name` | string | `uploads` | Blob container shared by artifacts and prototypes. |
| `checkpoints_container_name` | string | `agent-checkpoints` | Private container for agent checkpoint archives. |
| `agent_checkpoint_expiration_days` | number | null | Days after its last write at which a session checkpoint is deleted. Null keeps every one. Set at least 30. |
| `artifact_cors_origins` | list(string) | `[]` | Origins allowed to PUT/GET blobs through SAS URLs. Empty means `https://<ingress_host>` alone. |
| `external_secrets_chart_version` | string | `2.8.0` | external-secrets chart version. |

### `foundry`

`azure-openai` is the only provider kind an AKS pod can authenticate, so the GPT deployment is what the platform actually serves. The Claude deployment stays off: no provider kind can address it, and Azure Marketplace does not support CSP subscriptions.

| Key | Type | Default | Purpose |
| --- | --- | --- | --- |
| `account_name` | string | required | Foundry account. Globally unique, 2-64 lowercase alphanumerics or hyphens. |
| `project_name` | string | required | Foundry project. |
| `location` | string | the deployment's region | Region for the account and its deployments. |
| `gpt_deployment_enabled` | bool | `true` | Whether to deploy the model the platform reads. |
| `gpt_deployment_name` | string | `gpt-5.4-mini` | Deployment name entered in the model-provider form. |
| `gpt_deployment_sku` | string | `GlobalStandard` | Deployment type. |
| `gpt_deployment_capacity` | number | `24000` | Input-token quota, thousands per minute. |
| `gpt_model_version` | string | `null` | Null lets Azure serve the current default version. A pinned version also turns off auto-upgrade, so Azure holds it until this value changes. |
| `claude_enabled` | bool | `false` | Leave false. Applying it accepts the Anthropic Marketplace terms for the organization below. |
| `claude_deployment_name`, `claude_deployment_sku`, `claude_capacity` | | `claude-sonnet-5`, `GlobalStandard`, `25` | Read only when `claude_enabled` is true. |
| `organization_name`, `country_code`, `industry` | string | `ROKO Labs`, `US`, `technology` | Legal details for those Marketplace terms. |

### Misc

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `agent_node_idle_timeout` | string | `10m` | How long an empty session node stays up, as a Karpenter duration. NAP shape only. |
| `agent_node_cpu_limit` | number | `null` | The most vCPUs the session nodes may have together. A session that needs more waits. Null sets no limit. NAP shape only. |
| `roles_granted_by_client` | set(string) | `null` | `null`: Terraform creates the AKS subnet role assignment. A set: the client creates it by hand, and each entry names a `required_role_assignments` row that is in place; the keys are `aks-subnet` and `registry-license`. Without `aks-subnet` the cluster keeps the pre-NAP shape. Without `registry-license` the API cannot deliver the license, and it logs that. See "Clients that grant roles themselves". |
| `key_vault_authorization` | string | `rbac` | `rbac` grants through role assignments. `access_policy` grants through vault access policies, which Contributor alone can write. Switching an existing vault needs `roleAssignments/write` in either direction, so choose before the first apply. |
| `key_vault_soft_delete_retention_days` | number | `7` | How long a deleted vault, and a deleted secret in it, can be recovered. 7 to 90. |
| `acr_enabled` | bool | `true` | Create the container registry and grant the kubelet AcrPull on it. Off for a deployment that pulls the published images from Docker Hub. |
| `extra_secrets_officer_object_ids` | list(string) | `[]` | Principals granted full secret access (Key Vault Secrets Officer under `rbac`, an access policy under `access_policy`) on top of the Terraform principal. |
| `tags` | map(string) | `{}` | Added to every taggable resource. |

### Telemetry

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `telemetry` | object | `{}` | `enabled` (bool, `true`), `endpoint` (string, `https://otlp.rokolabs.ai`), `protocol` (`http/protobuf` or `grpc`, default `http/protobuf`), `header_names` (list(string), `["api-key"]`), `deployment_name` (string, default `resource_prefix`, or `name` when that is empty). Header values come from the `telemetry_headers_secret` secret. See [Telemetry](#telemetry). |

### Security gateway

| Input | Type | Default | Purpose |
| --- | --- | --- | --- |
| `security_gateway` | object | `{}` | `platform_hosts` (list(string), `[]`). See [Security gateway](#security-gateway). |

## Appendix D: `modules/azure` outputs

The names match `modules/aws` wherever the thing behind them matches, so a caller reads `db_host` and `uploads_bucket` on either cloud.

| Output | Purpose |
| --- | --- |
| `cluster_name` | For `az aks get-credentials` and for CI. |
| `cluster_endpoint`, `cluster_ca_certificate`, `cluster_client_certificate`, `cluster_client_key` | Configure the deployment's own Kubernetes and Helm providers. All four: the AKS kubeconfig authenticates with a client certificate, so the host and the CA alone are not a credential. |
| `resource_group_name` | Resource group holding the deployment. |
| `db_host` | Postgres FQDN. The pod reads the whole URL from Key Vault; this is for a person connecting by hand. |
| `uploads_bucket`, `checkpoints_bucket` | The two Blob containers. |
| `hostname` | The name this deployment serves. |
| `ingress_hostname` | The controller's load balancer IP. On Azure the record is an `A`, not a `CNAME`. The apply waits for it. |
| `preview_domain_record` | The DNS record that leads `preview_domain` to the ingress address, as `{name, type, value}`. Null without one. |
| `preview_domain_tls_secret_id` | The Secret to put the certificate of `preview_domain` into. Null unless `tls_mode` is `provided` and there is a preview domain. |
| `tls_secret_id` | The Secret to drop a certificate into. Null unless `tls_mode` is `provided`. |
| `origin_allowed_cidrs` | The Cloudflare ranges this apply allowed. |
| `platform_version` | The release this module deploys. |
| `root_token` | Sensitive. The token that starts a root session at `/app/root`. The same value is in the secret store. |
| `acr_login_server` | Registry a lane that builds its own images pushes to. Null when `acr_enabled` is false. |
| `aks_control_plane_principal_id` | Principal ID of the AKS control-plane identity, for the client that grants it subnet access itself. |
| `required_role_assignments` | The role assignments `roles_granted_by_client` covers, as `{key, purpose, principal_id, role, scope}` rows: the AKS subnet grant, and on an `rbac` vault the license secret grant. Terraform creates them when the variable is null; the client creates them otherwise. |
| `foundry_account_id` | Foundry account passed to the API for ambient model discovery and testing. |
| `foundry_openai_endpoint`, `foundry_gpt_deployment_name` | Values for configuring a stored Azure OpenAI provider. |
| `telemetry_otlp_endpoint` | In-cluster OTLP/HTTP URL of the telemetry gateway. Null when telemetry is disabled. |
| `telemetry_headers_secret` | `{vault_name, secret_name}` of the Key Vault secret the ingest key goes into. Null when telemetry is disabled. |

## Day two: updates and rollbacks

### Following the latest release

A deployment can follow the newest platform release automatically by pinning the module to `latest` instead of a semver tag.

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws?ref=latest"
  # ... rest of the configuration
}
```

The `latest` tag advances when a new platform release is published. Client pipelines choose when to apply. A reused Terraform working directory must
refresh its cached modules to resolve the moved tag, as described below.

The module's `platform_version` output always states the semver that `latest` resolved to:

```bash
terraform output platform_version  # prints the selected release version
curl https://<deployment>/api/version  # the deployment reports the same version
```

### Pinning to an exact release

To hold a deployment steady at one release, pin to the semver tag:

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws?ref=1.8.1"
  # ... rest of the configuration
}
```

### Rolling back

To roll back to an earlier release, change the `ref` to that semver and apply again:

```hcl
module "roko" {
  source = "git::https://github.com/ROKOLabs/platform-ops.git//platform/deploy/tf/modules/aws?ref=1.8.1"  # rolled back
  # ... rest of the configuration
}

terraform apply
```

The module carries the selected release version and installs the matching Helm
chart and images. Check database migration compatibility before rolling back.
Terraform and Helm do not reverse database migrations.

### Working with latest locally

A checkout with `?ref=latest` caches the resolved module in `.terraform/modules/` after the first apply. A second local run uses the cache without re-resolving the tag. To pick up a moved `latest` tag on a local machine:

```bash
terraform get -update
# or
rm -rf .terraform/modules/
terraform init
```
