#!/usr/bin/env python3
"""Stage a single base64 KV v2 field, then start a workload in a fresh sandbox."""
import base64
import binascii
import http.client
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit


def required(key):
    value = os.environ.get(key)
    if not value:
        sys.exit(f"Set {key}")
    return value


def main():
    if len(sys.argv) < 2:
        sys.exit("Usage: python3 launch.py COMMAND [ARG ...]")
    gateway, workspace, box, image, role, field = map(required, (
        "GATEWAY", "WORKSPACE", "BOX", "IMAGE", "VAULT_ROLE", "FIELD"))
    addr = urlsplit(required("VAULT_ADDR"))
    if not addr.hostname or addr.username or addr.path.strip("/") or addr.query or addr.fragment:
        sys.exit("Use a Vault origin only")
    if addr.scheme == "https":
        conn = http.client.HTTPSConnection(addr.hostname, addr.port,
            context=ssl.create_default_context(cafile=os.getenv("VAULT_CACERT")), timeout=15)
    elif addr.scheme == "http" and addr.hostname == "127.0.0.1":
        conn = http.client.HTTPConnection(addr.hostname, addr.port, timeout=15)
    else:
        sys.exit("Use HTTPS or a loopback test tunnel")
    mount = os.getenv("AUTH_MOUNT", "kubernetes")
    path = required("KV_PATH")
    filename = required("FILENAME")
    for part in [filename, *mount.split("/"), *path.split("/")]:
        if not re.fullmatch(r"[a-zA-Z0-9_-][a-zA-Z0-9_.-]*", part):
            sys.exit("Invalid filename or Vault path segment")

    def request(method, endpoint, body=None, token=None):
        headers = {"Content-Type": "application/json"}
        if token:
            headers["X-Vault-Token"] = token
        if os.getenv("VAULT_NAMESPACE"):
            headers["X-Vault-Namespace"] = os.environ["VAULT_NAMESPACE"]
        conn.request(method, "/v1/" + endpoint, body, headers)
        response = conn.getresponse()
        if response.status != 200:
            sys.exit(f"Vault {method} failed (HTTP {response.status})")
        return json.load(response)

    if os.getenv("JWT_FILE"):
        jwt = Path(os.environ["JWT_FILE"]).read_text().strip()
    else:
        jwt = subprocess.check_output([
            "kubectl", "-n", required("SA_NS"), "create", "token", required("SA"),
            "--audience=" + required("AUDIENCE"), "--duration=10m"], text=True).strip()
    login = request("POST", f"auth/{mount}/login", json.dumps({"jwt": jwt, "role": role}))
    value = request("GET", path, token=login["auth"]["client_token"])["data"]["data"][field]
    conn.close()
    data = base64.b64decode(value.strip(), validate=True)
    if not data:
        sys.exit("Empty file")
    cli = ["openshell", "--gateway", gateway, "--workspace", workspace, "sandbox"]
    target = "/sandbox/" + filename
    with tempfile.TemporaryDirectory(dir=os.getenv("STAGE_DIR", "/dev/shm")) as tmp:
        local = Path(tmp) / filename
        with local.open("xb") as f:
            os.fchmod(f.fileno(), 0o600)
            f.write(data)
        subprocess.run(cli + ["create", "--name", box, "--from", image, "--detach",
                              "--upload", f"{local}:{target}"], check=True)
    subprocess.run(cli + ["exec", "-n", box, "--", "sh", "-ec",
        'test -f "$1" && test -s "$1" || exit 1; chmod 600 "$1"; shift; exec "$@"',
        "launch", target, *sys.argv[1:]], check=True)


if __name__ == "__main__":
    try:
        main()
    except subprocess.CalledProcessError as exc:
        sys.exit(exc.returncode)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, http.client.HTTPException, binascii.Error) as exc:
        sys.exit(f"Launch failed ({type(exc).__name__}). Check Vault, KV field, base64 and staging directory.")
