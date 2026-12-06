# Lab 2 ROSA : CI/CD GitOps et haute disponibilité du convertisseur de fichiers

Suite du lab 1 (convertisseur de fichiers sur **ROSA HCP** avec RDS, S3, ECR et Grafana).
L'application passe « en production » pour une équipe : elle doit **se déployer toute seule à
chaque commit**, **encaisser la charge** et **survivre à une panne**, dans **trois environnements :
`dev`, `uat` et `prod`**.

Article complet (pas à pas, avec les explications) : [docs/article-fr.md](docs/article-fr.md).
Que faire quand une alerte sonne : [docs/runbook.md](docs/runbook.md).

## Les noms : l'environnement partout

Il n'y a plus de préfixe de lab. **Chaque nom commence par le nom de l'environnement** :

| Ressource | dev | uat | prod |
|---|---|---|---|
| Bucket d'état Terraform | `dev-tfstate-<compte>-<région>` | `uat-tfstate-…` | `prod-tfstate-…` |
| Clé d'état | `dev/10-infra/terraform.tfstate` | `uat/…` | `prod/…` |
| Base RDS | `dev-infra-postgres` | `uat-infra-postgres` | `prod-infra-postgres` (Multi-AZ) |
| Bucket des fichiers | `dev-infra-appdata-<compte>` | `uat-infra-appdata-…` | `prod-infra-appdata-…` |
| Files SQS | `dev-infra-conversions` (+ `-dlq`) | `uat-infra-conversions` | `prod-infra-conversions` |
| Dépôt ECR | `dev/file-converter` | `uat/file-converter` | `prod/file-converter` |
| Rôles IAM | `dev-cd-file-converter-web`, `dev-cd-file-converter-worker`, `dev-cd-pipeline`, `dev-edge-cert-manager`… | `uat-cd-…` | `prod-cd-…` |
| Namespaces | `dev-app`, `dev-monitoring`, `dev-cicd` | `uat-app`, `uat-monitoring` | `prod-app`, `prod-monitoring` |
| Argo CD | projet `dev`, applications `dev-app`, `dev-monitoring`, `dev-cicd` | `uat`, `uat-app`… | `prod`, `prod-app`… |
| Adresse publique | `file-converter-dev.<domaine>` | `file-converter-uat.<domaine>` | `file-converter-prod.<domaine>` (modifiable) |

Tags AWS sur tout : `Environment=<env>`, `Application=file-converter`, `Stack=<env>-infra | <env>-cd | <env>-edge`,
`Owner`, `Cluster`, `ManagedBy`.

Seuls les **opérateurs partagés** du cluster (Argo CD, Tekton, KEDA, cert-manager) n'ont pas de nom
d'environnement : ils sont installés une fois par cluster, dans les namespaces standards de Red Hat.

## Ce qui change par rapport au lab 1

| Lab 1 | Lab 2 |
|---|---|
| Build à la main (`30-cd.sh`), déploiement avec Ansible | **Pipeline Tekton** (tests, build, scan, push) + **Argo CD** qui déploie ce qui est dans Git |
| Un seul environnement | **dev, uat, prod**, mêmes manifestes, valeurs différentes (overlays Kustomize) |
| Conversion synchrone dans le pod web | **File SQS** + **workers** séparés, nombre ajusté par **KEDA** (0 à N) |
| 1 pod (volume EBS ReadWriteOnce) | Pods sans état : **plusieurs pods web** répartis sur les zones, HPA, PDB |
| RDS simple, 1 jour de sauvegarde | **RDS Multi-AZ** en prod, 7 jours de sauvegarde, **test de restauration** scripté |
| Adresse `*.apps` du cluster | **Vrai domaine** Route 53 + certificat **Let's Encrypt** (cert-manager) |
| Un tableau Grafana | Grafana par environnement + **alertes Prometheus** + **runbook** |

## Architecture

