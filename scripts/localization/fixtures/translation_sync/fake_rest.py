"""A stand-in for the Transifex REST API's source upload (resource_strings_async_uploads) in the translation sync
tests: a local HTTP server, run in the test process. Never reaches a network.

It stores an accepted upload where the fake `tx` serves the English source from:
<FAKE_TX_SERVE>/<resource>/en.lproj/<file>. Each request appends one JSON line to FAKE_TX_LOG:
{"argv": ["upload", <resource>], "content": <uploaded text>, "fields": {...}} for a submission,
{"argv": ["status", <resource>]} for a status check.

Controls, read from `server.env` (the environment of the run under test):
  FAKE_TX_REFUSE        "1": every request is refused (401); "push:<resource>": that resource's submission is (403)
  FAKE_TX_FAIL_PUSH     "<resource>": its submission fails with 500 and stores nothing
  FAKE_TX_EMPTY_PUSH    "<resource>": an accepted upload of it stores an empty list (a service emptied by an upload)
  FAKE_TX_EXTRA_KEY     "<key>": an accepted upload of app-localizable-strings stores that key as well
  FAKE_TX_EDIT          "<resource>/<key>": an accepted upload of that resource stores another text for that key:
                        "Edited" in a .strings list, the `other` form of a .stringsdict phrase; with
                        FAKE_TX_EDIT_LOSES "1" the list loses the key instead
  FAKE_TX_SLEEP         seconds a submission waits before it answers; FAKE_TX_SLEEP_ONLY "push:<resource>": only that
                        resource's
  FAKE_REST_RETRY       "<resource>:<status>:<n>": the first n submissions of it answer <status> with Retry-After: 0
                        (FAKE_REST_RETRY_AFTER: that value instead) and store nothing
  FAKE_REST_THEN        "<status>": with FAKE_REST_RETRY, every submission after those n answers <status>
  FAKE_REST_REDIRECT    "1": every submission answers 302 to /redirected of another origin (localhost); a request
                        that follows it is logged with its path
  FAKE_REST_POLL        "<resource>:<status>": the upload of it is accepted and stored; every status check answers
                        <status>
  FAKE_REST_FAILED      "<resource>": the upload of it is accepted, its check says `failed`, and nothing is stored
  FAKE_REST_PENDING     "<n>": the first n status checks of every upload say `processing`
  FAKE_REST_LANGUAGES   "<code>,<code>...": the project's languages; "<status>" alone: that read answers <status>
"""
import email.parser
import email.policy
import http.server
import json
import os
import plistlib
import re
import threading

PROJECT = "dash-mobile-wallets"
FILES = {"app-localizable-strings": "Localizable.strings", "app-localizable-strings-dict": "Localizable.stringsdict"}
TOKEN = "fake-token"


def escape(text):
    """`text` as a quoted string of a .strings list holds it, escaped as the upload set escapes it."""
    return text.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t").replace("\r", "\\r")


def edit(data, path, key, loses):
    if loses and path.endswith(".stringsdict"):
        plist = plistlib.loads(data)
        del plist[key]
        return plistlib.dumps(plist)
    if loses:
        entry = ('"%s" = ' % escape(key)).encode("utf-8")
        return b"".join(line for line in data.splitlines(True) if not line.startswith(entry))
    if path.endswith(".stringsdict"):
        plist = plistlib.loads(data)
        next(v for v in plist[key].values() if isinstance(v, dict))["other"] = "Edited"
        return plistlib.dumps(plist)
    return re.sub(r'(?m)^"%s" = ".*";$' % re.escape(escape(key)), lambda m: '"%s" = "Edited";' % escape(key),
                  data.decode("utf-8")).encode("utf-8")


