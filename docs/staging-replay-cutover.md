# Staging replay cutover

The staging tenant stays at `staging2.speedscale.com`. Its inspector named `dev` runs on the AWS dev EKS cluster. The `staging-eks` quality target keeps the staging fixtures and tenant credentials. The existing dev-decoy checks continue to exercise the demo operator version deployed by this repository. The EKS staging checks exercise the operator version installed by the dev infrastructure release.

## Validate the replay target

1. Give the main branch of this repository a dedicated AWS OIDC role with `eks:DescribeCluster` for dev EKS and access to the `banking-ci-staging` fixture namespace. The role needs read access to that namespace's metadata and access to fixture manifests, replay objects, pod logs, exec, and port-forwarding inside the namespace.
2. Create `banking-ci-staging` in dev EKS with label `quality.speedscale.com/owner=demo-infra`. CI clears fixture resources between runs. Set repository variables `STAGING_REPLAY_AWS_CLUSTER_NAME` and `STAGING_REPLAY_AWS_ROLE_ARN` to the cluster name and dedicated role.
3. Dispatch **Daily Quality Replays** on the main branch with target `staging-eks`. Require a successful fixture rollout, CD reports and Cloud and proxymock load reports. Verify the reports select the staging tenant and EKS `dev` inspector, then verify fixture cleanup.
4. Set repository variable `STAGING_REPLAY_CLUSTER` to `staging-eks`. The next scheduled replays and post-deploy replays use EKS. The standing mock refresh continues on dev-decoy. Confirm a scheduled run and verify the deploy matrix skips staging-decoy. Clear the variable to return to the previous route while that cluster still exists.

## Verify retirement

The BYOC integrations are historical examples. Preserve their source and any required archived captures.

Retire the DigitalOcean cluster after the full staging workflow and a scheduled replay pass on EKS. Preserve any needed demo data and object storage, remove DNS records pointing to the old gateway, and verify the cluster, workers and load balancer are gone. Verify the next staging workflow after removal.