```mermaid
flowchart LR
  DEV[Développeur] -- git push --> GH[(GitHub)]
  GH -- webhook --> EL
  subgraph ROSA["Cluster ROSA HCP"]
    subgraph CICD["dev-cicd"]
      EL[EventListener] --> PR["Pipeline Tekton<br/>tests, build, scan, push"]
    end
    ARGO["Argo CD<br/>openshift-gitops"]
    subgraph APP["&lt;env&gt;-app"]
      WEB["file-converter-web<br/>2 à N pods (HPA)"]
      WK["file-converter-worker<br/>0 à N pods (KEDA)"]
    end
    MON["&lt;env&gt;-monitoring<br/>Grafana"]
  end
  PR -- push image --> ECR[(ECR dev/file-converter)]
  PR -- "nouveau tag (commit)" --> GH
  GH -- lit --> ARGO
  ARGO -- applique --> APP
  ARGO -- applique --> MON
  USER[Utilisateur] -- HTTPS file-converter-env.domaine --> WEB
  WEB -- uploads/ --> S3[(S3 env-infra-appdata)]
  WEB -- message --> SQS[[SQS env-infra-conversions]]
  SQS -- 3 échecs --> DLQ[[DLQ]]
  WK -- reçoit --> SQS
  WK -- converted/ --> S3
  WEB & WK -- TLS --> RDS[(RDS env-infra-postgres<br/>Multi-AZ en prod)]
```

Promotion : `dev` est construit par la CI. `uat` et `prod` reçoivent **la même image** (copiée d'un dépôt ECR à l'autre)
avec `scripts/60-promote.sh`. Pour `prod`, la promotion passe par une **pull request** et une synchronisation manuelle.

## Prérequis

- Un cluster **ROSA HCP** prêt (le même pour les trois environnements, ou un cluster par environnement :
  `CLUSTER_NAME` dans `config/<env>.env`). Comptez au moins 3 nœuds `m5.xlarge` pour faire tourner les trois.
- `aws` (v2), `rosa`, `oc` (connecté en cluster-admin), `terraform` ≥ 1.10, `jq`, `git`, `openssl`, `python3`,
  et `skopeo` (ou `podman`/`docker`) pour la promotion. `./scripts/install-prereqs.sh` installe ce qui manque (Linux ou WSL2 ;
  sous Windows, travaillez dans Ubuntu WSL2 comme au lab 1).
- **Votre propre dépôt GitHub** contenant ce lab (Argo CD lit Git, la CI y écrit le nouveau tag), et un
  token GitHub (fine-grained, « Contents: read and write » sur ce dépôt).
- Facultatif : une **zone Route 53 publique** (ex. `example.com`) pour le vrai domaine et le certificat.

## Pas à pas

```bash
# 0. Votre dépôt : poussez ce dossier sur GitHub (dépôt privé conseillé)
git init && git add -A && git commit -m "file-converter: CI/CD GitOps" && git branch -M main
git remote add origin https://github.com/<votre-compte>/rosa-file-converter-gitops.git && git push -u origin main

# 1. Configuration (fichiers ignorés par Git)
cp config/common.env.example config/common.env      # région, cluster, dépôt Git, domaine
for e in dev uat prod; do cp config/$e.env.example config/$e.env; done

# 2. Une fois par cluster : opérateurs partagés (GitOps, Pipelines, KEDA, cert-manager)
./scripts/05-platform.sh dev

# 3. Environnement dev
./scripts/00-check-prereqs.sh dev
./scripts/20-infra.sh dev plan && ./scripts/20-infra.sh dev     # RDS, S3, SQS, bastion (~10 min)
./scripts/30-cd.sh dev                                          # ECR dev/file-converter, rôles IAM
./scripts/35-edge.sh dev                                        # DNS + rôle cert-manager (si BASE_DOMAIN)
./scripts/40-gitops.sh dev       # overlays -> Git, namespaces, secrets CI, Argo CD, 1er build
# -> ajoutez le webhook GitHub affiché par le script
./scripts/50-verify.sh dev       # conversion de bout en bout

# 4. uat puis prod : même chemin, sans CI, puis promotion de l'image testée
./scripts/20-infra.sh uat && ./scripts/30-cd.sh uat && ./scripts/35-edge.sh uat && ./scripts/40-gitops.sh uat
./scripts/60-promote.sh dev uat && ./scripts/50-verify.sh uat
./scripts/20-infra.sh prod && ./scripts/30-cd.sh prod && ./scripts/35-edge.sh prod && ./scripts/40-gitops.sh prod
./scripts/60-promote.sh uat prod   # -> pull request à faire valider et fusionner
./scripts/65-sync.sh prod && ./scripts/50-verify.sh prod
```

Ensuite, le quotidien : vous modifiez le code, `git push`, et 10 à 15 minutes plus tard la nouvelle version
tourne en dev. Quand elle vous convient : `60-promote.sh dev uat`, puis `60-promote.sh uat prod`.

