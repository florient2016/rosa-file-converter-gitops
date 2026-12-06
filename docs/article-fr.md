---
title: "ROSA en production, partie 2 : CI/CD GitOps et haute disponibilité (dev, uat, prod)"
description: "Le convertisseur de fichiers du lab 1 passe en production : pipeline Tekton, déploiement Argo CD sur trois environnements, file SQS et workers mis à l'échelle par KEDA, RDS Multi-AZ, vrai domaine avec certificat, alertes et runbook."
tags: [rosa, openshift, aws, terraform, tekton, argocd, gitops, keda, sqs, rds, cert-manager, route53]
---

# ROSA en production, partie 2 : CI/CD GitOps et haute disponibilité

*Labs ROSA Production, partie 2*

Dans la partie 1, on a déployé sur **ROSA HCP** un convertisseur de fichiers (PDF vers Word, Word vers PDF,
Excel, images…) qui s'appuie sur RDS, S3, ECR et Grafana. Tout marchait, mais à la main : on construisait l'image sur
son PC, on lançait Ansible, et l'application tournait dans **un seul pod**.

Aujourd'hui une équipe veut s'en servir pour de vrai. Trois exigences :

1. **Se déployer toute seule à chaque commit**, avec des tests et un contrôle de sécurité, sans que personne ne lance de commande.
2. **Encaisser la charge** : 50 personnes qui convertissent des PowerPoint en même temps ne doivent pas faire tomber le service.
3. **Survivre à une panne** : la perte d'un pod, d'un nœud, d'une zone ou de la base principale ne doit pas couper le service.

Et une règle d'organisation : trois environnements, **`dev`, `uat` et `prod`**, avec la même application et les mêmes manifestes,
mais des tailles et des protections différentes. **Le nom de l'environnement est le préfixe de tout** : `dev-infra-postgres`,
`prod/file-converter`, `uat-app`… Plus de préfixe de lab.

---

## Sommaire

