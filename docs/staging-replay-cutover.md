# Staging replay and partner demo cutover

The staging tenant stays at `staging2.speedscale.com`. Its inspector named `dev` runs on the AWS dev EKS cluster. The `staging-eks` quality target keeps the staging fixtures and tenant credentials. The existing dev-decoy checks continue to exercise the demo operator version deployed by this repository. The EKS staging checks exercise the operator version installed by the dev infrastructure release.

## Validate the replay target

1. Give the main branch of this repository a dedicated AWS OIDC role with `eks:DescribeCluster` for dev EKS and access to the `banking-ci-staging` fixture namespace. The role needs read access to that namespace's metadata and access to fixture manifests, replay objects, pod logs, exec, and port-forwarding inside the namespace.
2. Create `banking-ci-staging` in dev EKS with label `quality.speedscale.com/owner=demo-infra`. CI clears fixture resources between runs. Set repository variables `STAGING_REPLAY_AWS_CLUSTER_NAME` and `STAGING_REPLAY_AWS_ROLE_ARN` to the cluster name and dedicated role.
3. Dispatch **Daily Quality Replays** on the main branch with target `staging-eks`. Require a successful fixture rollout, CD reports and Cloud and proxymock load reports. Verify the reports select the staging tenant and EKS `dev` inspector, then verify fixture cleanup.
4. Set repository variable `STAGING_REPLAY_CLUSTER` to `staging-eks`. The next scheduled replays and post-deploy replays use EKS. The standing mock refresh continues on dev-decoy. Confirm a scheduled run and verify the deploy matrix skips staging-decoy. Clear the variable to return to the previous route while that cluster still exists.

## Validate the partner destinations

The dev-decoy router receives application telemetry from the banking namespace and DLP-filtered captures from the forwarder. Its capture pipeline drops records outside `banking-app`. The vendor destinations start disabled. Provision the existing dedicated vendor credentials in the destination namespaces and verify each account before enabling its route. Use the partner router manager with `--context do-nyc1-dev-decoy`. For Datadog, also use a dedicated GCS writer, the explicit partner API key, app key and site, and `verify.py --cluster dev-decoy`. Preserve the existing archive bucket.

Generate a fresh synthetic banking request and verify the associated traces and capture evidence in New Relic, Dynatrace and Datadog. Confirm the dev banking route continues to serve, and disable the Datadog route after verification so it does not archive continuous traffic.

## Verify retirement

Retire the DigitalOcean cluster after the scheduled replay and all three partner checks pass. Verify the replacement Grafana and Jaeger routes used for demos. Preserve any needed demo data and object storage, remove DNS records pointing to the old gateway, and verify the cluster, workers and load balancer are gone. Verify the dev demo and the next staging workflow after removal.
