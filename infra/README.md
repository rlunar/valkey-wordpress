# AWS deployment (CDK + k3s, three zones)

WordPress, MariaDB Galera, a Valkey cluster and RustFS as plain Kubernetes workloads on **k3s**, on three EC2 instances in three availability zones, served only through CloudFront. Everything that runs is open source; AWS supplies the VMs, network, NLB, edge, secrets store, registry and backups.

```
viewer ─HTTPS─> CloudFront + WAF ─VPC origin─> internal NLB :8080 (cross-zone off)
                                                 │
            ┌────────────────────────────────────┼────────────────────────────────────┐
     node a (zone 1, 10.0.4.10)         node b (zone 2, 10.0.8.10)          node c (zone 3, 10.0.12.10)
     k3s server + embedded etcd         k3s server + embedded etcd          k3s server + embedded etcd
     wordpress-a  OpenResty + PHP-FPM   wordpress-b                         wordpress-c
     mariadb-N    Galera member         mariadb-N                           mariadb-N
     rustfs-N     one drive (EC 2+1)    rustfs-N                            rustfs-N
     valkey-a-0 1 2  (shards 0 1 2)     valkey-b-0 1 2                      valkey-c-0 1 2
     /data: encrypted EBS, local-path   /data                               /data
```

- **WordPress** runs in every zone. Each copy reads Valkey with `az_affinity_replicas_and_primary` and its own zone ID, so cache reads stay in the zone. The Service uses `externalTrafficPolicy: Local` and the NLB has cross-zone balancing off, so a request stays in the zone it enters.
- **No shared filesystem.** Code is in the image. Config is in ConfigMaps and Secrets, which etcd replicates to all three servers. Uploads (S3-Uploads) and static assets (synced per image version) live in the RustFS bucket, which stays private: OpenResty signs reads with a read-only user (SigV4, `docker/aws/wpv_s3.lua`). Static assets fall back to the image's own files.
- **MariaDB Galera** (mariadb-operator, 3 members, TLS required, encrypted state transfer). WordPress writes through `mariadb-primary`. The operator recovers the cluster when every member went down.
- **Valkey cluster:** 3 shards with 1 primary and 2 replicas each, and one node of every shard in every zone. A primary failure fails over within the shard. `valkey-reconcile` (a CronJob every minute) bootstraps the cluster, re-attaches restarted nodes as replicas, and forgets dead node IDs.
- **RustFS:** 3 nodes, one drive per node, erasure coding with 2 data and 1 parity shard. Reads and writes continue with one zone down.

Nodes talk to each other only through the node security group, on 6443/tcp (API and supervisor), 2379-2380/tcp (etcd), 10250/tcp (kubelet) and 51820/udp (flannel over **WireGuard**, so pod traffic between zones is encrypted).

| Piece | Where |
|---|---|
| Kubernetes manifests | `../k8s/base` (portable), `../k8s/overlays/aws`, `../k8s/platform` (mariadb-operator, pinned Helm chart) |
| Images | `../docker/aws/Dockerfile` (`php`, `web`), built for ARM64 by CDK and pushed to the CDK asset ECR repository |
| Node bootstrap | User data holds only `assets/wpv-boot.sh`. On every boot it downloads the current `assets/` from S3 and runs `k3s-host.sh`: mount `/data`, install the pinned k3s, join a running peer (node a starts the cluster only when no peer answers). Script changes never replace an instance |
| Apply | `assets/wpv-apply.sh` on node a: Secrets Manager → Kubernetes Secrets (`k8s/scripts/apply-secrets.sh`), mariadb-operator, `kubectl apply -k`, then waits for Galera, RustFS, Valkey, the static sync, the install and WordPress |
| Infrastructure | `lib/edge-stack.ts` (WAF, us-east-1), `lib/wordpress-stack.ts` |
| Local test | `../k8s/local/k3s-lab.sh` (three k3s containers, zones az-a/b/c) with `../k8s/overlays/local` |

## Deploy

