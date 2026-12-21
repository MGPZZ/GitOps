# GitOps Repository
GitOps repository managing Kubernetes manifests, Helm charts, and ArgoCD application deployments.

The bank application serves requests directly:

```text
Route53 -> ALB (Gateway / HTTPRoute) -> mak-app-active:80 -> frontend:8080
  -> backend ClusterIP Services:8080 -> PostgreSQL
```

Redis waiting rooms, worker sidecars, and Redis queue autoscalers are removed.
ALB target groups check `/ready` on port 8080. Frontend predictive scaling remains
disabled by default.

Rebuild and publish container images from the App repository, then deploy via the
Argo CD App of Apps root manifest (`argocd/root-dev.yaml` or `argocd/root-dev-test.yaml`) on
the `main` branch. Waiting room deployments and Karpenter `waiting` nodes are
toggled cleanly via `environments/<env>/cluster.yaml` (`features.waitingRoom`),
while Secrets/SSM values are synchronized day-1 by External Secrets Operator (ESO).

