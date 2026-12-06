# Runbook d'incident : file-converter

Ce document dit quoi faire quand une alerte se déclenche. Chaque alerte de
`deploy/app/base/alerts.yaml` pointe vers une section ci-dessous.

Dans toutes les commandes, remplacez `<env>` par `dev`, `uat` ou `prod`.

## Avant tout : les 5 commandes du premier coup d'œil

```bash
oc -n <env>-app get pods -l app=file-converter -o wide        # qui tourne, où, depuis quand
oc -n <env>-app get hpa,scaledobject                            # combien de pods, combien voulus
oc -n openshift-gitops get application <env>-app                # Git et le cluster sont-ils d'accord ?
curl -sk https://<adresse>/status | jq .                        # RDS, S3, SQS répondent-ils ?
oc -n <env>-app logs deploy/file-converter-worker --tail=50      # dernières lignes d'un worker
```

Règle d'or en GitOps : **on ne corrige pas à la main sur le cluster**. Argo CD remettrait
l'état de Git (selfHeal). On corrige dans Git, ou on revient au commit précédent (`git revert`).
Seule exception : une action d'urgence ponctuelle (redémarrer un pod, vider une file) qui ne
change aucun manifeste.

---

## FileConverterWebDown

**Ce que ça veut dire** : aucun pod web ne répond depuis 3 minutes. Les utilisateurs ne peuvent plus envoyer de fichier.

**Diagnostic**
1. `oc -n <env>-app get pods -l component=web` : les pods existent-ils ?
   - `ImagePullBackOff` : l'image n'existe pas dans ECR `<env>/file-converter`. Vérifiez le tag dans
     `deploy/app/overlays/<env>/kustomization.yaml` et `aws ecr describe-images --repository-name <env>/file-converter`.
     En uat/prod, l'image a-t-elle bien été copiée par `60-promote.sh` ?
   - `CrashLoopBackOff` : `oc -n <env>-app logs <pod> --previous`. Une variable manque dans le ConfigMap ?
   - `Pending` : plus de place sur les nœuds (`oc describe pod`, section Events).
2. Un déploiement vient d'avoir lieu ? `oc -n openshift-gitops get application <env>-app -o jsonpath='{.status.history[-1]}'`.

**Action**
- Mauvaise version : `git revert <commit du tag>` puis `git push` (dev/uat se synchronisent seuls, prod : `./scripts/65-sync.sh prod`).
- Retour arrière immédiat sans attendre Git (urgence) : dans la console Argo CD, *History and rollback*, choisir la version précédente. Pensez ensuite à aligner Git, sinon le prochain sync remettra la mauvaise version.

## FileConverterWebNotRedundant

**Ce que ça veut dire** : un seul pod web en uat ou prod depuis 15 minutes. La perte d'un nœud ou d'une zone couperait le service.

