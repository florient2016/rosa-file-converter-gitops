#!/usr/bin/env bash
# Every check that needs no AWS account and no cluster. Run it before each push
# (the GitHub workflow .github/workflows/lint.yml runs the same script).
#   terraform fmt + validate, shellcheck, yamllint, ruff + pytest,
#   overlays of dev/uat/prod rendered with fake outputs, kustomize build, kubeconform.
set -euo pipefail
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "${REPO_ROOT}"
fail=0
step() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }

step "terraform fmt / validate"
terraform fmt -check -recursive terraform || fail=1
for d in terraform/*/; do
  terraform -chdir="$d" init -backend=false -input=false >/dev/null && terraform -chdir="$d" validate -no-color || fail=1
done

step "shellcheck"
shellcheck -x -P scripts -S warning scripts/*.sh || fail=1

step "yamllint"
yamllint -s deploy platform .github || fail=1

step "python: ruff + pytest"
if have python3; then
  venv="${TMPDIR:-/tmp}/file-converter-lint-venv"
  [[ -x "${venv}/bin/pytest" ]] || { python3 -m venv "${venv}" && "${venv}/bin/pip" install -q -r app/requirements-dev.txt; }
  (cd app && "${venv}/bin/ruff" check --no-cache . && "${venv}/bin/pytest" -q -p no:cacheprovider tests) || fail=1
fi

step "overlays rendered with fake outputs (scripts/fixtures), kustomize build, kubeconform"
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
tar --exclude=.git --exclude=.terraform --exclude=.generated -cf - . | tar -xf - -C "${work}"
sed -e 's/^export BASE_DOMAIN=.*/export BASE_DOMAIN="example.com"/' \
    -e 's/^export ACME_EMAIL=.*/export ACME_EMAIL="ops@example.com"/' config/common.env.example > "${work}/config/common.env"
for e in dev uat prod; do cp "config/${e}.env.example" "${work}/config/${e}.env"; done
kbuild() { if have kustomize; then kustomize build "$1"; else oc kustomize "$1"; fi; }
schemas=(-schema-location default
         -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json')
for e in dev uat prod; do
  "${work}/scripts/render-overlays.sh" "${e}" --outputs "${work}/scripts/fixtures/${e}" --dest "${work}" >/dev/null || { fail=1; continue; }
  for layer in app monitoring cicd; do
    dir="${work}/deploy/${layer}/overlays/${e}"
    [[ -d "${dir}" ]] || continue
    out="${work}/${layer}-${e}.yaml"
    if kbuild "${dir}" > "${out}"; then
      printf '%-28s %3s objects  ' "${layer}/${e}" "$(grep -c '^kind:' "${out}")"
      if have kubeconform; then
        kubeconform -strict -summary -ignore-missing-schemas "${schemas[@]}" "${out}" || fail=1
      else
        echo "(kubeconform not installed, schema check skipped)"
      fi
    else
      fail=1
    fi
  done
done
kbuild platform/operators >/dev/null && kbuild platform/instances >/dev/null || fail=1

[[ ${fail} -eq 0 ]] && printf '\n\033[1;32mall checks passed\033[0m\n' || { printf '\n\033[1;31msome checks failed\033[0m\n'; exit 1; }
