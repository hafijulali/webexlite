"""Serve the isolated build and forward requests permitted by each test flow."""

import http.client
import http.server
import importlib.util
import json
import os
import pathlib
import secrets
import sys
import threading
import time
import urllib.parse

from disposable_message import DisposableMessage, select_disposable_store
from fixture_scope import FIXTURE_FLOWS, FixtureScope

WEBEX_HOST = "webexapis.com"
PHRASE = "Webex space for"
SEARCH_PATHS = {"/v1/rooms", "/v1/people", "/v1/messages"}
READ_PATHS = {
    "rooms": "/v1/rooms",
    "teams": "/v1/teams",
    "meetings": "/v1/meetings",
    "calls": "/v1/telephony/calls/history",
}
PAGE_SIZE = 50
MAX_REQUESTS = 12
MAX_RESPONSE_BYTES = 8 * 1024 * 1024


def continuation_key(parsed):
    # Legacy list clients parse queryParameters and re-encode the server Link.
    # Compare decoded pairs while preserving every option and repeated value.
    return parsed.path, tuple(sorted(urllib.parse.parse_qsl(
        parsed.query, keep_blank_values=True,
    )))


def load_saved_access_token():
    skill = pathlib.Path(os.environ["WEBEX_AUTH_SKILL_DIR"]) / "scripts/webex.py"
    spec = importlib.util.spec_from_file_location("webex_live_search_auth", skill)
    helper = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = helper
    spec.loader.exec_module(helper)

    # Read directly using the skill's store. Session.get() may refresh and write.
    stored = helper.token_store().load()
    if not stored or stored.get("expires_at", 0) <= time.time():
        raise ValueError("Unavailable or expired access")
    return stored["access_token"], helper.next_link


class SearchProxy(http.server.ThreadingHTTPServer):
    def __init__(self, web_root, access_token, next_link):
        super().__init__(("127.0.0.1", 0), SearchHandler)
        self.web_root = web_root
        self.flow = os.environ["WEBEX_LIVE_FLOW"]
        self.paths = SEARCH_PATHS if self.flow == "search" else set()
        if self.flow in READ_PATHS:
            self.paths = {READ_PATHS[self.flow]}
        self.access_token = access_token
        self.next_link = next_link
        self.capability = secrets.token_urlsafe(32)
        self.lock = threading.Lock()
        self.room_ids = set()
        self.continuations = set()
        self.request_count = 0
        self.fixture = FixtureScope(self.flow) if self.flow in FIXTURE_FLOWS else None
        self.disposable = (
            DisposableMessage(self.exchange, threaded=self.flow == "thread-mutation")
            if self.flow in {"mutation", "thread-mutation"} else None
        )
        if self.disposable:
            self.disposable.verify()

    def handle_error(self, request, client_address):
        # Exception messages can contain a response header or other live data.
        print("Local proxy request failed.", file=sys.stderr, flush=True)

    def authorize(self, url, method):
        parsed = urllib.parse.urlsplit(url)
        if (parsed.scheme != "https" or parsed.netloc != WEBEX_HOST
                or parsed.fragment
                or (self.fixture is None and parsed.path not in self.paths)):
            return None
        if method != ("HEAD" if self.flow == "attachment" else "GET"):
            return None

        params = urllib.parse.parse_qs(parsed.query, keep_blank_values=True)
        max_field = {"max": [str(PAGE_SIZE)]}
        with self.lock:
            if self.request_count >= MAX_REQUESTS:
                return None
            continuation = continuation_key(parsed) in self.continuations
            if self.fixture is not None:
                if not self.fixture.permits(parsed, continuation=continuation):
                    return None
            elif not continuation:
                if self.flow != "search":
                    allowed = self.allow_initial_read(params)
                elif parsed.path == "/v1/rooms":
                    allowed = params == {"sortBy": ["id"], **max_field}
                elif parsed.path == "/v1/people":
                    allowed = params == {
                        "displayName": [PHRASE], "callingData": ["false"],
                        "excludeStatus": ["false"], **max_field,
                    }
                else:
                    room = params.get("roomId", [])
                    allowed = (len(room) == 1 and room[0] in self.room_ids
                               and params == {"roomId": room, **max_field})
                if not allowed:
                    return None
            self.request_count += 1
        return parsed

    def allow_initial_read(self, params):
        maximum = params.get("max", [])
        if self.flow == "calls":
            return not params
        if self.flow == "teams":
            return params == {"max": ["100"]}
        bounded = len(maximum) == 1 and maximum[0].isascii() and maximum[0].isdigit()
        if not bounded or not 1 <= int(maximum[0]) <= 100:
            return False
        if self.flow == "rooms":
            return params == {"sortBy": ["lastactivity"], "max": maximum}
        return (set(params) == {"meetingType", "from", "to", "max"}
                and params["meetingType"] == ["scheduledMeeting"]
                and all(len(params[key]) == 1 for key in ("from", "to")))

    def exchange(self, method, path, body=None):
        headers = {
            "Authorization": "Bearer " + self.access_token,
            "Accept": "application/json",
            "Accept-Encoding": "identity",
            "Origin": f"http://127.0.0.1:{self.server_port}",
        }
        if body is not None:
            body = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        connection = http.client.HTTPSConnection(WEBEX_HOST, timeout=20)
        try:
            connection.request(method, path, body=body, headers=headers)
            response = connection.getresponse()
            status = response.status
            content_type = response.getheader("Content-Type") or "application/json"
            link = ", ".join(value for key, value in response.getheaders() if key.lower() == "link")
            body = response.read(MAX_RESPONSE_BYTES + 1)
        finally:
            connection.close()

        if (len(body) > MAX_RESPONSE_BYTES or self.access_token.encode() in body
                or self.access_token in link or self.access_token in content_type):
            raise ValueError("Response rejected by proxy guard")

        return status, content_type, link, body

    def fetch_page(self, parsed, method):
        path = urllib.parse.urlunsplit(("", "", parsed.path, parsed.query, ""))
        url = "https://" + WEBEX_HOST + path
        status, content_type, link, body = self.exchange(method, path)
        if 200 <= status < 300:
            with self.lock:
                if self.fixture:
                    self.fixture.verify_response_scope(urllib.parse.unquote(parsed.path), body, link)
                if self.flow == "search" and parsed.path == "/v1/rooms":
                    # Parse a separate in-memory copy only to authorize per-room GETs.
                    # The browser receives the original bytes even if JSON parsing fails.
                    try:
                        data = json.loads(body)
                        rows = data.get("items") if isinstance(data, dict) else None
                        if isinstance(rows, list):
                            self.room_ids.update(
                                row["id"] for row in rows
                                if isinstance(row, dict) and isinstance(row.get("id"), str)
                            )
                    except (ValueError, TypeError):
                        pass
                continuation = self.next_link(link)
                if continuation:
                    target = urllib.parse.urlsplit(urllib.parse.urljoin(url, continuation))
                    if (target.scheme == "https" and target.netloc == WEBEX_HOST
                            and target.path == parsed.path and not target.fragment):
                        self.continuations.add(continuation_key(target))

        return status, content_type, link, body


class SearchHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, request, client_address, server):
        super().__init__(request, client_address, server, directory=server.web_root)

    def log_message(self, *args):
        pass

    def end_headers(self):
        self.send_header("Cache-Control", "no-store")
        super().end_headers()

    def do_POST(self):
        if self.headers.get("X-Local-Capability") != self.server.capability:
            self.send_error(403)
            return
        try:
            disposable = self.server.disposable
            if self.path == "/fixture" and self.server.fixture:
                data = json.dumps(self.server.fixture.browser_config()).encode()
                self.reply(200, "application/json", "", data)
                return
            if disposable and self.path in ("/disposable", "/cleanup"):
                with self.server.lock:
                    if self.path == "/cleanup":
                        data = {"cleaned": disposable.cleanup()}
                    else:
                        data = {"room": disposable.room, "marker": disposable.marker,
                                "created": disposable.message, "parent": disposable.parent}
                self.reply(200, "application/json", "", json.dumps(data).encode())
                return
            if self.path != "/search-proxy":
                self.send_error(403)
                return

            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 16384:
                self.send_error(400)
                return
            request = json.loads(self.rfile.read(length))
            if disposable:
                with self.server.lock:
                    result = disposable.forward(request["method"], request["url"], request.get("body"))
            else:
                target = self.server.authorize(request["url"], request["method"])
                if target is None:
                    self.send_error(403)
                    return
                result = self.server.fetch_page(target, request["method"])
            self.reply(*result)
        except Exception:
            self.send_error(502)

    def reply(self, status, content_type, link, body):
        self.send_response(200)
        self.send_header("X-Upstream-Status", str(status))
        self.send_header("Content-Type", content_type)
        if link:
            self.send_header("Link", link)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)



if __name__ == "__main__":
    try:
        flow = os.environ["WEBEX_LIVE_FLOW"]
        if flow in {"mutation", "thread-mutation"}:
            select_disposable_store(flow)
        if flow == "update":
            # Public update metadata never shares the Webex credential flow.
            token, next_link = None, None
        else:
            token, next_link = load_saved_access_token()
        root = pathlib.Path(os.environ["WEBEX_SEARCH_WEB_ROOT"]).resolve()
        with SearchProxy(root, token, next_link) as proxy:
            # Private parent-child pipe. Only the port and local capability travel here.
            print(json.dumps({"port": proxy.server_port, "capability": proxy.capability}), flush=True)
            proxy.serve_forever()
    except Exception:
        print("Local proxy could not start; verify the Webex Auth skill and saved access.", file=sys.stderr)
        sys.exit(1)
