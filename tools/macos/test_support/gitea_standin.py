"""A stand-in for the few Gitea API endpoints the macOS release scripts use. Tests only.

    python3 -I gitea_standin.py <state.json> <request log> <port file>

Listens on 127.0.0.1 (a free port, written to <port file>). Reads <state.json> afresh on every
request, so a test changes the server's behaviour by rewriting it, and writes it back after a
change. Every request is appended to <request log> as "METHOD path auth=yes|no".

State:
    {"owner_repo": "o/r", "token": "t",
     "tags": {"<tag>": "<sha>"},
     "releases": [{"id": 1, "tag_name": "...", "name": "...", "body": "...", "prerelease": true,
                   "draft": false, "assets": [{"id": 2, "name": "...", "size": 3, "file": "<path>"}]}],
     "next_id": 100,
     "store": "<dir for uploaded files>",
     "faults": {"tag_get": {"status": 401, "body": {...}},   # answer every tag lookup with this
                "tag_post_race": "<sha>",                     # POST tags: someone else wins, at <sha>
                "download_flip": true}}                       # serve downloads with one byte changed

The answers copy Gitea 28.1.0's shapes for these endpoints (status codes, "message" bodies, the
asset fields the scripts read); see gitea_tag_commit.sh's header for the measured tag answers.
"""

import email.parser
import json
import os
import re
import sys
import urllib.parse
from http.server import BaseHTTPRequestHandler, HTTPServer

STATE, LOG, PORT_FILE = sys.argv[1], sys.argv[2], sys.argv[3]


def load():
    with open(STATE, encoding="utf-8") as f:
        return json.load(f)


