import Flutter
import UIKit
import XCTest

@testable import Runner

/// Private push on iOS (arch-private-push.md 6.2). `pushKey`, `messageD` and
/// `callRingVectorD` come from
/// src/client/calltype_protocol/test/vectors/push_seal_v1.json ("pushData"),
/// the vectors every implementation checks; `ringD` is the same key and
/// cipher with the payload the API server sends for a ring (type
/// `incoming_call`), made by `PushDataCipher.encrypt` with the nonce
/// 01..0c. NOT run on the developer host (Linux, no Xcode): status in
/// docs/acceptance/private-push.md.
class RunnerTests: XCTestCase {

  let pushKey = PushDataCrypto.base64UrlDecode("G2pczPkBKb-SBq2PtMqHhR9l1jdKM-yTyCQb-ooy1CA")!
  let messageD =
    "_YDYyhqTBFul5F5G0ncmjZg9wzxqMexqTBr1cBnBZxDaGMh8dRUCb6HM7e3xZBLYmGwucWhJQ3m0wm5Y8Ri6z-AVo0Gym4540d-1zWxK6gjLAtzvPyB36j6hcgerKGTGy_3D20bTmC1hwILJrP0DuXt5"
  let callRingVectorD =
    "Wf1ArIQLSHnbzrGZ4YfZmC6R9TMyVUAlsALWpiZNfp4A1L64R2Z52V9hS1ZE0iiotK5RLUWKfdzsY9mtBz2_bf37njO1JpMqHDAms-3J-7Lkb-cZnXRm2U0A-bZAtw3GGR1p33TOVHlgAc8LVqCjkxQvBzBwF12s9WX5GQ2h6QhHNUdomqhUVx8JqUlzeWhYMNCe8rLDYf8VttzdrUU"
  let ringD =
    "AQIDBAUGBwgJCgsMysOqIkG6boJnOqdoVmPZUhU5AEhx6q59ZAn77Oi20disbNY4R-pl_KluYTvwupVgY8EGhJ5wuwQl_vynUdp5hfOwqlGDgVc9qaJvm9YqMtXvfr7gB5rUXXw2mFbZ9pyUGUtkeGzMax53uqFE6n3X7wJAcaRSHT_PafpBvhdYTwJz9R9TJZ0nS7LeN0ZNaDkXHaCyZrPh"
  let callId = "c0110000-0000-4000-8000-000000000003"
  let conversationId = "8a1d0000-0000-4000-8000-000000000002"

  func testDecryptsTheSharedVectors() {
    XCTAssertEqual(
      PushDataCrypto.decrypt(messageD, key: pushKey),
      ["type": "group_message", "conversationId": "91aa0000-0000-4000-8000-000000000001"])
    XCTAssertEqual(
      PushDataCrypto.decrypt(callRingVectorD, key: pushKey),
      ["type": "call_ring", "conversationId": conversationId, "callId": callId])
  }

  func testRefusesTamperedDataAndWrongKeys() {
    var tampered = Array(messageD)
    tampered[20] = tampered[20] == "A" ? "B" : "A"
    XCTAssertNil(PushDataCrypto.decrypt(String(tampered), key: pushKey))
    XCTAssertNil(PushDataCrypto.decrypt(messageD, key: Foundation.Data(repeating: 7, count: 32)))
    XCTAssertNil(PushDataCrypto.decrypt(messageD, key: Foundation.Data(repeating: 7, count: 16)))
    XCTAssertNil(PushDataCrypto.decrypt("", key: pushKey))
  }

  /// The call id CallKit gets is the CLEAR one, so the call rings with and
  /// without a readable key; the key only adds the conversation. (The report
  /// itself happens synchronously in the PushKit callback, see AppDelegate;
  /// that part needs a device: docs/acceptance/private-push.md.)
  func testVoipRingWithAndWithoutReadableKey() {
    let payload: [AnyHashable: Any] = ["v": "2", "k": "ring", "callId": callId, "d": ringD]
    XCTAssertEqual(
      AppDelegate.voipRing(from: payload, pushKey: pushKey),
      VoipRing(callId: callId, conversationId: conversationId, cancel: false))
    XCTAssertEqual(
      AppDelegate.voipRing(from: payload, pushKey: nil),
      VoipRing(callId: callId, conversationId: nil, cancel: false))
  }

  func testVoipRingIgnoresDataOfAnotherKind() {
    // `call_ring` is not what the server sends for a ring: not trusted.
    let payload: [AnyHashable: Any] = [
      "v": "2", "k": "ring", "callId": callId, "d": callRingVectorD,
    ]
    XCTAssertEqual(
      AppDelegate.voipRing(from: payload, pushKey: pushKey),
      VoipRing(callId: callId, conversationId: nil, cancel: false))
  }

  func testVoipRingV1IsUnchanged() {
    let payload: [AnyHashable: Any] = [
      "type": "incoming_call", "callId": "call-1", "conversationId": "peer-1", "v": "1",
    ]
    XCTAssertEqual(
      AppDelegate.voipRing(from: payload, pushKey: nil),
      VoipRing(callId: "call-1", conversationId: "peer-1", cancel: false))
  }

  func testVoipCancelIsRecognised() {
    let payload: [AnyHashable: Any] = ["v": "2", "k": "cancel", "callId": "call-2", "d": "x"]
    XCTAssertTrue(AppDelegate.voipRing(from: payload, pushKey: pushKey).cancel)
  }

  func testRingUUIDOfAUuidCallIdIsTheCallId() {
    XCTAssertEqual(AppDelegate.ringUUID(for: callId).uuidString.lowercased(), callId)
  }
}
