"""Isolated, single-message write authority for the opt-in composer contract."""

import json
import os
import pathlib
import re
import secrets
import urllib.parse

ID = re.compile(r"[a-zA-Z0-9_-]{6,512}={0,2}")
ROOM_TITLE = "WebexLite disposable integration"


def select_disposable_store(flow):
    toggle = "WEBEX_LIVE_THREAD_REPLY" if flow == "thread-mutation" else "WEBEX_LIVE_MUTATIONS"
    if os.environ.get(toggle) != "1":
        raise ValueError("Mutation mode was not enabled")
    configured = pathlib.Path(os.environ["WEBEX_DISPOSABLE_AUTH_HOME"]).resolve(strict=True)
    if configured == pathlib.Path.home().resolve():
        raise ValueError("Mutation mode requires a separate auth home")
    store = configured / ".config/webex-skills/tokens.json"
    if not store.is_file() or configured not in store.resolve().parents:
        raise ValueError("Disposable credential store unavailable or outside configured home")
    os.environ["HOME"] = str(configured)
    os.environ["CFFIXED_USER_HOME"] = str(configured)
    os.environ["WEBEX_TOKEN_STORE"] = "file"
    os.environ["XDG_CONFIG_HOME"] = str(configured / ".config")


class DisposableMessage:
    def __init__(self, exchange, *, threaded=False):
        self.exchange = exchange
        self.owner = os.environ["WEBEX_DISPOSABLE_PERSON_ID"]
        self.room = os.environ["WEBEX_DISPOSABLE_ROOM_ID"]
        if not ID.fullmatch(self.owner) or not ID.fullmatch(self.room):
            raise ValueError("Invalid disposable account or room ID")
        self.parent = os.environ.get("WEBEX_DISPOSABLE_PARENT_ID", "") if threaded else None
        if threaded and not ID.fullmatch(self.parent):
            raise ValueError("Missing valid disposable parent ID")
        self.marker = "WebexLite integration " + secrets.token_hex(12)
        self.message = None
        self.attempted = False

    def json_get(self, path):
        status, _, link, body = self.exchange("GET", path)
        if status != 200:
            raise ValueError("Disposable target verification failed")
        return json.loads(body), link

    def verify(self):
        owner, _ = self.json_get("/v1/people/me")
        if owner.get("id") != self.owner or owner.get("type") != "person":
            raise ValueError("Webex identity does not match the disposable person")
        room, _ = self.json_get("/v1/rooms/" + urllib.parse.quote(self.room, safe=""))
        if (room.get("id") != self.room or room.get("title") != ROOM_TITLE
                or room.get("type") != "group" or room.get("isLocked") is not True):
            raise ValueError("Wrong disposable room, or room is not locked")
        query = urllib.parse.urlencode({"roomId": self.room, "max": 2})
        members, link = self.json_get("/v1/memberships?" + query)
        roster = members.get("items")
        if (link or not isinstance(roster, list) or len(roster) != 1
                or roster[0].get("personId") != self.owner
                or roster[0].get("roomId") != self.room):
            raise ValueError("Refusing to write to a room with other members or incomplete roster")

        if self.parent:
            parent, _ = self.json_get("/v1/messages/" + urllib.parse.quote(self.parent, safe=""))
            if (parent.get("id") != self.parent or parent.get("roomId") != self.room
                    or parent.get("personId") != self.owner or parent.get("parentId")):
                raise ValueError("Fixture parent is not an owned root in the verified room")

    def forward(self, method, url, body):
        target = urllib.parse.urlsplit(url)
        if (target.scheme != "https" or target.netloc != "webexapis.com"
                or target.query or target.fragment):
            raise ValueError("Invalid write target")
        if method == "POST" and target.path == "/v1/messages":
            expected = {"roomId": self.room, "text": self.marker}
            if self.parent:
                expected["parentId"] = self.parent
            if self.attempted or body != expected:
                raise ValueError("Unexpected or repeated message")
            self.verify()
            self.attempted = True
            response = self.exchange(method, target.path, body)
            status, _, _, content = response
            if 200 <= status < 300:
                created = json.loads(content)
                message_id = created.get("id")
                if (isinstance(message_id, str) and ID.fullmatch(message_id)
                        and created.get("roomId") == self.room
                        and created.get("personId") == self.owner
                        and created.get("text") == self.marker
                        and (created.get("parentId") or None) == self.parent):
                    self.message = message_id
                else:
                    raise ValueError("Cannot establish ownership of created message")
            return response
        if self.message and urllib.parse.unquote(target.path) == "/v1/messages/" + self.message:
            if method in ("GET", "DELETE"):
                response = self.exchange(method, self.message_path())
                if method == "DELETE" and response[0] in (200, 204):
                    self.message = None
                return response
        raise ValueError("Only deletion and reads of the newly created message are allowed")

    def message_path(self):
        return "/v1/messages/" + urllib.parse.quote(self.message, safe="")

    def cleanup(self):
        if self.message is None:
            return True
        status, _, _, _ = self.exchange("DELETE", self.message_path())
        if status not in (200, 204, 404):
            return False
        self.message = None
        return True
