"""Reject destructive setup plans except staged Worker version rollouts."""

import json
import sys


WORKER_ROLLOUT = {"cloudflare_worker_version.flow", "cloudflare_workers_deployment.flow"}
WORKER_ROUTE = "cloudflare_workers_script_subdomain.flow"


def check_plan(plan, stack):
    changes = plan.get("resource_changes", [])
    routes_closed = any(
        resource["address"] == WORKER_ROUTE
        and resource["change"]["after"] is not None
        and resource["change"]["after"].get("enabled") is False
        and resource["change"]["after"].get("previews_enabled") is False
        for resource in changes
    )
    staged_rollout = (
        stack == "cloudflare"
        and plan.get("variables", {}).get("publish", {}).get("value") is False
        and routes_closed
    )
    for resource in changes:
        actions = resource["change"]["actions"]
        if "delete" not in actions:
            continue
        address = resource["address"]
        if staged_rollout and address in WORKER_ROLLOUT and actions == ["create", "delete"]:
            continue
        raise ValueError(f"Plan would delete or replace {address}. Review state before applying.")


if __name__ == "__main__":
    try:
        check_plan(json.load(sys.stdin), sys.argv[1])
    except ValueError as error:
        sys.exit(str(error))