## Exercices de production

```bash
./scripts/70-ha-test.sh uat pods        # supprime un pod web et un worker pendant qu'une sonde appelle l'appli
./scripts/70-ha-test.sh uat load 50     # 50 conversions d'un coup : KEDA ajoute des workers
./scripts/70-ha-test.sh prod failover   # bascule Multi-AZ de RDS, mesure l'impact
./scripts/75-restore-test.sh prod 15    # restaure la base d'il y a 15 min dans une copie, compte les lignes, supprime la copie
```

## Tout détruire

Un environnement à la fois, sans toucher aux autres :

```bash
./scripts/99-destroy.sh dev                  # applications Argo CD, namespaces, puis Terraform 30, 20, 10
./scripts/99-destroy.sh uat --purge-state    # + le bucket d'état de uat
./scripts/99-destroy.sh prod                 # lève la protection de la base, GARDE un snapshot final
./scripts/check-leftovers.sh prod            # ce qui existe encore vraiment
```

Les opérateurs partagés restent installés (désinstallation depuis la console OperatorHub si besoin).
Attention : `ATTACH_ECR_PULL="true"` n'est mis que sur dev (le rôle des nœuds est partagé) ; si vous détruisez dev
en gardant uat/prod sur le même cluster, passez `ATTACH_ECR_PULL="true"` dans `config/uat.env` et relancez `30-cd.sh uat`.

## Organisation du dépôt

```
app/                         web (app.py), worker (worker.py), common.py, jobs.py, converters.py, tests/
config/                      common.env + dev.env / uat.env / prod.env (seuls fichiers à modifier)
terraform/00-bootstrap       bucket d'état d'un environnement (workspace local par environnement)
terraform/10-infra           RDS, S3, SQS + DLQ, sous-réseaux base, bastion SSM
terraform/20-cd              ECR <env>/file-converter, rôles IAM des pods et du pipeline
terraform/30-edge            enregistrement Route 53 + rôle cert-manager
platform/                    opérateurs partagés (une fois par cluster)
deploy/app/base              Deployments web et worker, HPA, ScaledObject KEDA, PDB, NetworkPolicies, alertes
deploy/app/components        custom-domain : Ingress + Issuer Let's Encrypt
deploy/app/overlays/<env>    GÉNÉRÉ par scripts/render-overlays.sh (valeurs Terraform + config/<env>.env)
deploy/monitoring            Grafana par environnement (Thanos + CloudWatch)
deploy/cicd                  pipeline Tekton, tâches, déclencheur GitHub
scripts/                     00 à 99, lint.sh (tous les contrôles sans AWS), fixtures/ (fausses sorties pour lint)
docs/                        article-fr.md, runbook.md
```

## Ce qui a été vérifié, et ce qui ne l'a pas été

Vérifié sans compte AWS (`./scripts/lint.sh`) : `terraform fmt` et `terraform validate` des 4 stacks
(provider AWS 6.x), `shellcheck` de tous les scripts, `yamllint`, `ruff` et 17 tests unitaires Python,
rendu des overlays des 3 environnements avec de fausses sorties Terraform, `kustomize build` et validation
des objets avec `kubeconform` (schémas Kubernetes et CRD : KEDA, cert-manager, Grafana, Argo CD, Prometheus).
L'application web a été démarrée localement (pages et validations sans AWS).

**Pas encore exécuté sur un vrai compte AWS et un vrai cluster ROSA** : création des ressources, pipeline Tekton,
synchronisation Argo CD, mise à l'échelle KEDA, certificats Let's Encrypt, bascule RDS. Les schémas Tekton et Route
ne sont pas dans le catalogue de kubeconform : ils n'ont été relus qu'à la main. Faites d'abord tourner `dev`, puis
signalez ce qui coince.

## Raccourcis de lab à changer pour la vraie production

- Les trois environnements sur un même cluster et un même compte : en vrai, un compte AWS (et souvent un cluster) par environnement.
- Grafana fait confiance au certificat de Thanos avec `tlsSkipVerify`.
- L'opérateur Grafana (catalogue communautaire) est installé dans chaque namespace `<env>-monitoring`.
- Scan ECR « basique » : pour la production, activez le scan amélioré (Amazon Inspector) et signez les images.
- Pas d'authentification sur l'application (à ajouter : OAuth proxy, SSO de l'entreprise).
