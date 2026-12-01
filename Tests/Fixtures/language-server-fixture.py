"""Small stdio peer for the native workspace language-server lifecycle checks."""
import json
from pathlib import Path
import sys

def reply(identifier, result):
    body = json.dumps({"jsonrpc": "2.0", "id": identifier, "result": result}).encode()
    sys.stdout.buffer.write(b"Content-Length: %d\r\n\r\n" % len(body) + body)
    sys.stdout.buffer.flush()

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
        reply(message["id"], {"capabilities": {"hoverProvider": True}})
    elif method == "shutdown":
        reply(message["id"], None)
    elif method == "exit":
        break
