#!/usr/bin/env python3
"""Minimal MCP server (streamable HTTP on :8000/mcp) for agentgateway tests."""
from mcp.server.fastmcp import FastMCP

mcp = FastMCP("openshell-demo", host="0.0.0.0", port=8000)


@mcp.tool()
def echo(text: str) -> str:
    """Echo text back from the OpenShell sandbox."""
    return f"mcp-echo from OpenShell sandbox: {text}"


@mcp.tool()
def sandbox_info() -> str:
    """Return basic info about this sandbox environment."""
    import os, socket
    return f"host={socket.gethostname()} pid_ns_inode={os.stat('/proc/1/ns/net').st_ino}"


if __name__ == "__main__":
    mcp.run(transport="streamable-http")