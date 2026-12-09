FROM python:3.12-slim
RUN pip install --no-cache-dir "mcp<2"
# shortcut: /opt is read-denied for the sandbox main process (OpenShell runtime), use /usr/local/share
COPY a2a_server.py mcp_server.py /usr/local/share/a2agw/
EXPOSE 9999 8000
CMD ["sh", "-c", "python3 /usr/local/share/a2agw/a2a_server.py & python3 /usr/local/share/a2agw/mcp_server.py & wait"]