```bash
cd infra
./deploy.sh                          # profile credentials -> diff -> confirm -> cdk deploy -> apply via SSM
./deploy.sh -y                       # same, without prompts: auto-confirms bootstrap and deploy, CDK --require-approval never
./deploy.sh apply                    # wait for the three nodes, re-apply secrets and manifests
./deploy.sh az-bench                 # GET latency from zone slot b: shard primaries vs same-zone nodes
./deploy.sh kubectl -n wordpress get pods -o wide
./deploy.sh shell [a|b|c]            # Session Manager shell on a node
./deploy.sh headlamp [a|b|c] [--admin]  # Headlamp GUI over an SSM port-forward (1-hour token; read-only unless --admin)
./deploy.sh valkey-admin [a|b|c]       # Valkey Admin GUI on 127.0.0.1:8081 (same Valkey password as WordPress)
./deploy.sh password                 # WordPress admin password (user "admin")
./deploy.sh check                    # http -> 403; https -> 200 from an allowed IP
```

The script prompts for account, region, AWS CLI profile, admin email and allowed CIDRs (IPv4 or IPv6; a bare IPv6 address becomes its /64) and can save them to `infra/.env` (gitignored).

## Security posture

| Control | How |
|---|---|
| No port 80 | CloudFront viewer policy `https-only` (HTTP gets 403). Nodes expose WordPress on 8080 through k3s ServiceLB; Traefik is disabled |
| No public origin | Nodes and the NLB are in private subnets. The NLB security group admits only TCP 8080 from the CloudFront VPC origin service group; the node group admits 8080 only from the NLB group |
| Not public by default | WAF default action `Block`; only `allowedCidrs` (IPv4 and IPv6 sets) pass |
| WAF | IP reputation, Common, Known bad inputs, SQLi, PHP, WordPress managed rules, 1000 req/5 min/IP. Logs with `cookie`/`authorization` redacted |
| No public buckets | The RustFS bucket has no anonymous access (anonymous GET → 403); WordPress writes with a user scoped to `uploads/*` and `static/*`, OpenResty reads with a GET-only user. The S3 access-log bucket has all four Block Public Access settings |
| Nodes | IMDSv2 only with **hop limit 1** (pods cannot reach instance credentials), no SSH or key pair, Session Manager only, pinned and SHA-256-verified k3s, install script and ECR credential provider |
| Kubernetes | Secrets encrypted at rest; Pod Security `baseline` enforced, `restricted` warned; default-deny NetworkPolicy with explicit allows per datastore (only WordPress and each store's own peers and admin Jobs); no service account tokens mounted; `RuntimeDefault` seccomp |
| In transit | WireGuard between nodes; TLS to MariaDB (required) and Valkey (client, replication and cluster bus); Galera state transfer over TLS. Valkey uses a private CA (`valkey-tls` `ca.crt`); WordPress and Valkey Admin verify against it. MariaDB's certificates are not verified by WordPress |
| Secrets | Generated in Secrets Manager; `wpv-apply` writes them to tmpfs and into Kubernetes Secrets |
| Data safety | Every store keeps a copy in each zone. Daily AWS Backup of the three nodes (35 days). The data volume goes with its instance: a replaced node is rebuilt from its peers |

Trade-offs:

- One NAT gateway (zone 1): image pulls and AWS API calls from zones 2 and 3 go through it, so losing zone 1 stops new image pulls until it is back. Running pods keep serving.
- Two zones must be up for etcd, Galera and RustFS quorum. With one zone down everything keeps working; with two down the site stops.
- Internal certificates come from private CAs. Valkey clients verify theirs; MariaDB's are not verified by WordPress.

## Replacing a node

A replaced instance registers as a new node (`wpv-<slot>-<instance id>`). The next `./deploy.sh apply` deletes the old node object (k3s then removes its etcd member) and the local volumes pinned to it. The Galera member then re-syncs from a peer, the RustFS drive heals, and the Valkey nodes rejoin as replicas.

## Switching from the two-node design

The first deploy of this version replaces both previous instances and the single-instance VPC origin with three nodes and an NLB. The old data volume is snapshotted when CloudFormation removes it. WordPress starts as a fresh install. The CloudFront domain stays the same.

## Cost (us-west-2, on-demand, rough)

3 × c8g.large ~$174 (2 vCPU, 4 GiB each), NAT gateway ~$33, NLB ~$20, EBS 210 GB ~$17, WAF ~$12, KMS $1, plus CloudFront, backups, logs and cross-zone transfer (Galera and RustFS replication): about **$270/month** idle. Override the size with `-c hostInstanceType=...` (any ARM64 type).
