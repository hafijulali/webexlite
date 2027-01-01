import json
import unittest
from unittest.mock import patch
from urllib.parse import urlsplit

from fixture_scope import FixtureScope


class FixtureScopeTest(unittest.TestCase):
    def scope(self, flow, **values):
        env = {"WEBEX_FIXTURE_" + key: value for key, value in values.items()}
        with patch.dict("os.environ", env, clear=True):
            return FixtureScope(flow)

    def test_thread_stays_in_its_room_and_parent(self):
        scope = self.scope("thread", ROOM_ID="fixture-room", MESSAGE_ID="fixture-reply",
                           PARENT_ID="fixture-root", TEXT="synthetic")
        self.assertTrue(scope.permits(urlsplit(
            "/v1/messages?roomId=fixture-room&parentId=fixture-root&max=50")))
        self.assertFalse(scope.permits(urlsplit(
            "/v1/messages?roomId=fixture-room&parentId=unrelated-root&max=50")))
        self.assertFalse(scope.permits(urlsplit(
            "/v1/messages?roomId=another-room&parentId=fixture-root&cursor=next"), continuation=True))
        self.assertTrue(scope.permits(urlsplit("/v1/messages/fixture-reply")))
        self.assertFalse(scope.permits(urlsplit("/v1/messages/unknown-message")))

    def test_mismatched_message_scope_is_rejected_without_fixing_payload(self):
        scope = self.scope("thread", ROOM_ID="fixture-room", MESSAGE_ID="fixture-reply",
                           PARENT_ID="fixture-root", TEXT="synthetic")
        with self.assertRaises(ValueError):
            scope.verify_response_scope("/v1/messages/fixture-reply", json.dumps({
                "id": "fixture-reply", "roomId": "another-room", "parentId": "fixture-root",
            }), "")
        with self.assertRaises(ValueError):
            scope.verify_response_scope("/v1/messages/fixture-reply", json.dumps({
                "id": "fixture-reply", "roomId": "fixture-room", "parentId": "other-root",
            }), "")
        scope.verify_response_scope("/v1/messages", b'{"items": 1}', "")

    def test_conversation_and_recovery_have_separate_page_budgets(self):
        history = self.scope("history", ROOM_ID="fixture-room", TEXT="synthetic")
        recovery = self.scope("recovery", ROOM_ID="fixture-room")
        first_page = urlsplit("/v1/messages?roomId=fixture-room&max=50")
        self.assertTrue(history.permits(first_page))
        self.assertFalse(recovery.permits(first_page))
        self.assertFalse(history.permits(urlsplit("/v1/messages?roomId=fixture-room&max=100")))

    def test_exact_reply_parent_has_to_be_configured(self):
        scope = self.scope("exact-message", ROOM_ID="fixture-room", MESSAGE_ID="fixture-reply",
                           PARENT_ID="fixture-root", TEXT="synthetic")
        self.assertTrue(scope.permits(urlsplit("/v1/messages/fixture-root")))
        self.assertFalse(scope.permits(urlsplit("/v1/messages/unknown-parent")))

    def test_notification_rejects_other_sender(self):
        scope = self.scope("notification-rest", ROOM_ID="fixture-room", MESSAGE_ID="fixture-message",
                           SENDER_ID="fixture-sender", TEXT="synthetic")
        self.assertFalse(scope.permits(urlsplit("/v1/people/other-sender")))
        with self.assertRaises(ValueError):
            scope.verify_response_scope("/v1/messages/fixture-message", json.dumps({
                "id": "fixture-message", "roomId": "fixture-room", "personId": "other-sender",
            }), "")

    def test_rest_poll_discovers_only_the_seeded_incoming_message(self):
        scope = self.scope("rest-poll", ROOM_ID="fixture-room", SENDER_ID="fixture-sender",
                           TEXT="synthetic")
        with self.assertRaises(ValueError):
            scope.verify_response_scope("/v1/rooms", b'{"items":[{"id":"unrelated-room"}]}', "")
        scope.verify_response_scope("/v1/rooms", b'{"items":[{"id":"fixture-room"}]}', "")
        self.assertFalse(scope.permits(urlsplit("/v1/messages/new-fixture-message")))
        rows = [{"id": "new-fixture-message", "roomId": "fixture-room",
                 "personId": "fixture-sender", "text": "synthetic"}]
        scope.verify_response_scope("/v1/messages", json.dumps({"items": rows}), "")
        self.assertTrue(scope.permits(urlsplit("/v1/messages/new-fixture-message")))
        self.assertFalse(scope.permits(urlsplit("/v1/messages/unknown-message")))

    def test_people_lookup_never_lists_directory(self):
        scope = self.scope("person-profile", PERSON_EMAIL="fixture@example.invalid")
        self.assertTrue(scope.permits(urlsplit("/v1/people?email=fixture%40example.invalid&max=10")))
        self.assertFalse(scope.permits(urlsplit("/v1/people?max=10")))
        self.assertFalse(scope.permits(urlsplit("/v1/people?email=other%40example.invalid&max=10")))

    def test_attachment_accepts_only_exact_unsigned_content_url(self):
        scope = self.scope("attachment", CONTENT_ID="fixture-file")
        self.assertTrue(scope.permits(urlsplit("/v1/contents/fixture-file")))
        self.assertFalse(scope.permits(urlsplit("/v1/contents/fixture-file?token=x")))
        self.assertFalse(scope.permits(urlsplit("/v1/contents/another-file")))


if __name__ == "__main__":
    unittest.main()