1. [Ce qu'on construit](#1-ce-quon-construit)
2. [Les noms : l'environnement partout](#2-les-noms--lenvironnement-partout)
3. [L'application devient asynchrone](#3-lapplication-devient-asynchrone)
4. [Terraform : un état par environnement](#4-terraform--un-état-par-environnement)
5. [La plateforme : quatre opérateurs partagés](#5-la-plateforme--quatre-opérateurs-partagés)
6. [GitOps avec Argo CD](#6-gitops-avec-argo-cd)
7. [Le pipeline CI avec Tekton](#7-le-pipeline-ci-avec-tekton)
8. [Promouvoir de dev à uat puis prod](#8-promouvoir-de-dev-à-uat-puis-prod)
9. [La haute disponibilité, couche par couche](#9-la-haute-disponibilité-couche-par-couche)
10. [Les workers qui suivent la charge : KEDA](#10-les-workers-qui-suivent-la-charge--keda)
11. [Un vrai domaine et un vrai certificat](#11-un-vrai-domaine-et-un-vrai-certificat)
12. [Sauvegardes et test de restauration](#12-sauvegardes-et-test-de-restauration)
13. [Alertes, Grafana et runbook](#13-alertes-grafana-et-runbook)
14. [Les exercices de panne](#14-les-exercices-de-panne)
15. [Tout détruire, un environnement à la fois](#15-tout-détruire-un-environnement-à-la-fois)
16. [Ce qui a été vérifié](#16-ce-qui-a-été-vérifié)
17. [Conclusion](#17-conclusion)

---

## 1. Ce qu'on construit

```mermaid
flowchart LR
  DEV[Développeur] -- git push --> GH[(GitHub)]
  GH -- webhook --> PIPE["Tekton (dev-cicd)<br/>tests, build, scan"]
  PIPE -- image --> ECRD[(ECR dev/file-converter)]
  PIPE -- "nouveau tag" --> GH
  GH --> ARGO[Argo CD]
  ARGO --> D["dev-app"]
  ARGO --> U["uat-app"]
  ARGO -- "sync manuel" --> P["prod-app"]
  ECRD -- "60-promote.sh" --> ECRU[(ECR uat/...)]
  ECRU -- "60-promote.sh" --> ECRP[(ECR prod/...)]
```

Le chemin d'un changement de code :

1. Vous poussez un commit sur `main`.
2. GitHub appelle un **webhook** : le pipeline **Tekton** démarre dans `dev-cicd`.
3. Il lance les **tests unitaires**, construit l'image avec **buildah**, la pousse dans **ECR `dev/file-converter`**,
   attend le **scan de vulnérabilités** d'ECR et s'arrête s'il trouve des failles critiques.
4. Si tout va bien, il **écrit le nouveau tag dans Git** (fichier `deploy/app/overlays/dev/kustomization.yaml`).
5. **Argo CD** voit le changement dans Git et met à jour `dev`.
6. Quand dev vous convient, `60-promote.sh dev uat` **copie la même image** dans ECR `uat/file-converter` et écrit le tag
   dans l'overlay de uat. Argo CD déploie uat.
7. `60-promote.sh uat prod` fait pareil mais sur une **branche** : il faut une **pull request** relue, puis une
   **synchronisation manuelle** de prod.

Le principe central : **Git est la seule vérité**. Ce qui tourne dans un environnement, c'est ce qui est écrit dans
son dossier `deploy/*/overlays/<env>/`. Pour savoir ce qui est en production, on lit Git. Pour revenir en arrière,
on fait un `git revert`.

## 2. Les noms : l'environnement partout

Toute ressource porte le nom de son environnement au début. Les scripts prennent l'environnement en premier argument
(`./scripts/20-infra.sh prod`), et Terraform refuse toute autre valeur que `dev`, `uat` ou `prod` :

```hcl
variable "environment" {
  type = string
  validation {
    condition     = contains(["dev", "uat", "prod"], var.environment)
    error_message = "environment must be dev, uat or prod."
  }
}

locals {
  name_prefix = "${var.environment}-infra"   # dev-infra-postgres, prod-infra-conversions...
}
```

| Ressource | Exemple en prod |
|---|---|
| Bucket d'état Terraform | `prod-tfstate-<compte>-<région>`, clés `prod/10-infra/terraform.tfstate`… |
| Base de données | `prod-infra-postgres` |
| Files SQS | `prod-infra-conversions`, `prod-infra-conversions-dlq` |
| Dépôt ECR | `prod/file-converter` |
| Rôles IAM | `prod-cd-file-converter-web`, `prod-cd-file-converter-worker`, `prod-edge-cert-manager` |
| Namespaces | `prod-app`, `prod-monitoring` |
| Argo CD | projet `prod`, applications `prod-app` et `prod-monitoring` |

Pourquoi **un bucket d'état par environnement** et pas un seul ? Parce qu'en vraie production, chaque environnement vit
souvent dans **son propre compte AWS**. Avec un bucket par environnement, le jour où vous séparez les comptes, rien ne change
dans le code. Et une erreur de manipulation sur l'état de dev ne peut pas toucher celui de prod.

Les tags suivent la même logique : `Environment=prod`, `Application=file-converter`, `Stack=prod-infra`, `Owner`, `Cluster`,
`ManagedBy`. Avec deux tags, on retrouve (et on facture) tout ce qui appartient à un environnement.

La configuration suit aussi ce découpage :

```
config/common.env      région, cluster, dépôt Git, domaine : commun aux trois
config/dev.env         petites tailles, pas de Multi-AZ, CI activée, synchro automatique
config/uat.env         2 pods web, 1 worker minimum, image promue depuis dev
config/prod.env        Multi-AZ, 7 jours de sauvegarde, protection contre la suppression, synchro manuelle
```

Extrait de `config/prod.env` :

```bash
export DB_INSTANCE_CLASS="db.t4g.small"
export DB_MULTI_AZ="true"
export DB_BACKUP_RETENTION_DAYS="7"
export DB_DELETION_PROTECTION="true"
export DB_FINAL_SNAPSHOT="true"
export ARGOCD_AUTO_SYNC="false"      # un humain valide chaque mise en production
export WEB_REPLICAS_MIN="3"
export WORKER_REPLICAS_MIN="2"
export WORKER_REPLICAS_MAX="10"
```

## 3. L'application devient asynchrone

Dans le lab 1, le pod web faisait tout : il recevait le fichier, lançait LibreOffice, et le navigateur attendait la fin
(jusqu'à 3 minutes). Deux problèmes pour la production :

- **Une conversion lourde bloque le serveur web.** Dix PowerPoint en même temps, et la page d'accueil ne répond plus.
- **Le volume EBS « ReadWriteOnce »** ne peut être monté que sur un nœud à la fois. Donc **un seul pod**. Donc aucune
  haute disponibilité.

La solution classique : **séparer l'accueil du travail** avec une **file d'attente**.

```mermaid
sequenceDiagram
  participant N as Navigateur
  participant W as Web (2 à N pods)
  participant S3
  participant DB as RDS
  participant Q as SQS
  participant K as Worker (0 à N pods)
  N->>W: POST /convert (fichier, format)
  W->>S3: uploads/<id>/fichier
  W->>DB: ligne "queued"
  W->>Q: message {id, format...}
  W-->>N: 202 Accepted + /conversions/<id>
  loop toutes les 1 à 3 s
    N->>W: GET /conversions/<id>
  end
  K->>Q: ReceiveMessage (attente 20 s)
  K->>DB: "running"
  K->>S3: télécharge l'original
  K->>K: LibreOffice / pdf2docx / Pillow
  K->>S3: converted/<id>/résultat
  K->>DB: "done"
  K->>Q: DeleteMessage
```

Le même conteneur sert aux deux rôles : `gunicorn app:app` pour le web, `python worker.py` pour les workers.

### Le front web

Il ne convertit plus rien. Il envoie le fichier **directement dans S3** (sans l'écrire sur le disque du pod), crée la ligne
en base, puis envoie le message. L'ordre compte : **la ligne existe avant le message**, sinon un worker rapide pourrait
recevoir un message pour une conversion qu'il ne trouve pas encore.

```python
s3.upload_fileobj(upload.stream, os.environ["S3_BUCKET"], key_in, ExtraArgs={...})
with common.db_conn() as conn:
    conn.execute("INSERT INTO conversions (...) VALUES (..., 'queued', ...)")
common.client("sqs").send_message(QueueUrl=os.environ["QUEUE_URL"],
                                  MessageBody=build_message(conv_id, key_in, source, target, original_name))
return jsonify(row_to_dict(row)), 202
```

Le navigateur reçoit `202 Accepted` tout de suite et suit l'état (`queued`, `running`, `done`, `failed`). La page affiche
aussi un badge `dev`, `uat` ou `prod` et la version de l'image : on sait toujours où on est.

### Le worker

Sa boucle est simple, mais chaque détail compte en production :

- **Long polling** : `ReceiveMessage` attend jusqu'à 20 s qu'un message arrive. Pas de boucle qui tourne à vide, peu de requêtes facturées.
- **Visibilité prolongée** : quand un worker prend un message, SQS le cache aux autres pendant 300 s. Pour une conversion
  longue, un petit thread repousse ce délai régulièrement, pour qu'un deuxième worker ne fasse pas le même travail.
- **Suppression seulement à la fin** : le message est supprimé une fois le résultat **dans S3 et en base**. Si le pod meurt
  au milieu, SQS redonne le message à un autre worker.
- **File des messages morts (DLQ)** : après 3 échecs, SQS déplace le message dans `<env>-infra-conversions-dlq`.
  Rien n'est perdu, et une alerte prévient un humain.
- **Arrêt propre** : à la réception de `SIGTERM` (nouvelle version, réduction du nombre de workers, nœud vidé), le worker
  ne prend plus de message et **termine sa conversion en cours** avant de sortir. Le Deployment lui laisse 200 s.
- **Doublons gérés** : si un message revient pour une conversion déjà `done` (pod tué entre la mise à jour de la base et
  la suppression du message), le worker l'ignore.

```python
extender = VisibilityExtender(sqs, queue_url, receipt)
extender.start()
try:
    result = handle(job, receive_count)
except Exception:
    # Non supprimé : SQS le redonnera, puis le mettra en DLQ après MAX_RECEIVES essais.
    continue
finally:
    extender.done.set()
sqs.delete_message(QueueUrl=queue_url, ReceiptHandle=receipt)
```

Le message lui-même est validé par un petit module sans dépendance AWS (`jobs.py`), couvert par les tests unitaires :
identifiant au format UUID, conversion autorisée, et chemin S3 obligatoirement sous `uploads/<id>/` (un message forgé ne
peut pas faire lire n'importe quel fichier du bucket).

### Adieu le volume EBS

Le dossier de travail devient un `emptyDir` (disque temporaire du pod), et le journal d'audit part dans la **sortie standard**
en JSON, une ligne par événement. Plus rien n'empêche de lancer plusieurs pods. Bonus : les deux conteneurs tournent avec un
**système de fichiers en lecture seule** (`readOnlyRootFilesystem: true`), seuls `/tmp` et `/work` sont inscriptibles.

### Moindre privilège : deux rôles IAM au lieu d'un

Le web et les workers n'ont pas besoin des mêmes droits, donc ils ont deux rôles :

| Droit | web (`<env>-cd-file-converter-web`) | worker (`<env>-cd-file-converter-worker`) |
|---|---|---|
| S3 `uploads/` | écrire | lire |
| S3 `converted/` | lire (téléchargement) | écrire |
| SQS file principale | `SendMessage` | `ReceiveMessage`, `DeleteMessage`, `ChangeMessageVisibility` |
| SQS DLQ | lire le nombre de messages | rien |
| Secret RDS | lire | lire |

Un pirate qui prendrait le contrôle du front ne pourrait ni supprimer des messages ni écrire de faux résultats.

## 4. Terraform : un état par environnement

Les stacks du lab 1 sont reprises et complétées :

| Stack | Contenu | Clé d'état |
|---|---|---|
| `00-bootstrap` | bucket `<env>-tfstate-…` (état local, un *workspace* par environnement) | local |
| `10-infra` | RDS, S3 (+ cycle de vie), **SQS + DLQ**, sous-réseaux base, bastion | `<env>/10-infra/terraform.tfstate` |
| `20-cd` | ECR `<env>/file-converter`, rôles IAM web, worker, Grafana, **pipeline** | `<env>/20-cd/…` |
| `30-edge` | **Route 53** + rôle IAM **cert-manager** | `<env>/30-edge/…` |

Le verrouillage reste le verrou natif S3 (`use_lockfile = true`, Terraform ≥ 1.10), passé par `scripts/lib.sh` :

```bash
terraform -chdir="${TF_DIR}/${stack}" init -reconfigure \
  -backend-config="bucket=${ENVIRONMENT}-tfstate-${ACCOUNT_ID}-${AWS_REGION}" \
  -backend-config="key=${ENVIRONMENT}/${stack}/terraform.tfstate" \
  -backend-config="use_lockfile=true" ...
```

### Les files SQS

```hcl
resource "aws_sqs_queue" "conversions" {
  name                       = "${local.name_prefix}-conversions"   # dev-infra-conversions
  visibility_timeout_seconds = var.queue_visibility_timeout         # 300 s
  receive_wait_time_seconds  = 20                                    # long polling
  sqs_managed_sse_enabled    = true                                  # chiffrement
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = var.queue_max_receives                     # 3
  })
}
```

Une politique refuse tout accès sans TLS, comme pour les buckets.

### Les fichiers ne restent plus éternellement

Le lab 1 notait la limite : « les fichiers restent dans S3 sans limite de durée ». C'est corrigé par une règle de cycle de vie :
`uploads/` et `converted/` sont supprimés après `FILES_RETENTION_DAYS` jours (3 en dev, 7 en uat, 30 en prod), les anciennes
versions après 7 jours, et les envois multipart abandonnés après 1 jour.

### Une base différente selon l'environnement

```hcl
resource "aws_db_instance" "postgres" {
  identifier              = "${local.name_prefix}-postgres"
  multi_az                = var.db_multi_az               # true en prod
  backup_retention_period = var.db_backup_retention_days  # 1 / 3 / 7 jours
  backup_window           = "02:00-03:00"
  maintenance_window      = "sun:03:30-sun:04:30"
  deletion_protection       = var.db_deletion_protection  # true en prod
  skip_final_snapshot       = !var.db_final_snapshot
  final_snapshot_identifier = var.db_final_snapshot ? "${local.name_prefix}-postgres-${var.db_final_snapshot_suffix}" : null
  apply_immediately         = var.environment != "prod"   # en prod, les changements attendent la fenêtre de maintenance
  ...
}
```

Plusieurs environnements dans le même VPC ont besoin de sous-réseaux de base différents : `pick-db-cidrs.py` choisit deux
`/24` libres, en comptant comme « occupés » les sous-réseaux des autres environnements.

## 5. La plateforme : quatre opérateurs partagés

Certains composants n'existent qu'une fois par cluster. Ils sont installés par `./scripts/05-platform.sh` depuis le dossier
`platform/`, dans les namespaces standards de Red Hat :

| Opérateur | Namespace | Rôle |
|---|---|---|
| Red Hat OpenShift GitOps (Argo CD) | `openshift-gitops-operator`, instance dans `openshift-gitops` | déploie depuis Git |
| Red Hat OpenShift Pipelines (Tekton) | `openshift-operators`, tâches dans `openshift-pipelines` | CI |
| Custom Metrics Autoscaler (KEDA) | `openshift-keda` | nombre de workers selon la file |
| cert-manager Operator for Red Hat OpenShift | `cert-manager-operator`, `cert-manager` | certificats Let's Encrypt |

Ce sont les seuls objets sans nom d'environnement, et c'est voulu : ils n'appartiennent à aucun environnement.
Tout ce qui est propre à un environnement (Issuer de certificats, déclencheurs, ScaledObject…) est dans les namespaces
`<env>-…`.

## 6. GitOps avec Argo CD

### Base et overlays

Les manifestes Kubernetes sont écrits **une seule fois** dans `deploy/app/base/`. Ce qui change d'un environnement à
l'autre est dans un **overlay** Kustomize : `deploy/app/overlays/<env>/`. Cet overlay est **généré** par
`scripts/render-overlays.sh` à partir des sorties Terraform et de `config/<env>.env` :

```yaml
# deploy/app/overlays/prod/kustomization.yaml (extrait)
namespace: prod-app
resources: [../../base]
components: [../../components/custom-domain]
configMapGenerator:
  - name: file-converter
    envs: [params.env]                 # DB_HOST, S3_BUCKET, QUEUE_URL... de prod
images:
  - name: file-converter
    newName: <compte>.dkr.ecr.<région>.amazonaws.com/prod/file-converter
    newTag: "git-3f9c2a1" # ci:image-tag
patches:
  - target: { kind: HorizontalPodAutoscaler, name: file-converter-web }
    patch: |-
      - { op: replace, path: /spec/minReplicas, value: 3 }
  ...
```

Une seule ligne est modifiée par les outils : celle du tag, repérée par le commentaire `# ci:image-tag`. Le pipeline l'écrit
pour dev, `60-promote.sh` pour uat et prod. `render-overlays.sh` la conserve quand il régénère le reste.

Est-ce grave d'avoir des ARN et un numéro de compte dans Git ? Ce ne sont pas des secrets (un ARN seul ne donne aucun accès),
mais gardez le dépôt **privé**. Aucun secret n'y entre : le mot de passe de la base reste dans Secrets Manager, le token GitHub
et le secret du webhook sont créés par le script directement dans OpenShift.

### Les applications Argo CD

`./scripts/40-gitops.sh <env>` crée, pour chaque environnement :

- un **AppProject** `<env>` qui n'a le droit de déployer **que** dans les namespaces `<env>-…`, et **aucun objet à l'échelle
  du cluster**. Une erreur dans l'overlay de dev ne peut pas toucher prod ;
- les **Applications** `<env>-app`, `<env>-monitoring` (et `dev-cicd`).

```yaml
spec:
  project: prod
  source: { repoURL: https://github.com/<votre-compte>/rosa-file-converter-gitops.git, targetRevision: main,
            path: deploy/app/overlays/prod }
  destination: { server: https://kubernetes.default.svc, namespace: prod-app }
  syncPolicy:
    syncOptions: [CreateNamespace=false, ServerSideApply=true]
    # dev et uat seulement :
    automated: { prune: true, selfHeal: true }
```

- `automated` : Argo CD applique tout changement de Git (toutes les 3 minutes environ) ;
- `prune` : ce qui est retiré de Git est supprimé du cluster ;
- `selfHeal` : une modification faite à la main sur le cluster est **annulée**. C'est déroutant au début, puis rassurant :
  le cluster ne dérive jamais de Git.

En **prod**, pas d'`automated` : Argo CD affiche « OutOfSync », et un humain synchronise (`./scripts/65-sync.sh prod`
ou le bouton *Sync* de la console) après avoir fusionné la pull request.

Les namespaces sont créés par le script avec l'étiquette `argocd.argoproj.io/managed-by=openshift-gitops` : c'est elle qui
donne à l'instance Argo CD par défaut le droit d'y travailler.

### Pourquoi le Deployment n'a pas de `replicas`

Si `replicas: 3` est écrit dans Git et que le HPA décide de passer à 5 pods, Argo CD voit une différence et remet 3…
puis le HPA remet 5. Pour éviter ce bras de fer, les Deployments **n'indiquent pas** de nombre de pods : c'est le HPA
(web) et KEDA (workers) qui décident, et l'Application ignore ce champ.

## 7. Le pipeline CI avec Tekton

Le pipeline `file-converter-ci` tourne dans `dev-cicd`. Il utilise deux tâches fournies par OpenShift Pipelines
(`git-clone` et `buildah`, appelées avec le *cluster resolver*) et quatre petites tâches écrites pour le lab.

```mermaid
flowchart LR
  A[fetch-source<br/>git-clone] --> B[unit-tests<br/>ruff + pytest]
  B --> C[ecr-prepare<br/>tag + login ECR]
  C --> D[build-push<br/>buildah]
  D --> E[scan-gate<br/>scan ECR]
  E --> F[update-gitops<br/>tag dans Git]
```

1. **fetch-source** clone le commit exact reçu par le webhook.
2. **unit-tests** lance `ruff` et `pytest` (17 tests, sans AWS ni LibreOffice).
3. **ecr-prepare** calcule le tag (`git-` + 7 premiers caractères du commit), se connecte à ECR et regarde si ce tag existe
   déjà. Les tags ECR sont **immuables** : relancer le pipeline sur le même commit ne reconstruit pas l'image.
4. **build-push** construit avec **buildah** (sans démon Docker) et pousse dans `dev/file-converter`.
5. **scan-gate** attend le scan d'ECR et **échoue s'il y a plus de `MAX_CRITICAL_VULNS` failles critiques** (0 par défaut).
   L'image reste dans ECR mais n'est **jamais déployée**, puisque Git n'est pas modifié.
6. **update-gitops** écrit le tag dans l'overlay de dev, avec `[skip ci]` dans le message du commit.

Le `[skip ci]` évite une boucle infinie : ce commit déclencherait sinon un nouveau build. Le filtre est dans
l'EventListener :

```yaml
- ref: { name: cel }
  params:
    - name: filter
      value: body.ref == 'refs/heads/main' && !body.head_commit.message.contains('[skip ci]')
```

### Aucune clé AWS dans le pipeline non plus

Le ServiceAccount `ci-builder` porte l'annotation `eks.amazonaws.com/role-arn` du rôle `dev-cd-pipeline`, exactement
comme les pods de l'application. Ce rôle ne peut **pousser que dans le dépôt ECR de dev** et lire les résultats du scan.
La seule information sensible est le **token GitHub** (pour pousser le nouveau tag) : `40-gitops.sh` le demande au clavier
et le range dans un Secret OpenShift. Il n'est écrit dans aucun fichier.

### Le webhook GitHub

`40-gitops.sh dev` affiche l'adresse de l'EventListener et la commande pour lire le secret. Dans GitHub : *Settings >
Webhooks > Add webhook*, type `application/json`, événement *push*. L'intercepteur `github` vérifie la signature de
chaque appel avec ce secret : un inconnu ne peut pas lancer de build.

## 8. Promouvoir de dev à uat puis prod

On ne reconstruit **jamais** l'image pour uat ou prod. On copie **les mêmes octets**, ceux qui ont été testés :

```bash
./scripts/60-promote.sh dev uat
```

Le script :

1. lit le tag de dev **dans Git** (ce qui est censé tourner) ;
2. vérifie que l'image existe et affiche son nombre de failles critiques ;
3. la copie de `dev/file-converter` vers `uat/file-converter` avec **skopeo** (ou podman) ;
4. écrit le tag dans `deploy/app/overlays/uat/kustomization.yaml`, commit, push. Argo CD déploie uat.

Pour prod, même chose, mais le commit part sur une branche `promote/prod-<tag>`. Le script affiche le lien pour ouvrir
la **pull request**. Une fois relue et fusionnée :

```bash
./scripts/65-sync.sh prod     # synchronise et attend Synced/Healthy
./scripts/50-verify.sh prod   # conversion de bout en bout
```

L'historique de la production, c'est simplement `git log -- deploy/app/overlays/prod/`. Et le retour arrière :

```bash
git revert <commit de la promotion> && git push && ./scripts/65-sync.sh prod
```

## 9. La haute disponibilité, couche par couche

| Panne | Ce qui la rend supportable |
|---|---|
| Un pod web meurt | au moins 2 pods (3 en prod), le routeur envoie le trafic aux autres |
| Un nœud est vidé (mise à jour ROSA) | `PodDisruptionBudget` : un seul pod web et un seul worker évincés à la fois |
| Une zone tombe | `topologySpreadConstraints` : pods répartis sur les zones |
| Un worker meurt pendant une conversion | le message réapparaît dans SQS après le délai de visibilité, un autre worker reprend |
| La base principale tombe | RDS **Multi-AZ** : bascule automatique sur la copie de l'autre zone, même adresse DNS |
| Une conversion échoue 3 fois | message en DLQ, alerte, rien de perdu |
| Une mauvaise version est déployée | `git revert`, ou retour arrière dans la console Argo CD |
| Pic de charge | HPA (CPU) pour le web, KEDA (longueur de la file) pour les workers |

Trois réglages méritent une explication.

**Les sondes.** Dans le lab 1, la sonde *readiness* vérifiait RDS, S3 et le volume. Bonne intention, mais piège :
pendant une bascule RDS, **tous** les pods deviennent « non prêts » en même temps, le routeur n'a plus personne à qui
parler, et l'utilisateur voit une page d'erreur d'OpenShift au lieu de la page de l'application. Maintenant :

- `/healthz` (*liveness*) : le processus répond ;
- `/readyz` (*readiness*) : le pod lui-même est prêt, **sans dépendance** ;
- `/status` : l'état de RDS, S3 et SQS, pour les humains et les scripts. Un thread le publie aussi en métrique
  (`converter_dependency_up`), et une alerte se déclenche après 5 minutes de panne.

**Les mises à jour sans coupure.** `maxUnavailable: 0` et `maxSurge: 1` : Kubernetes démarre un nouveau pod, attend qu'il soit
prêt, puis arrête un ancien. Le `preStop: sleep 5` laisse au routeur le temps de retirer le pod avant que gunicorn s'arrête.

**Le réseau.** Des `NetworkPolicy` refusent par défaut tout trafic entrant dans `<env>-app`, sauf depuis le routeur
OpenShift (vers le web) et depuis Prometheus (vers les métriques).

## 10. Les workers qui suivent la charge : KEDA

Le HPA classique regarde le CPU. Pour les workers, ce n'est pas le bon signal : ce qui compte, c'est **le nombre de
conversions qui attendent**. KEDA (*Custom Metrics Autoscaler* chez Red Hat) sait regarder ce genre de mesure.

Le front web publie la longueur de la file en métrique Prometheus (`converter_queue_messages`), et KEDA la lit à travers
le **Thanos querier** d'OpenShift :

```yaml
apiVersion: keda.sh/v1alpha1
kind: ScaledObject
metadata: { name: file-converter-worker }
spec:
  scaleTargetRef: { name: file-converter-worker }
  minReplicaCount: 0          # dev : aucun worker quand il n'y a rien à faire
  maxReplicaCount: 3          # prod : 10
  cooldownPeriod: 300
  triggers:
    - type: prometheus
      metadata:
        serverAddress: https://thanos-querier.openshift-monitoring.svc.cluster.local:9092
        namespace: dev-app
        query: sum(max by (state) (converter_queue_messages{queue="main"}))
        threshold: "2"        # 2 messages par worker
        activationThreshold: "0"
        authModes: bearer
      authenticationRef: { name: keda-thanos }
```

- Le port **9092** est le port « tenancy » de Thanos : la requête ne voit **que** le namespace indiqué. Le jeton utilisé
  (ServiceAccount `keda-thanos`) n'a que le rôle `view` sur ce namespace. Pas de droit sur tout le cluster.
- 10 messages en attente et un seuil de 2 : KEDA demande 5 workers.
- En dev, `minReplicaCount: 0` : on ne paie aucun worker la nuit. Le premier message en réveille un en environ une minute.
  En uat et prod, on garde des workers prêts pour que les utilisateurs n'attendent pas.

Pourquoi passer par Prometheus plutôt que de laisser KEDA lire SQS directement ? KEDA sait le faire, mais il lui faudrait
une identité AWS pour l'opérateur, qui est **partagé** entre les trois environnements. En passant par la métrique, aucune
nouvelle permission AWS n'est nécessaire, et la même valeur sert au tableau Grafana et aux alertes.

## 11. Un vrai domaine et un vrai certificat

Avec `BASE_DOMAIN="example.com"` dans `config/common.env`, chaque environnement reçoit une adresse
`file-converter-<env>.example.com` (modifiable avec `APP_HOSTNAME`, par exemple `file-converter.example.com` pour prod).

1. **Route 53** (stack `30-edge`) : un enregistrement CNAME vers le répartiteur de charge du routeur OpenShift, lu par
   `35-edge.sh` dans le service `router-default`.
2. **cert-manager** obtient un certificat **Let's Encrypt** gratuit, renouvelé tout seul, par le défi **DNS-01** :
   il prouve qu'il contrôle le domaine en créant un enregistrement TXT temporaire dans Route 53.
3. Un objet **Ingress** avec l'annotation `cert-manager.io/issuer` : OpenShift le transforme automatiquement en Route
   et y met le certificat.

Le point de sécurité intéressant : l'opérateur cert-manager est partagé, mais **chaque environnement a sa propre identité**.
L'Issuer de prod dit à cert-manager d'utiliser le ServiceAccount `cert-manager-route53` du namespace `prod-app` :

```yaml
solvers:
  - dns01:
      route53:
        region: <région>
        hostedZoneID: <zone>
        role: arn:aws:iam::<compte>:role/prod-edge-cert-manager
        auth:
          kubernetes:
            serviceAccountRef: { name: cert-manager-route53 }
```

cert-manager demande un jeton pour ce ServiceAccount (un `Role` l'y autorise, et seulement pour celui-là) et prend le rôle
IAM `prod-edge-cert-manager`. Ce rôle ne peut écrire **que des enregistrements TXT**, et **que dans votre zone**.

Commencez avec `ACME_ENV="staging"` : Let's Encrypt n'impose pas de limite, mais le navigateur affiche un avertissement.
Une fois que tout marche, passez à `production`, relancez `render-overlays.sh`, commit, push.

## 12. Sauvegardes et test de restauration

RDS fait une sauvegarde complète par jour (fenêtre `02:00-03:00` UTC) et garde les journaux de transactions : on peut revenir
**à n'importe quelle seconde** de la période de rétention (1 jour en dev, 3 en uat, 7 en prod).

Mais une sauvegarde qui n'a jamais été restaurée, c'est un espoir, pas une sauvegarde. D'où `75-restore-test.sh` :

```bash
./scripts/75-restore-test.sh prod 15
```

1. restaure la base telle qu'elle était **il y a 15 minutes** dans une **nouvelle** instance
   `prod-infra-postgres-restore-<date>` (la base de production n'est jamais touchée) ;
2. **mesure le temps** de restauration : c'est votre RTO réel pour cette taille de base ;
3. donne à la copie son propre mot de passe géré par Secrets Manager ;
4. depuis le **bastion** (par SSM, sans SSH), compte les conversions et affiche la date de la dernière ;
5. supprime la copie.

Notez le chiffre dans le runbook. Refaites l'exercice quand la base grossit.

En prod, deux protections supplémentaires : `deletion_protection` (impossible de supprimer la base par erreur, même avec
Terraform) et un **snapshot final** gardé lors d'une destruction.

## 13. Alertes, Grafana et runbook

### Les alertes

Un `PrometheusRule` dans `<env>-app` définit huit alertes, évaluées par la supervision des applications d'OpenShift
(activée par défaut sur ROSA). Elles apparaissent dans la console, *Observe > Alerting* :

| Alerte | Quand | Gravité |
|---|---|---|
| FileConverterWebDown | aucun pod web ne répond depuis 3 min | critique |
| FileConverterDependencyDown | RDS, S3 ou SQS injoignable depuis 5 min | critique |
| FileConverterWebNotRedundant | un seul pod web depuis 15 min (pas en dev) | avertissement |
| FileConverterQueueBacklog | plus de 20 messages en attente depuis 10 min | avertissement |
| FileConverterDeadLetters | au moins un message dans la DLQ | avertissement |
| FileConverterWorkersAtMax | workers au maximum depuis 15 min | avertissement |
| FileConverterHighFailureRate | plus de 20 % d'échecs sur 15 min | avertissement |
| FileConverterSlowConversions / LongQueueWait | p95 de conversion > 60 s, attente > 2 min | avertissement |

Chaque alerte a une annotation `runbook` qui pointe vers la bonne section de `docs/runbook.md`.

### Le runbook

Pour chaque alerte : ce qu'elle veut dire, comment diagnostiquer (les commandes exactes), et quoi faire. Plus trois
procédures : restaurer la base, revenir à une version précédente, et écrire le compte rendu après l'incident.

La règle d'or du runbook en GitOps : **on ne corrige pas à la main sur le cluster** (Argo CD annulerait), on corrige
dans Git. Seules exceptions : les actions ponctuelles qui ne changent aucun manifeste, comme renvoyer les messages de la
DLQ vers la file principale une fois la cause corrigée :

```bash
aws sqs start-message-move-task --source-arn <arn de la DLQ>
```

### Grafana

Chaque environnement a son Grafana dans `<env>-monitoring`, déployé par Argo CD comme le reste. Le tableau de bord montre :
conversions mises en file et terminées par minute, état des dépendances, **messages dans SQS**, **nombre de pods web et
workers**, temps d'attente avant conversion, durée des conversions, CPU et mémoire, et côté AWS (CloudWatch) : CPU,
connexions et stockage de RDS, âge du plus vieux message SQS.

Grafana lit Prometheus par le même port « tenancy » 9092 que KEDA, avec le paramètre `namespace=<env>-app` : il ne voit que
son environnement, sans rôle à l'échelle du cluster (dans le lab 1, il avait `cluster-monitoring-view`).

## 14. Les exercices de panne

`70-ha-test.sh` lance une sonde qui appelle la page et l'historique **toutes les secondes**, provoque une panne, puis
compte les erreurs qu'aurait vues un utilisateur.

```bash
./scripts/70-ha-test.sh uat pods        # supprime un pod web et un worker
./scripts/70-ha-test.sh uat load 50     # 50 conversions d'un coup
./scripts/70-ha-test.sh prod failover   # bascule Multi-AZ de RDS
```

Ce qu'il faut observer :

- **pods** : en uat et prod, zéro erreur. En dev (un seul pod web), quelques secondes d'erreur : c'est exactement pour ça que
  uat et prod en ont au moins deux.
- **load** : le nombre de workers monte (jusqu'au maximum de l'environnement), toutes les conversions finissent, puis 5 minutes
  après la fin, KEDA redescend au minimum.
- **failover** : `aws rds reboot-db-instance --force-failover`. La base change de zone en 1 à 2 minutes, l'adresse ne change pas.
  La page d'accueil reste disponible pendant toute la bascule (elle n'a pas besoin de la base), seul l'historique échoue
  pendant le basculement. Sans Multi-AZ (dev), le script refuse : un simple redémarrage ne prouverait rien.

## 15. Tout détruire, un environnement à la fois

```bash
./scripts/99-destroy.sh dev
./scripts/99-destroy.sh uat --purge-state
./scripts/99-destroy.sh prod
```

Ordre inverse de la création :

1. suppression des **Applications Argo CD** : grâce à leur *finalizer*, Argo CD supprime d'abord tout ce qu'elles avaient
   déployé ; puis le projet et les namespaces ;
2. `terraform destroy` de `30-edge`, `20-cd`, `10-infra` de **cet** environnement seulement ;
3. avec `--purge-state`, le bucket d'état de l'environnement.

En prod, le script lève d'abord la protection de la base et l'interdiction de vider le bucket (un `apply` ciblé), puis détruit.
Un **snapshot final** `prod-infra-postgres-final-<date>` est **gardé** : supprimez-le vous-même quand vous êtes sûr.
`check-leftovers.sh <env>` liste ensuite ce qui existe vraiment encore (tags `Environment` et `Application`).

Les opérateurs partagés et le cluster ROSA ne sont pas touchés.

## 16. Ce qui a été vérifié

Tout ce qui peut l'être sans compte AWS ni cluster est regroupé dans `./scripts/lint.sh` (et dans le workflow GitHub
`lint.yml`, pour les pull requests) :

- `terraform fmt` et `terraform validate` des quatre stacks (provider AWS 6.x) ;
- `shellcheck` des scripts, `yamllint` des manifestes ;
- `ruff` et **17 tests unitaires** de l'application ;
- rendu des overlays de **dev, uat et prod** avec de fausses sorties Terraform (`scripts/fixtures/`), `kustomize build`,
  puis `kubeconform` : schémas Kubernetes et CRD (KEDA, cert-manager, Grafana, Argo CD, Prometheus).

Ce qui **n'a pas** été exécuté pour l'écriture de cet article : la création réelle sur AWS et ROSA, le pipeline, la
synchronisation Argo CD, KEDA, les certificats et la bascule RDS. Les objets Tekton et la Route n'ont pas de schéma dans
le catalogue de kubeconform et n'ont été relus qu'à la main. Commencez par `dev`.

## 17. Conclusion

Le convertisseur n'a presque pas changé pour l'utilisateur (le fichier arrive toujours en quelques secondes), mais tout ce
qui l'entoure a changé :

- **un `git push` suffit** : tests, build, scan, déploiement en dev, sans commande manuelle ;
- **la même image** traverse dev, uat et prod, et la production passe par une revue ;
- **plus aucun point unique de panne** dans l'application : pods multiples sur plusieurs zones, base Multi-AZ, file avec DLQ ;
- **la capacité suit la charge**, et ne coûte rien quand il n'y a rien à faire en dev ;
- **les pannes sont prévues** : alertes, runbook, exercices scriptés, restauration testée ;
- et toujours : **aucun secret dans Git**, **un nom d'environnement sur chaque ressource**, **une destruction propre**.

Pistes pour la suite : un compte AWS par environnement, la signature des images et le scan avancé (Amazon Inspector),
l'authentification des utilisateurs, et Argo Rollouts pour des déploiements progressifs (*canary*) en production.

```bash
./scripts/05-platform.sh dev
./scripts/20-infra.sh dev && ./scripts/30-cd.sh dev && ./scripts/35-edge.sh dev && ./scripts/40-gitops.sh dev
./scripts/50-verify.sh dev
# ... git push, promotions, exercices ...
./scripts/99-destroy.sh dev --purge-state
```
