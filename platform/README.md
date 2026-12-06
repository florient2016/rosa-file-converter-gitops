# Plateforme (une fois par cluster)

Ces opérateurs sont **partagés** par dev, uat et prod quand ils tournent sur le même cluster.
Ils vivent dans les namespaces standards de Red Hat (`openshift-gitops-operator`,
`openshift-operators`, `openshift-keda`, `cert-manager-operator`), donc ils ne portent
pas de nom d'environnement. Tout ce qui appartient à un environnement commence par
`dev-`, `uat-` ou `prod-`.

Installés par `scripts/05-platform.sh` :

| Opérateur | Rôle dans le lab |
|---|---|
| Red Hat OpenShift GitOps (Argo CD) | déploie `deploy/` depuis Git dans chaque environnement |
| Red Hat OpenShift Pipelines (Tekton) | pipeline CI de dev (build, tests, scan, push ECR) |
| Custom Metrics Autoscaler (KEDA) | nombre de workers selon la longueur de la file SQS |
| cert-manager Operator for Red Hat OpenShift | certificats Let's Encrypt pour le domaine public |
