import json
import unittest
from unittest.mock import patch

from disposable_message import DisposableMessage


class WithDisposableMessage(unittest.TestCase):
    def setUp(self):
        self.calls = []
        self.person = "test-person"
        self.room = "test-room"
        self.extra_member = False
        self.room_is_locked = True
        self.confirm_owner = True
        self.api_identity = self.person
        self.parent_is_own = True
        values = {"WEBEX_DISPOSABLE_PERSON_ID": self.person, "WEBEX_DISPOSABLE_ROOM_ID": self.room}
        with patch.dict("os.environ", values):
            self.subject = DisposableMessage(self.exchange)

    def exchange(self, method, path, body=None):
        self.calls.append((method, path))
        data = {}
        if path == "/v1/people/me":
            data = {"id": self.api_identity, "type": "person"}
        elif path == "/v1/rooms/test-room":
            data = {"id": self.room, "type": "group", "title": "WebexLite disposable integration",
                    "isLocked": self.room_is_locked}
        elif path.startswith("/v1/memberships?"):
            data = {"items": [{"personId": self.person, "roomId": self.room}]}
            if self.extra_member:
                data["items"].append({"personId": "other-test-person", "roomId": self.room})
        elif path == "/v1/messages/test-parent" and method == "GET":
            data = {"id": "test-parent", "roomId": self.room,
                    "personId": self.person if self.parent_is_own else "other-person"}
        elif method == "POST" and path == "/v1/messages":
            data = {**body, "personId": self.person if self.confirm_owner else "someone-else",
                    "id": "new-message"}
        return 200, "application/json", "", json.dumps(data).encode()

    def post(self, *, room=None, text=None):
        return self.subject.forward("POST", "https://webexapis.com/v1/messages", {
            "roomId": room or self.room, "text": text or self.subject.marker,
        })

    def test_rejects_wrong_room_and_message_before_any_requests(self):
        with self.assertRaises(ValueError):
            self.post(room="other-room")
        with self.assertRaises(ValueError):
            self.post(text="unapproved text")
        self.assertEqual(self.calls, [])

    def test_rejects_unlocked_room_or_another_member_before_post(self):
        self.room_is_locked = False
        with self.assertRaises(ValueError):
            self.post()
        self.room_is_locked = True
        self.extra_member = True
        with self.assertRaises(ValueError):
            self.post()
        self.assertTrue(all(method == "GET" for method, _ in self.calls))

    def test_rejects_a_different_saved_identity_before_post(self):
        self.api_identity = "unexpected-test-person"
        with self.assertRaises(ValueError):
            self.post()
        self.assertEqual(self.calls, [("GET", "/v1/people/me")])

    def test_cleanup_only_deletes_the_new_message(self):
        self.post()
        with self.assertRaises(ValueError):
            self.post()
        with self.assertRaises(ValueError):
            self.subject.forward("DELETE", "https://webexapis.com/v1/messages/preexisting", None)
        self.assertTrue(self.subject.cleanup())
        self.assertTrue(self.subject.cleanup())
        self.assertEqual(
            [call for call in self.calls if call[0] == "DELETE"],
            [("DELETE", "/v1/messages/new-message")],
        )

    def test_thread_reply_revalidates_parent_and_cleans_only_the_new_reply(self):
        values = {"WEBEX_DISPOSABLE_PERSON_ID": self.person, "WEBEX_DISPOSABLE_ROOM_ID": self.room,
                  "WEBEX_DISPOSABLE_PARENT_ID": "test-parent"}
        with patch.dict("os.environ", values):
            subject = DisposableMessage(self.exchange, threaded=True)
        body = {"roomId": self.room, "parentId": "test-parent", "text": subject.marker}
        self.parent_is_own = False
        with self.assertRaises(ValueError):
            subject.forward("POST", "https://webexapis.com/v1/messages", body)
        self.assertNotIn(("POST", "/v1/messages"), self.calls)
        self.parent_is_own = True
        subject.forward("POST", "https://webexapis.com/v1/messages", body)
        with self.assertRaises(ValueError):
            subject.forward("DELETE", "https://webexapis.com/v1/messages/test-parent", None)
        self.assertTrue(subject.cleanup())
        self.assertEqual([path for method, path in self.calls if method == "DELETE"],
                         ["/v1/messages/new-message"])

    def test_cleanup_does_not_delete_with_unverified_create_response(self):
        self.confirm_owner = False
        with self.assertRaises(ValueError):
            self.post()
        self.assertTrue(self.subject.cleanup())
        self.assertNotIn("DELETE", [method for method, _ in self.calls])


if __name__ == "__main__":
    unittest.main()