def _parse(body, content_type):
    message = email.parser.BytesParser(policy=email.policy.HTTP).parsebytes(
        b"Content-Type: " + content_type.encode() + b"\r\n\r\n" + body)
    fields, content = {}, None
    for part in message.iter_parts():
        name = part.get_param("name", header="content-disposition")
        if name == "content":
            content = part.get_payload(decode=True)
        else:
            fields[name] = part.get_payload(decode=True).decode("utf-8")
    return fields, content


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def answer(self, status, payload=None, headers=()):
        data = json.dumps(payload).encode() if payload is not None else b""
        self.send_response(status)
        for k, v in headers:
            self.send_header(k, v)
        self.send_header("Content-Type", "application/vnd.api+json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log(self, entry):
        with open(self.server.env["FAKE_TX_LOG"], "a", encoding="utf-8") as f:
            f.write(json.dumps(entry) + "\n")

    def refused_all(self):
        return self.server.env.get("FAKE_TX_REFUSE") == "1" or \
            self.headers.get("Authorization") != "Bearer " + TOKEN

    def do_POST(self):
        env, server = self.server.env, self.server
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        fields, content = _parse(body, self.headers.get("Content-Type", ""))
        resource = fields.get("resource", "").rsplit(":", 1)[-1]
        self.log({"argv": ["upload", resource], "path": self.path, "fields": fields,
                  "content": None if content is None else content.decode("utf-8", "replace")})
        if env.get("FAKE_REST_REDIRECT") == "1" and self.path == "/resource_strings_async_uploads":
            return self.answer(302, None, [("Location", "http://localhost:%d/redirected" % server.server_address[1])])
        if self.path != "/resource_strings_async_uploads":  # the source endpoint only
            return self.answer(404)
        only = env.get("FAKE_TX_SLEEP_ONLY", "")
        if env.get("FAKE_TX_SLEEP") and (not only or only == "push:" + resource):
            if server.stopping.wait(float(env["FAKE_TX_SLEEP"])):
                return  # the test is over: its folders are gone
        if self.refused_all() or env.get("FAKE_TX_REFUSE") == "push:" + resource:
            return self.answer(401 if self.refused_all() else 403, {"errors": [{"detail": "secret service body"}]})
        if env.get("FAKE_TX_FAIL_PUSH") == resource:
            return self.answer(500, {"errors": [{"detail": "secret service body"}]})
        retry = env.get("FAKE_REST_RETRY", "").split(":")
        if len(retry) == 3 and retry[0] == resource:
            server.retried[resource] = server.retried.get(resource, 0) + 1
            if server.retried[resource] <= int(retry[2]):
                return self.answer(int(retry[1]), None, [("Retry-After", env.get("FAKE_REST_RETRY_AFTER", "0"))])
            if env.get("FAKE_REST_THEN"):
                return self.answer(int(env["FAKE_REST_THEN"]), {"errors": [{"detail": "secret service body"}]})
        if resource not in FILES or content is None:
            return self.answer(400, {"errors": [{"detail": "bad request"}]})
        failed = env.get("FAKE_REST_FAILED") == resource
        if not failed:
            self.store(resource, content)
        server.uploads.append(resource)
        upload = "upload-%d" % len(server.uploads)
        server.status[upload] = (resource, "failed" if failed else "succeeded")
        self.answer(202, {"data": {"id": upload, "type": "resource_strings_async_uploads",
                                   "attributes": {"status": "pending"}}})

    def store(self, resource, content):
        env = self.server.env
        path = os.path.join(env["FAKE_TX_SERVE"], resource, "en.lproj", FILES[resource])
        os.makedirs(os.path.dirname(path), exist_ok=True)
        data = content
        if env.get("FAKE_TX_EMPTY_PUSH") == resource:
            data = plistlib.dumps({}) if path.endswith(".stringsdict") else b""
        extra = env.get("FAKE_TX_EXTRA_KEY")
        if extra and resource == "app-localizable-strings":
            data += ('"%s" = "%s";\n' % (escape(extra), escape(extra))).encode("utf-8")
        edited, _, key = env.get("FAKE_TX_EDIT", "").partition("/")
        if edited == resource:
            data = edit(data, path, key, env.get("FAKE_TX_EDIT_LOSES") == "1")
        with open(path, "wb") as f:
            f.write(data)

    def do_GET(self):
        env, server = self.server.env, self.server
        if self.path.endswith("/languages"):
            self.log({"argv": ["languages"], "path": self.path})
            if self.refused_all():
                return self.answer(401)
            languages = env.get("FAKE_REST_LANGUAGES", "en")
            if languages.isdigit():
                return self.answer(int(languages))
            return self.answer(200, {"data": [{"type": "languages", "attributes": {"code": c}}
                                              for c in languages.split(",")]})
        upload = self.path.rsplit("/", 1)[-1]
        resource, state = server.status.get(upload, (None, None))
        self.log({"argv": ["status", resource], "path": self.path})
        if self.refused_all():
            return self.answer(401)
        poll = env.get("FAKE_REST_POLL", "").split(":")
        if len(poll) == 2 and poll[0] == resource:
            return self.answer(int(poll[1]), {"errors": [{"detail": "secret service body"}]})
        if state is None:
            return self.answer(404)
        server.checks[upload] = server.checks.get(upload, 0) + 1
        if server.checks[upload] <= int(env.get("FAKE_REST_PENDING", "0")):
            state = "processing"
        self.answer(200, {"data": {"id": upload, "attributes": {"status": state, "errors": []}}})


class FakeRest(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, env):
        http.server.ThreadingHTTPServer.__init__(self, ("127.0.0.1", 0), Handler)
        self.env, self.stopping = env, threading.Event()
        self.uploads, self.status, self.checks, self.retried = [], {}, {}, {}
        threading.Thread(target=self.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True).start()

    @property
    def url(self):
        return "http://127.0.0.1:%d" % self.server_address[1]

    def stop(self):
        self.stopping.set()
        self.shutdown()
        self.server_close()