def save(state):
    tmp = STATE + ".part"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(state, f)
    os.replace(tmp, STATE)


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):  # quiet: the request log is the record
        pass

    def reply(self, status, body=None, raw=None):
        data = raw if raw is not None else (b"" if body is None else json.dumps(body).encode())
        self.send_response(status)
        self.send_header("Content-Type", "application/octet-stream" if raw is not None else "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def authed(self, state):
        return self.headers.get("Authorization", "") == "token " + state["token"]

    def release_json(self, state, rel):
        host = "http://127.0.0.1:%d" % self.server.server_address[1]
        out = {k: v for k, v in rel.items() if k != "assets"}
        out["html_url"] = "%s/%s/releases/tag/%s" % (host, state["owner_repo"], rel["tag_name"])
        out["assets"] = [self.asset_json(state, rel, a) for a in rel["assets"]]
        return out

    def asset_json(self, state, rel, a):
        host = "http://127.0.0.1:%d" % self.server.server_address[1]
        return {"id": a["id"], "name": a["name"], "size": a["size"],
                "browser_download_url": "%s/%s/releases/download/%s/%s" % (host, state["owner_repo"], rel["tag_name"], a["name"])}

    def handle_any(self, method):
        state = load()
        url = urllib.parse.urlsplit(self.path)
        query = urllib.parse.parse_qs(url.query)
        with open(LOG, "a", encoding="utf-8") as f:
            f.write("%s %s auth=%s\n" % (method, url.path, "yes" if self.headers.get("Authorization") else "no"))
        length = int(self.headers.get("Content-Length") or 0)
        body = self.rfile.read(length) if length else b""
        faults = state.get("faults", {})

        m = re.fullmatch(r"/([^/]+/[^/]+)/releases/download/([^/]+)/([^/]+)", url.path)
        if m and method == "GET":
            for rel in state["releases"]:
                for a in rel["assets"]:
                    if m.group(1) == state["owner_repo"] and rel["tag_name"] == m.group(2) and a["name"] == m.group(3):
                        with open(a["file"], "rb") as f:
                            data = bytearray(f.read())
                        if faults.get("download_flip") and data:
                            data[len(data) // 2] ^= 0xFF
                        return self.reply(200, raw=bytes(data))
            return self.reply(404, {"message": "not found"})

        m = re.fullmatch(r"/api/v1/repos/([^/]+/[^/]+)/(.*)", url.path)
        if not m or m.group(1) != state["owner_repo"]:
            return self.reply(404, {"message": "not found"})
        rest = m.group(2)
        writing = method != "GET"
        if writing and not self.authed(state):
            return self.reply(401, {"message": "token is required"})

        m = re.fullmatch(r"tags/([^/]+)", rest)
        if m and method == "GET":
            if "tag_get" in faults:
                return self.reply(faults["tag_get"]["status"], faults["tag_get"].get("body"))
            tag = m.group(1)
            if tag in state["tags"]:
                return self.reply(200, {"name": tag, "id": "0" * 40, "commit": {"sha": state["tags"][tag]}})
            return self.reply(404, {"message": "tag doesn't exist: " + tag})
        if rest == "tags" and method == "POST":
            req = json.loads(body)
            if "tag_post_race" in faults:
                state["tags"][req["tag_name"]] = faults["tag_post_race"]
                save(state)
                return self.reply(409, {"message": "tag %s already exists" % req["tag_name"]})
            state["tags"][req["tag_name"]] = req["target"]
            save(state)
            return self.reply(201, {"name": req["tag_name"], "commit": {"sha": req["target"]}})

        m = re.fullmatch(r"releases/tags/([^/]+)", rest)
        if m and method == "GET":
            for rel in state["releases"]:
                if rel["tag_name"] == m.group(1):
                    return self.reply(200, self.release_json(state, rel))
            return self.reply(404, {"message": "not found"})
        if rest == "releases" and method == "POST":
            req = json.loads(body)
            rel = {"id": state["next_id"], "tag_name": req["tag_name"], "target_commitish": req["target_commitish"],
                   "name": req["name"], "body": req["body"], "draft": req["draft"], "prerelease": req["prerelease"],
                   "assets": []}
            state["next_id"] += 1
            state["releases"].append(rel)
            save(state)
            return self.reply(201, self.release_json(state, rel))

        m = re.fullmatch(r"releases/(\d+)(/assets(?:/(\d+))?)?", rest)
        if m:
            rel = next((r for r in state["releases"] if r["id"] == int(m.group(1))), None)
            if rel is None:
                return self.reply(404, {"message": "not found"})
            if m.group(2) is None and method == "PATCH":
                req = json.loads(body)
                for k in ("name", "body", "prerelease", "draft"):
                    if k in req:
                        rel[k] = req[k]
                save(state)
                return self.reply(200, self.release_json(state, rel))
            if m.group(2) and m.group(3) is None and method == "GET":
                return self.reply(200, [self.asset_json(state, rel, a) for a in rel["assets"]])
            if m.group(3) and method == "DELETE":
                before = len(rel["assets"])
                rel["assets"] = [a for a in rel["assets"] if a["id"] != int(m.group(3))]
                if len(rel["assets"]) == before:
                    return self.reply(404, {"message": "not found"})
                save(state)
                return self.reply(204)
            if m.group(2) and m.group(3) is None and method == "POST":
                name = query.get("name", [""])[0]
                msg = email.parser.BytesParser().parsebytes(
                    b"Content-Type: " + self.headers["Content-Type"].encode() + b"\r\n\r\n" + body)
                parts = [p for p in msg.get_payload() if p.get_param("name", header="content-disposition") == "attachment"]
                if not name or len(parts) != 1:
                    return self.reply(422, {"message": "bad upload"})
                data = parts[0].get_payload(decode=True)
                aid = state["next_id"]
                state["next_id"] += 1
                path = os.path.join(state["store"], "%d-%s" % (aid, name))
                with open(path, "wb") as f:
                    f.write(data)
                rel["assets"].append({"id": aid, "name": name, "size": len(data), "file": path})
                save(state)
                return self.reply(201, self.asset_json(state, rel, rel["assets"][-1]))
        return self.reply(404, {"message": "not found"})

    def do_GET(self):
        self.handle_any("GET")

    def do_POST(self):
        self.handle_any("POST")

    def do_PATCH(self):
        self.handle_any("PATCH")

    def do_DELETE(self):
        self.handle_any("DELETE")


server = HTTPServer(("127.0.0.1", 0), Handler)
with open(PORT_FILE + ".part", "w", encoding="utf-8") as f:
    f.write(str(server.server_address[1]))
os.replace(PORT_FILE + ".part", PORT_FILE)
server.serve_forever()
