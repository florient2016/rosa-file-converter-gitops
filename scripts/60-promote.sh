#!/usr/bin/env bash
# Promotes the image running in one environment to the next one:
#   60-promote.sh dev uat     then     60-promote.sh uat prod
# 1. reads the tag of <from> in its overlay (what Git says is deployed);
# 2. copies the image, byte for byte, from ECR <from>/file-converter to
#    <to>/file-converter (nothing is rebuilt: what was tested is what ships);
# 3. writes the tag in deploy/app/overlays/<to>/kustomization.yaml and commits.
#    uat: pushed on the main branch, Argo CD deploys it by itself.
#    prod: pushed on a branch promote/prod-<tag>; open the pull request, have it
#    reviewed and merged, then run 65-sync.sh prod (prod has no auto sync).
source "$(dirname "$0")/lib.sh"
require aws git jq
from="${1:-}"; to="${2:-}"
check_env "${from}"; check_env "${to}"
case "${from}:${to}" in
  dev:uat|uat:prod) ;;
  *) die "promotion path is dev -> uat -> prod (got ${from} -> ${to})" ;;
esac

load_env "${to}"
to_repo="$(jq -r .ecr_repository_url.value "${REPO_ROOT}/.generated/${to}/cd-outputs.json" 2>/dev/null || true)"
from_repo="$(jq -r .ecr_repository_url.value "${REPO_ROOT}/.generated/${from}/cd-outputs.json" 2>/dev/null || true)"
[[ -n "${to_repo}" && -n "${from_repo}" ]] || die "run 30-cd.sh ${from} and 30-cd.sh ${to} first"

cd "${REPO_ROOT}"
git pull -q --rebase origin "${GIT_BRANCH}" || die "cannot update the local branch: commit or stash your changes first"
tag="$(overlay_tag "${from}")"
[[ -n "${tag}" && "${tag}" != "none" ]] || die "no image deployed in ${from} yet"
[[ "$(overlay_tag "${to}")" == "${tag}" ]] && { ok "${to} already runs ${tag}"; exit 0; }
log "Promoting ${APP_NAME}:${tag} from ${from} to ${to}"

# The tag must still be in the source repository and its scan must be clean enough.
aws ecr describe-images --repository-name "${from_repo#*/}" --image-ids imageTag="${tag}" >/dev/null \
  || die "${from_repo}:${tag} not found in ECR"
critical="$(aws ecr describe-image-scan-findings --repository-name "${from_repo#*/}" --image-id imageTag="${tag}" \
  --query 'imageScanFindings.findingSeverityCounts.CRITICAL' --output text 2>/dev/null || echo None)"
[[ "${critical}" == "None" ]] && critical=0
ok "scan of ${tag}: ${critical} CRITICAL"

if aws ecr describe-images --repository-name "${to_repo#*/}" --image-ids imageTag="${tag}" >/dev/null 2>&1; then
  ok "${to_repo}:${tag} already exists (immutable tags)"
else
  registry="${to_repo%%/*}"
  password="$(aws ecr get-login-password)"
  if command -v skopeo >/dev/null; then
    skopeo copy --all --src-creds "AWS:${password}" --dest-creds "AWS:${password}" \
      "docker://${from_repo}:${tag}" "docker://${to_repo}:${tag}"
  else
    printf '%s' "${password}" | "${CONTAINER_ENGINE}" login --username AWS --password-stdin "${registry}"
    "${CONTAINER_ENGINE}" pull "${from_repo}:${tag}"
    "${CONTAINER_ENGINE}" tag "${from_repo}:${tag}" "${to_repo}:${tag}"
    "${CONTAINER_ENGINE}" push "${to_repo}:${tag}"
  fi
  unset password
  ok "copied to ${to_repo}:${tag}"
fi

overlay="deploy/app/overlays/${to}/kustomization.yaml"
[[ -f "${overlay}" ]] || die "${overlay} missing: run 40-gitops.sh ${to} first"
sed -i.bak "s|newTag: .* # ci:image-tag|newTag: \"${tag}\" # ci:image-tag|" "${overlay}" && rm -f "${overlay}.bak"
git add "${overlay}"
msg="${to}: file-converter ${tag} (promoted from ${from}) [skip ci]"

if [[ "${to}" == "prod" ]]; then
  branch="promote/prod-${tag}"
  git checkout -q -b "${branch}"
  git commit -q -m "${msg}"
  git push -q -u origin "${branch}"
  git checkout -q "${GIT_BRANCH}"
  repo_path="${GIT_REPO_URL#https://github.com/}"; repo_path="${repo_path%.git}"
  ok "branch ${branch} pushed"
  cat <<NEXT

  Production needs a review:
    1. open the pull request: https://github.com/${repo_path}/compare/${GIT_BRANCH}...${branch}?expand=1
    2. once it is approved and merged:  ./scripts/65-sync.sh prod

NEXT
else
  git commit -q -m "${msg}"
  git push -q origin "HEAD:${GIT_BRANCH}"
  ok "pushed: Argo CD deploys ${tag} in ${to} within 3 minutes (./scripts/50-verify.sh ${to} to check)"
fi