**Diagnostic** : `oc -n <env>-app get hpa file-converter-web` (minReplicas doit être ≥ 2) et `oc -n <env>-app get pods -o wide` (pods en Pending ? nœuds d'une seule zone ?).

**Action** : si le HPA est bon mais les pods ne démarrent pas, regardez les événements (`oc get events -n <env>-app --sort-by=.lastTimestamp`). Ajoutez des nœuds si besoin (`rosa edit machinepool`).

## FileConverterDependencyDown

**Ce que ça veut dire** : le front n'arrive plus à joindre `postgres`, `s3` ou `sqs` depuis 5 minutes.

**Diagnostic**
- `postgres` : `aws rds describe-db-instances --db-instance-identifier <env>-infra-postgres --query 'DBInstances[0].[DBInstanceStatus,MultiAZ,AvailabilityZone]'`.
  Statut `rebooting` ou `modifying` : une bascule Multi-AZ ou une maintenance est en cours, elle dure 1 à 2 minutes.
  Regardez aussi les événements : `aws rds describe-events --source-identifier <env>-infra-postgres --source-type db-instance --duration 60`.
- `s3` / `sqs` : problème de droits ? `oc -n <env>-app logs deploy/file-converter-web | grep -i denied`. Le rôle IAM
  `<env>-cd-file-converter-web` existe-t-il, et l'annotation `eks.amazonaws.com/role-arn` du ServiceAccount est-elle la bonne ?
- Panne AWS régionale : [AWS Health Dashboard](https://health.aws.amazon.com/health/status).

**Action** : rien à faire sur l'application pendant une bascule RDS : les pods restent prêts (la sonde readiness ne dépend pas de la base),
les envois échouent quelques secondes puis reprennent. Si RDS est arrêtée ou supprimée, voir « Restaurer la base » plus bas.

## FileConverterQueueBacklog

**Ce que ça veut dire** : plus de 20 conversions attendent depuis 10 minutes. Les workers n'arrivent pas à suivre.

**Diagnostic**
1. `oc -n <env>-app get scaledobject file-converter-worker` : READY et ACTIVE doivent valoir True.
   - READY=False : `oc -n <env>-app describe scaledobject file-converter-worker`. Souvent un problème de jeton Thanos
     (Secret `keda-thanos-token`) ou l'opérateur KEDA arrêté (`oc -n openshift-keda get pods`).
2. `oc -n <env>-app get hpa keda-hpa-file-converter-worker` : sommes-nous déjà au maximum ? Voir FileConverterWorkersAtMax.
3. Les workers tournent mais ne consomment pas : `oc -n <env>-app logs deploy/file-converter-worker` (erreurs S3, RDS, droits SQS ?).

**Action** : en urgence, monter le minimum à la main n'est pas possible (KEDA le remettrait) : changez `WORKER_REPLICAS_MIN`
dans `config/<env>.env`, puis `./scripts/render-overlays.sh <env>`, commit, push.

## FileConverterDeadLetters

**Ce que ça veut dire** : au moins un message a échoué 3 fois et a été mis de côté dans la file `<env>-infra-conversions-dlq`. Rien n'est perdu.

**Diagnostic**
```bash
DLQ=$(aws sqs get-queue-url --queue-name <env>-infra-conversions-dlq --query QueueUrl --output text)
aws sqs receive-message --queue-url "$DLQ" --max-number-of-messages 5 --visibility-timeout 30 | jq -r '.Messages[].Body'
```
Prenez l'`id` d'un message et cherchez-le dans les logs : `oc -n <env>-app logs -l component=worker --tail=-1 | grep <id>`.
Causes fréquentes : worker tué par manque de mémoire (OOMKilled, gros fichier), RDS ou S3 indisponible pendant les 3 essais.

**Action**
- Cause corrigée (ex. mémoire augmentée) : renvoyez les messages vers la file principale :
  `aws sqs start-message-move-task --source-arn <arn de la DLQ>` (la destination par défaut est la file d'origine).
- Fichier vraiment invalide : supprimez le message (`aws sqs delete-message`). La ligne en base est déjà marquée `failed`.

## FileConverterWorkersAtMax

**Ce que ça veut dire** : les workers sont à leur nombre maximum depuis 15 minutes. La charge dépasse ce qui a été prévu.

**Action** : augmentez `WORKER_REPLICAS_MAX` dans `config/<env>.env` (puis render, commit, push). Vérifiez qu'il reste de la place
sur les nœuds : chaque worker demande 0,5 CPU et 768 Mi. Sinon, agrandissez le machine pool ROSA ou activez l'autoscaling des nœuds.

## FileConverterHighFailureRate

**Ce que ça veut dire** : plus de 20 % des conversions échouent depuis 15 minutes.

**Diagnostic** : `select target_format, error, count(*) from conversions where status='failed' and created_at > now() - interval '1 hour' group by 1,2 order by 3 desc;`
depuis le bastion (voir README). Une nouvelle version vient d'être déployée ? Comparez avec l'environnement précédent.

**Action** : si une version est en cause, revenez au tag précédent (git revert du commit de promotion).

## FileConverterSlowConversions

**Ce que ça veut dire** : la moitié lente des conversions dépasse 60 s (p95).

**Diagnostic** : CPU des workers dans Grafana (panneau « CPU by pod »). Des workers limités à 2 CPU qui sont toujours au maximum ? Des fichiers énormes ?

**Action** : augmenter la limite CPU dans `deploy/app/base/worker.yaml` (commit, push), ou baisser `MESSAGES_PER_WORKER` pour que KEDA lance plus de workers.

## FileConverterLongQueueWait

**Ce que ça veut dire** : les utilisateurs attendent plus de 2 minutes avant que leur conversion commence.

**Cause habituelle** : les workers sont à 0 (dev) et KEDA met environ 1 minute à en démarrer un, plus le téléchargement de l'image (1,5 Go) sur un nouveau nœud.
En uat/prod, gardez `WORKER_REPLICAS_MIN` ≥ 1. Sinon, même diagnostic que FileConverterQueueBacklog.

---

## Restaurer la base (perte de données, mauvaise manipulation)

1. Ne touchez pas à l'instance actuelle : elle sert de preuve et de point de comparaison.
2. Restaurez une copie à l'instant voulu (avant l'erreur) :
   ```bash
   ./scripts/75-restore-test.sh <env> <minutes-avant-maintenant> --keep
   ```
   Le script donne le nom de la copie (`<env>-infra-postgres-restore-...`) et son temps de restauration.
3. Vérifiez les données de la copie depuis le bastion.
4. Pour basculer l'application sur la copie : mettez son adresse dans `DB_HOST` (fichier `deploy/app/overlays/<env>/params.env`), commit, push.
   Le secret de la copie est différent : changez aussi `DB_SECRET_ARN`. Les rôles IAM n'autorisent que le secret de la base d'origine :
   la solution durable est de réimporter les tables corrigées dans la base d'origine (`pg_dump` de la copie, `psql` vers l'originale).

## Retour arrière d'une version

```bash
git log --oneline -- deploy/app/overlays/<env>/kustomization.yaml   # historique des versions de l'environnement
git revert <commit>                                                 # revient au tag précédent
git push                                                            # dev/uat : Argo CD applique seul
./scripts/65-sync.sh prod                                           # prod : synchronisation manuelle
```

## Après l'incident

Écrivez en 10 lignes : ce qui s'est passé, l'heure de début et de fin, l'impact (combien de conversions perdues ou retardées),
la cause, ce qui a été fait, et l'action pour que ça ne se reproduise pas. Ajoutez ce que vous avez appris dans ce runbook.
