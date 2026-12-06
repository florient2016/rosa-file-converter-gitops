#!/usr/bin/env bash
# Creates the S3 bucket that stores the Terraform states of ONE environment:
# <env>-tfstate-<account>-<region>. Optional: 20/30/35 create it if missing.
# Usage: 10-bootstrap.sh <dev|uat|prod>
source "$(dirname "$0")/lib.sh"
load_env "${1:-}"
bootstrap_state_bucket
