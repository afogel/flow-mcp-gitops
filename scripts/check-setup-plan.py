"""Reject destructive setup plans except staged Worker version rollouts."""

import json
import sys


WORKER_ROLLOUT = {"cloudflare_worker_version.flow", "cloudflare_workers_deployment.flow"}


def check_plan(plan, stack):
    changes = plan.get("resource_changes", [])
    publish = plan.get("variables", {}).get("publish", {}).get("value")
    # Terraform records command-line variable input as a string in the JSON plan.
    staged_rollout = stack == "cloudflare" and (publish is False or publish == "false")
    needs_route_check = False
    for resource in changes:
        actions = resource["change"]["actions"]
        if "delete" not in actions:
            continue
        address = resource["address"]
        if staged_rollout and address in WORKER_ROLLOUT and actions == ["create", "delete"]:
            needs_route_check = True
            continue
        raise ValueError(f"Plan would delete or replace {address}. Review state before applying.")
    return needs_route_check


if __name__ == "__main__":
    try:
        if check_plan(json.load(sys.stdin), sys.argv[1]):
            print("check-routes")
    except ValueError as error:
        sys.exit(str(error))
