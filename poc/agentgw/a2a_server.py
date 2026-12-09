#!/usr/bin/env python3
"""Minimal A2A (v1.0 JSON-RPC) echo agent, stdlib only.

Serves:
  GET  /.well-known/agent-card.json  -> agent card (gateway rewrites url)
  POST /                              -> JSON-RPC SendMessage -> completed task

Shapes mirror https://agentgateway.dev/docs/standalone/latest/documentation/agent/a2a/
so agentgateway's a2a protocol parser sees a real task lifecycle.
"""
import json
import uuid
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT = 9999
CARD = {
    "name": "OpenShell Echo Agent",
    "description": "Echo agent running inside an OpenShell sandbox, for agentgateway A2A tests",
    "version": "0.0.1",
    "supportedInterfaces": [
        {"url": f"http://localhost:{PORT}/", "protocolBinding": "JSONRPC", "protocolVersion": "1.0"}
    ],
    "capabilities": {"streaming": False, "extendedAgentCard": False},
    "defaultInputModes": ["text/plain"],
    "defaultOutputModes": ["text/plain"],
    "skills": [{
        "id": "echo", "name": "Echo", "description": "Echoes the user text back",
        "tags": ["a2a", "echo"], "examples": ["hi"],
        "inputModes": ["text/plain"], "outputModes": ["text/plain"],
    }],
}


def now():
    return datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")


class H(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="application/json"):
        raw = body.encode() if isinstance(body, str) else json.dumps(body).encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def do_GET(self):
        # shortcut: serve the card on any GET path; agentgateway forwards
        # /<route-prefix>/.well-known/agent-card.json unstripped
        self._send(200, CARD)

    def do_POST(self):
        n = int(self.headers.get("Content-Length", 0))
        try:
            req = json.loads(self.rfile.read(n) or b"{}")
        except json.JSONDecodeError:
            return self._send(400, {"jsonrpc": "2.0", "id": None,
                                    "error": {"code": -32700, "message": "parse error"}})
        rid, method = req.get("id"), req.get("method", "")
        if method not in ("SendMessage", "message/send"):
            return self._send(200, {"jsonrpc": "2.0", "id": rid,
                                    "error": {"code": -32601, "message": f"method not found: {method}"}})
        text = ""
        for p in (req.get("params", {}).get("message", {}).get("parts") or []):
            if "text" in p:
                text += p["text"]
        self._send(200, {"jsonrpc": "2.0", "id": rid, "result": {"task": {
            "id": str(uuid.uuid4()),
            "contextId": str(uuid.uuid4()),
            "status": {"state": "TASK_STATE_COMPLETED", "timestamp": now(),
                       "message": {"messageId": str(uuid.uuid4()), "role": "ROLE_AGENT",
                                   "parts": [{"text": "Request is completed!"}]}},
            "artifacts": [{"artifactId": str(uuid.uuid4()),
                           "parts": [{"text": f"Hello from the OpenShell sandbox! (you said: {text})",
                                      "mediaType": "text/plain"}]}],
        }}})

    def log_message(self, fmt, *args):
        print("%s %s" % (self.address_string(), fmt % args), flush=True)


if __name__ == "__main__":
    print(f"a2a echo agent on :{PORT}", flush=True)
    HTTPServer(("0.0.0.0", PORT), H).serve_forever()