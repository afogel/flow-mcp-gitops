#!/usr/bin/env bash
set +x
set -euo pipefail

if [[ $# -lt 2 || ! $1 =~ ^[1-9][0-9]*$ ]]; then
  printf 'Usage: bash %s SECRET_VERSION_NUMBER COMMAND [ARG ...]\n' "$0" >&2
  exit 2
fi
version=$1
shift
configuration=$(gcloud secrets versions access "$version" \
  --secret=flow-mcp-deployment-config \
  --project="${FLOW_SECRETS_PROJECT:?Set the GCP project holding the deployment configuration secret}")
exec python3 -c '
import ipaddress
import json
import os
import re
import sys

try:
    with os.fdopen(3) as source:
        values = json.load(source)
    project = values["project_id"]
    zone = values["zone"]
    account = values["cloudflare_account_id"]
    hostname = values["worker_hostname"]
    subnet = str(ipaddress.IPv4Network(values["subnet_cidr"]))

    patterns = [
        (project, r"[a-z][a-z0-9-]{4,28}[a-z0-9]"),
        (zone, r"[a-z]+-[a-z]+[0-9]+-[a-z]"),
        (account, r"[0-9a-f]{32}"),
        (hostname, r"(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{1,62}"),
    ]
    if not all(re.fullmatch(pattern, value) for value, pattern in patterns):
        raise ValueError
except (KeyError, TypeError, ValueError):
    sys.exit("Invalid deployment configuration in Secret Manager.")

if os.environ.get("GITHUB_ACTIONS") == "true":
    for value in (project, zone, subnet, account, hostname):
        print(f"::add-mask::{value}", flush=True)

environment = dict(os.environ, **{
    "FLOW_GCP_PROJECT": project,
    "FLOW_GCP_ZONE": zone,
    "FLOW_GCP_SUBNET_CIDR": subnet,
    "TF_VAR_project_id": project,
    "TF_VAR_zone": zone,
    "TF_VAR_subnet_cidr": subnet,
    "TF_VAR_account_id": account,
    "TF_VAR_worker_hostname": hostname,
})
os.execvpe(sys.argv[1], sys.argv[1:], environment)
' "$@" 3<<<"$configuration"
