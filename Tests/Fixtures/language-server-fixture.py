"""Deterministic stdio peer for the native language-tool checks."""
import json
from pathlib import Path
import sys

def send(**fields):
    body = json.dumps(dict(jsonrpc="2.0", **fields)).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()

def diagnostic(document, message, start, end):
    span = {"start": {"line": 0, "character": start}, "end": {"line": 0, "character": end}}
    send(method="textDocument/publishDiagnostics", params={
        "uri": document["uri"], "version": document["version"],
        "diagnostics": [{"message": message, "severity": 2, "range": span}]})

while True:
    header = sys.stdin.buffer.readline()
    if not header:
        break
    length = int(header.decode().split(":")[1])
    assert sys.stdin.buffer.readline() == b"\r\n"
    message = json.loads(sys.stdin.buffer.read(length))
    method = message["method"]
    with Path("language-session.log").open("a") as log:
        print(method, file=log)
    if method == "initialize":
        send(id=message["id"], result={"capabilities": {"hoverProvider": True, "completionProvider": {}, "definitionProvider": True, "renameProvider": True, "textDocumentSync": 2}})
    elif method == "textDocument/didOpen":
        doc = message["params"]["textDocument"]
        assert doc["text"] == "/* 🦊 */ int number;\r\n"
        diagnostic(doc, "Check number", 13, 19)
    elif method == "textDocument/didChange":
        params = message["params"]
        change, = params["contentChanges"]
        assert change["range"] == {"start": {"line": 0, "character": 0}, "end": {"line": 1, "character": 0}}
        assert change["text"] == "/* 🦊 */ int replacement;\r\n"
        diagnostic(params["textDocument"], "Check replacement", 13, 24)
        diagnostic(doc, "Stale message", 13, 19)
    elif method == "textDocument/rename":
        from urllib.parse import urljoin
        name = message["params"]["newName"]
        def edit(start, end):
            return {"range": {"start": {"line": 0, "character": start}, "end": {"line": 0, "character": end}}, "newText": name}
        send(id=message["id"], result={"changes": {
            doc["uri"]: [edit(13, 19)], urljoin(doc["uri"], "Uses.c"): [edit(4, 10)], urljoin(doc["uri"], "Closed.c"): [edit(4, 10)]}})
    elif method == "textDocument/definition":
        from urllib.parse import urljoin
        span = {"start": {"line": 0, "character": 4}, "end": {"line": 0, "character": 10}}
        send(id=message["id"], result=[
            {"uri": urljoin(doc["uri"], "../outside.c"), "range": span},
            {"targetUri": urljoin(doc["uri"], "definition.c"), "targetRange": span, "targetSelectionRange": span}])
    elif method == "textDocument/completion":
        span = {"start": {"line": 0, "character": 13}, "end": {"line": 0, "character": 19}}
        send(id=message["id"], result={"isIncomplete": False, "items": [
            {"label": "replacement", "textEdit": {"range": span, "newText": "replacement"}},
            {"label": "snippet", "insertTextFormat": 2},
            {"label": "command", "command": {"command": "ignored"}}]})
    elif method == "textDocument/hover":
        assert message["params"]["position"] == {"line": 0, "character": 13}
        send(id=message["id"], result={"contents": {"kind": "plaintext", "value": "int number"}})
    elif method == "shutdown":
        send(id=message["id"], result=None)
    elif method == "exit":
        break
