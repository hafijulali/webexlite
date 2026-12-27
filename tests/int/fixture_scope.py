"""Read boundaries for opt-in browser fixtures. Values stay in process memory."""

import json
import os
import re
from urllib.parse import parse_qs, unquote, urlsplit

from disposable_message import ID

FIXTURE_FLOWS = {
    "room-details", "history", "exact-message", "thread", "self-profile",
    "person-profile", "memberships", "meeting-details", "recovery",
    "notification-rest", "rest-poll", "attachment", "group-status", "direct-presence",
}
ROOM_FLOWS = {
    "room-details", "history", "exact-message", "thread", "memberships",
    "recovery", "notification-rest", "rest-poll", "group-status", "direct-presence",
}


def fixture_value(flow, name):
    prefix = "WEBEX_FIXTURE_"
    return os.environ.get(prefix + flow.upper().replace("-", "_") + "_" + name,
                          os.environ.get(prefix + name, ""))


def read_id(flow, name):
    value = fixture_value(flow, name)
    if not ID.fullmatch(value):
        raise ValueError("Invalid or absent fixture identifier")
    return value


def read_text(flow, name, limit=200):
    value = fixture_value(flow, name)
    if not value.strip() or len(value) > limit or any(ord(char) < 32 for char in value):
        raise ValueError("Invalid or absent fixture text")
    return value


class FixtureScope:
    def __init__(self, flow):
        self.flow = flow
        self.room = read_id(flow, "ROOM_ID") if flow in ROOM_FLOWS else None
        self.message = read_id(flow, "MESSAGE_ID") if flow in {
            "exact-message", "thread", "notification-rest",
        } else None
        self.parent = (read_id(flow, "PARENT_ID")
                       if flow == "thread" or flow == "exact-message" and fixture_value(flow, "PARENT_ID")
                       else None)
        self.person = read_id(flow, "SENDER_ID") if flow in {"notification-rest", "rest-poll"} else None
        self.peer = read_id(flow, "PEER_ID") if flow == "direct-presence" else None
        self.meeting = read_id(flow, "MEETING_ID") if flow == "meeting-details" else None
        self.email = read_text(flow, "PERSON_EMAIL").strip().lower() if flow == "person-profile" else None
        if self.flow == "person-profile" and not re.fullmatch(r"[^@\s]+@[^@\s]+", self.email):
            raise ValueError("Invalid fixture address")
        self.marker = read_text(flow, "TEXT") if flow in {
            "history", "exact-message", "thread", "memberships", "notification-rest", "rest-poll",
        } else None
        self.content = read_id(flow, "CONTENT_ID") if flow == "attachment" else None
        self.poll_message_ids = set()

    def browser_config(self):
        return {key: value for key, value in {
            "flow": self.flow, "room": self.room, "message": self.message,
            "parent": self.parent, "meeting": self.meeting, "email": self.email,
            "marker": self.marker, "content": self.content,
        }.items() if value is not None}

    def permits(self, uri, *, continuation=False):
        path = unquote(uri.path)
        params = parse_qs(uri.query, keep_blank_values=True)
        if self.flow == "self-profile":
            return path == "/v1/people/me" and not params
        if self.flow == "person-profile":
            return path == "/v1/people" and params == {
                "email": [self.email], "max": ["10"],
            }
        if self.flow == "meeting-details":
            return path == "/v1/meetings/" + self.meeting and not params
        if self.flow == "attachment":
            return path == "/v1/contents/" + self.content and not params
        if self.flow in {"room-details", "group-status"}:
            return path == "/v1/rooms/" + self.room and not params
        if self.flow == "direct-presence":
            if path in {"/v1/people/me", "/v1/people/" + self.peer}:
                return not params
        if self.flow in {"memberships", "direct-presence"}:
            return (path == "/v1/memberships" and params.get("roomId") == [self.room]
                    and (continuation or params == {"roomId": [self.room], "max": ["100"]}))
        if self.flow == "rest-poll":
            if path == "/v1/rooms":
                return params == {"max": ["100"], "sortBy": ["lastactivity"]}
            if path == "/v1/messages":
                return params == {"max": ["100"], "roomId": [self.room]}
            if path.startswith("/v1/messages/"):
                return not params and path.split("/")[-1] in self.poll_message_ids
        if self.flow in {"notification-rest", "rest-poll"}:
            if path == "/v1/people/" + self.person:
                return params in ({}, {"callingData": ["false"]})
            return not params and path in {
                "/v1/people/me",
                "/v1/rooms/" + self.room, "/v1/messages/" + (self.message or ""),
            }
        if path == "/v1/people/me":
            return self.flow != "recovery" and not params
        if path.startswith("/v1/messages/"):
            return not params and path[len("/v1/messages/"):] in (self.message, self.parent)
        if path != "/v1/messages" or params.get("roomId") != [self.room]:
            return False
        if "parentId" in params:
            return (self.parent is not None and params["parentId"] == [self.parent]
                    and (continuation or params == {
                        "roomId": [self.room], "parentId": [self.parent], "max": ["50"],
                    }))
        before = params.get("before", [])
        page_sizes = (["20"],) if self.flow == "recovery" else (["20"], ["50"])
        return (continuation or (params.get("max") in page_sizes
                and set(params).issubset({"roomId", "max", "before"})
                and ("before" not in params or len(before) == 1 and re.fullmatch(
                    r"\d{4}-\d{2}-\d{2}T[0-9:.]+Z?", before[0],
                ))))

    def verify_response_scope(self, path, body, link):
        # Protect requested identifiers if a fixture ID was mistyped. A valid
        # response is forwarded verbatim, including any SDK-incompatible shape.
        if self.room is None or (not path.startswith("/v1/messages") and self.flow != "rest-poll"):
            return
        try:
            data = json.loads(body)
        except (TypeError, ValueError):
            return
        if not isinstance(data, dict):
            return
        if self.flow == "rest-poll" and path == "/v1/rooms":
            rows = data.get("items")
            if (link or not isinstance(rows, list) or len(rows) != 1
                    or not isinstance(rows[0], dict) or rows[0].get("id") != self.room):
                raise ValueError("REST polling requires a dedicated single-room fixture account")
        if path.startswith("/v1/messages/"):
            if data.get("roomId") not in (None, self.room):
                raise ValueError("Fixture message belongs to another room")
            if self.flow in {"notification-rest", "rest-poll"} and data.get("personId") != self.person:
                raise ValueError("Fixture message was not sent by the configured sender")
            if (self.flow in {"thread", "exact-message"} and data.get("id") == self.message
                    and (data.get("parentId") or None) != self.parent):
                raise ValueError("Fixture reply is not in the configured thread")
        elif isinstance(data.get("items"), list):
            for row in data["items"]:
                if isinstance(row, dict) and row.get("roomId") not in (None, self.room):
                    raise ValueError("Fixture page contains an unrelated room")
            if self.flow == "rest-poll":
                self.poll_message_ids.update(
                    row["id"] for row in data["items"]
                    if isinstance(row, dict) and row.get("roomId") == self.room
                    and row.get("personId") == self.person and row.get("text") == self.marker
                    and isinstance(row.get("id"), str) and ID.fullmatch(row["id"])
                )
