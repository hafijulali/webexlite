import XCTest
@testable import Runner

class RunnerTests: XCTestCase {

  private let uid = "98d659b8-bc15-4822-992e-218a6ec7ea84"
  private let room = "ab8a3c4b-00f1-43d8-a6b1-1c9caa1dd404"
  private let message = "8b65ff2a-0570-42f8-b66f-8f3cf834ddea"

  private func lease(epoch: Int = 1) -> AppleAlertLease {
    AppleAlertLease(uid: uid, epoch: epoch, person: "fixture", access: "synthetic",
                    expiry: 500, enabled: true, rooms: [:])
  }

  func testReservationSurvivesRestartAndRenewal() throws {
    var state = AppleAlertState()
    state.replacePrincipal(lease().principal, now: 100)
    state.cursor = "synthetic page"
    state.lastCompleted = 105
    let key = "\(uid)/1/\(room)/\(message)"
    XCTAssertGreaterThan(state.reserve(key, now: 110), 0)
    let data = try JSONEncoder().encode(state)
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("\"access\""))
    var restored = try JSONDecoder().decode(AppleAlertState.self, from: data)
    let oldScope = restored.scope
    restored.replacePrincipal(lease().principal, now: 120)
    XCTAssertNotEqual(restored.scope, oldScope)
    XCTAssertEqual(restored.cursor, "synthetic page")
    XCTAssertEqual(restored.since, 100)
    XCTAssertEqual(restored.lastCompleted, 105)
    XCTAssertEqual(restored.reserve(key, now: 121), 0)
  }

  func testAccountEpochChangeFencesOldWindowAndTap() {
    var state = AppleAlertState()
    state.replacePrincipal(lease().principal, now: 100)
    state.cursor = "old page"
    state.deferUntil = 123
    state.lastCompleted = 105
    let key = "\(uid)/1/\(room)/\(message)"
    let roomID = Data("ciscospark://us/ROOM/\(room)".utf8).base64EncodedString()
    let tap = ["version": "1", "roomId": roomID, "accountUid": uid,
               "notificationEpoch": "1", "eventId": UUID().uuidString.lowercased()]
    XCTAssertTrue(AppleMessageAlerts.validKey(key, principal: lease().principal))
    XCTAssertTrue(AppleMessageAlerts.validTap(tap, for: lease(), key: key))
    state.replacePrincipal(lease(epoch: 2).principal, now: 200)
    XCTAssertNil(state.cursor)
    XCTAssertEqual(state.since, 200)
    XCTAssertEqual(state.deferUntil, 0)
    XCTAssertNil(state.lastCompleted)
    XCTAssertFalse(AppleMessageAlerts.validKey(key, principal: lease(epoch: 2).principal))
    XCTAssertFalse(AppleMessageAlerts.validTap(tap, for: lease(epoch: 2), key: key))
  }

  func testForegroundReplayHandlesBackgroundReservationAfterExpiryOrDisabledRefresh() {
    let account = lease()
    let key = "\(account.principal)\(room)/\(message)"
    var state = AppleAlertState()
    state.replacePrincipal(account.principal, now: 100)
    XCTAssertGreaterThan(state.reserve(key, now: 110), 0)
    XCTAssertTrue(account.usable(at: 120))
    XCTAssertFalse(account.usable(at: 500))

    // With no scheduler or Keychain dependency, the foreground handler can
    // read the reservation with an expired credential or refresh disabled.
    for now in [Int64(120), 500] {
      XCTAssertEqual(AppleMessageAlerts.foregroundReservation(
        key, activePrincipal: account.principal, now: now, load: { state },
        save: { _ in XCTFail("Replay must not write another reservation"); return false }
      ), 0)
    }
  }

  func testVisibleMessageRetirementWhileRenewalIsPending() {
    let account = lease()
    let key = "\(account.principal)\(room)/\(message)"
    var state = AppleAlertState()
    state.replacePrincipal(account.principal, now: 100)
    let previousScope = state.scope
    state.replacePrincipal(account.principal, now: 120)
    XCTAssertNotEqual(state.scope, previousScope)

    let id = AppleMessageAlerts.foregroundReservation(
      key, activePrincipal: account.principal, now: 121, load: { state },
      save: { state = $0; return true }
    )
    XCTAssertGreaterThan(id ?? -1, 0)
    XCTAssertEqual(state.reserve(key, now: 130), 0)
  }

  func testForegroundReservationRequiresCurrentOwnerAndAccessibleStore() {
    let account = lease()
    let key = "\(account.principal)\(room)/\(message)"
    var state = AppleAlertState()
    state.replacePrincipal(account.principal, now: 100)
    XCTAssertGreaterThan(state.reserve(key, now: 110), 0)
    let otherPrincipal = "34f114b6-7212-4857-bf93-c357fa2c9920/1/"
    let shouldNotSave: (AppleAlertState) -> Bool = { _ in
      XCTFail("Unowned or invalid keys must not write reservations")
      return false
    }
    for principal in [nil, otherPrincipal, lease(epoch: 2).principal] {
      XCTAssertNil(AppleMessageAlerts.foregroundReservation(
        key, activePrincipal: principal, now: 120, load: { state }, save: shouldNotSave
      ))
    }
    XCTAssertNil(AppleMessageAlerts.foregroundReservation(
      "\(otherPrincipal)\(room)/\(message)", activePrincipal: otherPrincipal,
      now: 120, load: { state }, save: shouldNotSave
    ))
    for snapshot in [nil, AppleAlertState()] {
      XCTAssertNil(AppleMessageAlerts.foregroundReservation(
        key, activePrincipal: account.principal, now: 120, load: { snapshot }, save: shouldNotSave
      ))
    }
    XCTAssertNil(AppleMessageAlerts.foregroundReservation(
      "\(account.principal)\(room.uppercased())/\(message)",
      activePrincipal: account.principal, now: 120, load: { state }, save: shouldNotSave
    ))
  }

  func testNotificationUsesExistingPluginPayloadAndMessagesChannel() throws {
    let roomID = Data("ciscospark://us/ROOM/\(room)".utf8).base64EncodedString()
    let tap = ["version": "1", "roomId": roomID, "accountUid": uid,
               "notificationEpoch": "1", "eventId": UUID().uuidString.lowercased()]
    for (preview, expected) in [
      ("Synthetic preview", "Synthetic preview"),
      ("Release & review", "Release & review"),
      ("New attachment", "New attachment"),
      (nil, "Message content unavailable"),
    ] {
      let notice = AppleMessageAlerts.notification(id: 1_500_000_001, tap: tap, body: preview)
      let json = try XCTUnwrap(notice.content.userInfo["notificationJson"] as? String)
      let model = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
      )
      let content = try XCTUnwrap(model["content"] as? [String: Any])
      XCTAssertEqual(content["payload"] as? [String: String], tap)
      XCTAssertEqual(content["channelKey"] as? String, "basic_channel")
      XCTAssertEqual(content["body"] as? String, expected)
      XCTAssertEqual(notice.identifier, "1500000001")
      XCTAssertEqual(notice.content.body, expected)
    }
  }

}
