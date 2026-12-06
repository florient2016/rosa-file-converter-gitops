#!/usr/bin/env bash
# Installs the lab 2 tools on Linux or WSL2 (Ubuntu/Debian, Fedora/RHEL),
# only the missing ones: jq, git, openssl, terraform, aws, rosa, oc, skopeo
# (+ tkn, the Tekton CLI, optional). Ansible is no longer needed: Argo CD deploys.
set -euo pipefail

BIN="${HOME}/.local/bin"
TF_VERSION="${TF_VERSION:-1.10.5}"
mkdir -p "${BIN}"
export PATH="${BIN}:${PATH}"
ok()   { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*" >&2; exit 1; }
have() { command -v "$1" >/dev/null 2>&1; }
SUDO=""; [[ ${EUID} -ne 0 ]] && SUDO="sudo"

if have apt-get; then PM=apt; elif have dnf; then PM=dnf; else die "apt-get or dnf required"; fi
APT_UPDATED=false
pkg() {
  if [[ ${PM} == apt ]]; then
    ${APT_UPDATED} || { ${SUDO} apt-get update -y -q; APT_UPDATED=true; }
    ${SUDO} DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@"
  else
    ${SUDO} dnf install -y -q "$@"
  fi
}
case "$(uname -m)" in
  x86_64) ARCH=amd64; AWS_ARCH=x86_64 ;;
  aarch64) ARCH=arm64; AWS_ARCH=aarch64 ;;
  *) die "unsupported CPU $(uname -m)" ;;
esac
tmp="$(mktemp -d)"; trap 'rm -rf "${tmp}"' EXIT

for t in curl unzip tar jq git openssl python3; do
  have "$t" && ok "$t" || { info "installing $t"; pkg "$t"; }
done
have skopeo && ok "skopeo" || { info "installing skopeo (image copy for 60-promote.sh)"; pkg skopeo || info "skopeo not available: podman or docker will be used"; }

if have terraform && [[ "$(printf '%s\n%s\n' 1.10.0 "$(terraform version -json | jq -r .terraform_version)" | sort -V | head -1)" == "1.10.0" ]]; then
  ok "terraform $(terraform version -json | jq -r .terraform_version)"
else
  info "installing terraform ${TF_VERSION} in ${BIN}"
  curl -fsSLo "${tmp}/tf.zip" "https://releases.hashicorp.com/terraform/${TF_VERSION}/terraform_${TF_VERSION}_linux_${ARCH}.zip"
  unzip -oq "${tmp}/tf.zip" -d "${BIN}"
fi
if have aws; then ok "aws $(aws --version 2>&1 | cut -d' ' -f1)"; else
  info "installing AWS CLI v2"
  curl -fsSLo "${tmp}/aws.zip" "https://awscli.amazonaws.com/awscli-exe-linux-${AWS_ARCH}.zip"
  unzip -q "${tmp}/aws.zip" -d "${tmp}" && "${tmp}/aws/install" -i "${HOME}/.local/aws-cli" -b "${BIN}" --update
fi
if have rosa; then ok "rosa"; else
  info "installing rosa"
  curl -fsSL "https://mirror.openshift.com/pub/cgw/rosa/latest/rosa-linux.tar.gz" | tar -xz -C "${BIN}" rosa
fi
if have oc; then ok "oc"; else
  info "installing oc"
  curl -fsSL "https://mirror.openshift.com/pub/openshift-v4/${AWS_ARCH}/clients/ocp/stable/openshift-client-linux.tar.gz" | tar -xz -C "${BIN}" oc
fi
if have tkn; then ok "tkn"; else
  info "installing tkn (optional: logs of the pipelines)"
  curl -fsSL "https://mirror.openshift.com/pub/openshift-v4/clients/pipelines/latest/tkn-linux-${ARCH}.tar.gz" | tar -xz -C "${BIN}" tkn \
    || info "tkn not installed (optional)"
fi
ok "done. Add ${BIN} to your PATH if it is not there yet."
