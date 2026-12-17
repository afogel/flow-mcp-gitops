"""Stage Cloudflare credentials and verify the protected Flow MCP endpoint."""

import getpass
import http.client
import json
import os
import subprocess
import sys
import urllib.error
import urllib.parse
import urllib.request


PROJECT = os.environ["FLOW_GCP_PROJECT"]
CONNECTOR_SECRET = "flow-mcp-cloudflare-connector-token"
ACCESS_SECRET = "flow-mcp-cloudflare-access-header"
MCP_SECRET = "flow-mcp-http-token"


def gcloud(*args, input_data=None):
    return subprocess.run(
        ["gcloud", *args, "--project=" + PROJECT],
        input=input_data,
        stdout=subprocess.PIPE,
        check=True,
    ).stdout.decode()


def enabled_version(secret):
    name = gcloud(
        "secrets", "versions", "list", secret, "--filter=state=ENABLED",
        "--sort-by=~createTime", "--limit=1", "--format=value(name)",
    ).strip()
    return name.rsplit("/", 1)[-1]


def secret_value(secret, version=None):
    version = version or enabled_version(secret)
    if not version:
        raise RuntimeError(f"No enabled version for {secret}.")
    return gcloud("secrets", "versions", "access", version, "--secret=" + secret).strip()


def add_version(secret, value):
    gcloud("secrets", "versions", "add", secret, "--data-file=-", input_data=value.encode())
    return enabled_version(secret)


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args, **kwargs):
        return None


def cloudflare_request(path, body=None, query=None):
    account = os.environ["TF_VAR_account_id"]
    uri = f"https://api.cloudflare.com/client/v4/accounts/{account}/{path}"
    if query:
        uri += "?" + urllib.parse.urlencode(query)
    request = urllib.request.Request(uri, data=json.dumps(body).encode() if body else None, headers={
        "Authorization": "Bearer " + os.environ["CLOUDFLARE_API_TOKEN"],
        "Content-Type": "application/json",
    })
    try:
        with urllib.request.build_opener(NoRedirect).open(request, timeout=25) as response:
            result = json.load(response)
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"Cloudflare API returned HTTP {error.code} for {path}.") from None
    if not result.get("success"):
        raise RuntimeError(f"Cloudflare API rejected {path}.")
    return result["result"]


def stage():
    name = "flow-mcp-private"
    tunnels = cloudflare_request("cfd_tunnel", query={"name": name, "is_deleted": "false"})
    matches = [tunnel for tunnel in tunnels if tunnel["name"] == name]
    if len(matches) != 1:
        raise RuntimeError("Expected one existing Cloudflare tunnel named flow-mcp-private.")
    tunnel_id = matches[0]["id"]

    connector_version = enabled_version(CONNECTOR_SECRET)
    if not connector_version:
        token = cloudflare_request(f"cfd_tunnel/{tunnel_id}/token")
        connector_version = add_version(CONNECTOR_SECRET, token)

    name = "flow-mcp-antigravity"
    token_path = "access/service_tokens"
    tokens = cloudflare_request(token_path, query={"name": name})
    matches = [token for token in tokens if token["name"] == name]
    access_version = enabled_version(ACCESS_SECRET)
    if access_version:
        header = json.loads(secret_value(ACCESS_SECRET, access_version))
        matches = [token for token in matches if token["client_id"] == header["cf-access-client-id"]]
        if len(matches) != 1:
            raise RuntimeError("The saved Access credential does not match the dedicated Cloudflare token.")
        access_token_id = matches[0]["id"]
    else:
        if matches:
            raise RuntimeError("A dedicated Access token exists without a saved secret. Seed its header before retrying.")
        access = cloudflare_request(token_path, body={"name": name, "duration": "720h"})
        access_token_id = access["id"]
        add_version(ACCESS_SECRET, json.dumps({
            "cf-access-client-id": access["client_id"],
            "cf-access-client-secret": access["client_secret"],
        }, separators=(",", ":")))

    print(json.dumps({
        "tunnel_id": tunnel_id,
        "connector_version": connector_version,
        "access_service_token_id": access_token_id,
    }))


def disable():
    if not os.environ.get("CLOUDFLARE_API_TOKEN"):
        os.environ["CLOUDFLARE_API_TOKEN"] = getpass.getpass("Cloudflare account API token: ")
    path = "workers/scripts/flow-mcp/subdomain"
    cloudflare_request(path, body={"enabled": False, "previews_enabled": False})
    check_routes()


def check_routes():
    state = cloudflare_request("workers/scripts/flow-mcp/subdomain")
    if state.get("enabled") is not False or state.get("previews_enabled") is not False:
        raise RuntimeError("Cloudflare did not confirm both routes are disabled. Disable the production and preview routes before continuing.")
    print("Cloudflare confirmed production and preview routes are disabled.")


def denial_source(response):
    stage = response.getheader("X-Flow-MCP-Denial")
    if stage == "access-context-missing":
        return "Worker received no authenticated Cloudflare Access context"
    if stage == "access-audience":
        return "Worker received an unexpected Cloudflare Access audience"
    if stage == "origin":
        return "Flow MCP origin rejected the request"
    if response.getheader("Cf-Access-Aud"):
        return "Cloudflare Access rejected the request before it reached the Worker"
    return "no denial source reported"


def check_request(label, hostname, authentication, authorized, require_origin_denial=False):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
        "protocolVersion": "2025-03-26",
        "capabilities": {},
        "clientInfo": {"name": "flow-mcp-deployment-check", "version": "1"},
    }})
    headers = {
        "Content-Type": "application/json",
        "Accept": "application/json, text/event-stream",
        "User-Agent": "flow-mcp-deployment-check/1.0",
        **authentication,
    }
    connection = http.client.HTTPSConnection(hostname, timeout=25)
    try:
        connection.request("POST", "/mcp", body=body, headers=headers)
        response = connection.getresponse()
        if not authorized:
            if response.status not in {302, 401, 403}:
                raise RuntimeError(f"{label}: expected denial, got HTTP {response.status}.")
            if require_origin_denial and response.getheader("X-Flow-MCP-Denial") != "origin":
                raise RuntimeError(f"{label}: expected Flow MCP to reject a missing bearer ({denial_source(response)}).")
        else:
            if response.status != 200:
                raise RuntimeError(f"{label}: expected HTTP 200, got {response.status} ({denial_source(response)}).")
            verify_initialize(response, label)
        print(f"{label}: passed" if authorized else f"{label}: passed ({denial_source(response)})")
    finally:
        connection.close()


def verify_initialize(response, label):
    for _ in range(25):
        line = response.readline(65536)
        if not line:
            break
        candidate = line.removeprefix(b"data:").strip()
        if candidate.startswith(b"{"):
            message = json.loads(candidate)
            server = message.get("result", {}).get("serverInfo", {})
            if message.get("id") == 1 and server.get("name") == "flow-mcp":
                return
    raise RuntimeError(f"{label}: no Flow MCP initialize result.")


def verify():
    host = os.environ["TF_VAR_worker_hostname"]
    access_token = json.loads(secret_value(ACCESS_SECRET))
    access = {
        "CF-Access-Client-Id": access_token["cf-access-client-id"],
        "CF-Access-Client-Secret": access_token["cf-access-client-secret"],
    }
    mcp = {"Authorization": "Bearer " + secret_value(MCP_SECRET)}
    for label, headers, authorized in (
        ("No credentials", {}, False),
        ("Access credential only", access, False),
        ("MCP bearer only", mcp, False),
        ("Both credentials and MCP handshake", access | mcp, True),
    ):
        check_request(label, host, headers, authorized, require_origin_denial=(headers == access))


if __name__ == "__main__":
    try:
        {"stage": stage, "verify": verify, "disable": disable, "check-routes": check_routes}[sys.argv[1]]()
    except (KeyError, IndexError, OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        if isinstance(error, RuntimeError):
            sys.exit(str(error))
        sys.exit("Cloudflare setup or verification failed. Check the preceding service or CLI error.")
