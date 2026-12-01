import XCTest

@testable import SinchPushSocket

/// R1 (H19): a tapped sealed push reaches JS once its push listener is ready, however early the tap came.
final class SinchPushLaunchTapsTests: XCTestCase {
  private func message(_ id: String) -> NSDictionary { ["data": ["sinch.push.message_id": id], "tapped": true] }

  private func ids(_ messages: [NSDictionary]) -> [String] {
    messages.compactMap { ($0["data"] as? [String: String])?["sinch.push.message_id"] }
  }

  func testATapBeforeJsIsReadyWaitsAndIsEmittedOnceWhenTheListenerIsAdded() {
    let taps = SinchPushLaunchTaps()
    var emitted = 0
    taps.handOff(message("m1"), emit: { emitted += 1 })
    taps.handOff(message("m2"), emit: nil)  // the early delegate has no module
    XCTAssertEqual(emitted, 0, "nobody to receive it yet")

    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertEqual(ids(delivered), ["m1", "m2"], "oldest first")

    var again: [NSDictionary] = []
    taps.markReady { again.append($0) }
    XCTAssertTrue(again.isEmpty, "once")
  }

  func testATapOnceJsIsReadyIsEmittedAtOnceAndNotKept() {
    let taps = SinchPushLaunchTaps()
    taps.markReady { _ in XCTFail("nothing was kept") }
    var emitted = 0
    taps.handOff(message("m1"), emit: { emitted += 1 })
    XCTAssertEqual(emitted, 1)
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertTrue(delivered.isEmpty, "an emitted tap is not kept")
  }

  func testWithoutAnEmitBlockATapIsKeptUntilJsIsReady() {
    let taps = SinchPushLaunchTaps()
    taps.handOff(message("m1"), emit: nil)
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertEqual(ids(delivered), ["m1"])
  }

  func testWithoutAnEmitBlockATapGoesToTheListenerGivenAtMarkReadyOnceJsIsReady() {
    let taps = SinchPushLaunchTaps()
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    taps.handOff(message("m1"), emit: nil)
    XCTAssertEqual(ids(delivered), ["m1"], "the remembered sink")
    var again: [NSDictionary] = []
    taps.markReady { again.append($0) }
    XCTAssertTrue(again.isEmpty, "emitted, not kept")
  }

  func testAFetchedTapContentWithNoListenerIsKeptAndDeliveredOnceTheListenerIsAdded() {
    // The tapped hint's fetch ended before JS had a listener (cold start): the content is not lost.
    let taps = SinchPushLaunchTaps()
    let otp = SinchPushLaunchOtpHint()
    var otpEmitted = 0
    let update: [String: Any] = [
      "data": ["sinch.push.message_id": "m1", "k": "v"], "source": "apns", "update": true, "title": "Real",
    ]
    SinchPushTappedContent.deliver(
      message: update, data: ["sinch.push.message_id": "m1", "k": "v"], taps: taps, otpHints: otp
    ) { _ in otpEmitted += 1 }
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertEqual(delivered.count, 1)
    XCTAssertEqual(delivered.first?["tapped"] as? Bool, true)
    XCTAssertEqual(delivered.first?["update"] as? Bool, true)
    XCTAssertEqual(delivered.first?["title"] as? String, "Real")
    XCTAssertEqual(ids(delivered), ["m1"])
    XCTAssertEqual(otpEmitted, 0)
  }

  func testAFetchedTapContentThatEndsAfterTheListenerIsReadyIsEmittedAtOnce() {
    let taps = SinchPushLaunchTaps()
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    SinchPushTappedContent.deliver(
      message: ["data": ["sinch.push.message_id": "m1"], "update": true], data: ["sinch.push.message_id": "m1"],
      taps: taps, otpHints: SinchPushLaunchOtpHint()
    ) { _ in }
    XCTAssertEqual(ids(delivered), ["m1"])
    XCTAssertEqual(delivered.first?["tapped"] as? Bool, true)
  }

  func testAFetchedTapContentAfterTheListenerWentIsKeptAgain() {
    let taps = SinchPushLaunchTaps()
    taps.markReady { _ in XCTFail("JS is gone") }
    taps.jsGone()
    SinchPushTappedContent.deliver(
      message: ["data": ["sinch.push.message_id": "m1"], "update": true], data: ["sinch.push.message_id": "m1"],
      taps: taps, otpHints: SinchPushLaunchOtpHint()
    ) { _ in }
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertEqual(ids(delivered), ["m1"])
  }

  private let otpData = [
    "owner": "sinch", "sinch.push.subscriber_id": "sub-1", "sinch.push.kind": "otp",
    "sinch.push.message_id": "otp-1", "sinch.push.otp.code": "123456",
  ]

  func testATappedHintThatOpenedToAnOtpTakesTheOtpHintPathAndNeverTheGenericEvent() {
    // A sealed OTP: only the message id of a verified one is kept for JS's OTP listener, never the code.
    let taps = SinchPushLaunchTaps()
    let otp = SinchPushLaunchOtpHint()
    var emittedUserInfo: [NSDictionary] = []
    SinchPushTappedContent.deliver(
      message: ["data": otpData, "update": true], data: otpData, taps: taps, otpHints: otp
    ) { emittedUserInfo.append($0) }
    XCTAssertTrue(emittedUserInfo.isEmpty, "JS is not ready: the hint is kept")
    XCTAssertEqual(otp.consume(), "otp-1", "the S7 buffer, like a tapped OTP notification")
    var generic: [NSDictionary] = []
    taps.markReady { generic.append($0) }
    XCTAssertTrue(generic.isEmpty, "never the generic event")
  }

  func testRetirementDropsOnlyGenerationTaggedOtpTaps() {
    let hints = SinchPushLaunchOtpHint()
    hints.handOff("opened", generation: "retired") { XCTFail("listener is not ready") }
    hints.retire(["retired"])
    XCTAssertNil(hints.consume())

    hints.jsGone()
    hints.handOff("ordinary") { XCTFail("listener is not ready") }
    hints.retire(["retired"])
    XCTAssertEqual(hints.consume(), "ordinary")
  }

  func testATappedOtpWhoseListenerIsReadyIsEmittedWithoutTheCode() {
    let otp = SinchPushLaunchOtpHint()
    XCTAssertNil(otp.consume())  // JS's OTP listener is ready
    var emittedUserInfo: [NSDictionary] = []
    SinchPushTappedContent.deliver(
      message: ["data": otpData, "update": true], data: otpData, taps: SinchPushLaunchTaps(), otpHints: otp
    ) { emittedUserInfo.append($0) }
    XCTAssertEqual(emittedUserInfo.count, 1)
    XCTAssertEqual(emittedUserInfo.first?["sinch.push.message_id"] as? String, "otp-1")
    XCTAssertNil(emittedUserInfo.first?["sinch.push.otp.code"])
  }

  func testAddThenRemoveBeforeTheMainQueueRunsNeverLeavesJsReady() {
    let taps = SinchPushLaunchTaps()
    taps.markReadyAfterMainQueueSetup { _ in XCTFail("the listener was removed again") }
    taps.jsGone()  // the removal comes before the queued ready signal
    let drained = expectation(description: "main queue ran")
    DispatchQueue.main.async { drained.fulfill() }
    wait(for: [drained], timeout: 2)
    taps.handOff(message("m1"), emit: nil)
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertEqual(ids(delivered), ["m1"], "kept, not emitted to nobody")
  }

  func testWhenJsIsGoneTapsWaitAgain() {
    let taps = SinchPushLaunchTaps()
    taps.markReady { _ in }
    taps.jsGone()
    var emitted = 0
    taps.handOff(message("m1"), emit: { emitted += 1 })
    XCTAssertEqual(emitted, 0)
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertEqual(ids(delivered), ["m1"])
  }

  func testAWipeDropsTheKeptTapsOfThePreviousUserAndKeepsReadiness() {
    let taps = SinchPushLaunchTaps()
    taps.handOff(message("m-a"), emit: nil)
    taps.clear()
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertTrue(delivered.isEmpty, "user A's tap never reaches user B")
    taps.clear()
    taps.handOff(message("m-b"), emit: nil)
    XCTAssertEqual(ids(delivered), ["m-b"], "still ready after a wipe")
  }

  func testTheBufferIsBoundedOldestFirst() {
    let taps = SinchPushLaunchTaps()
    for index in 0..<(SinchPushLaunchTaps.capacity + 3) { taps.handOff(message("m\(index)"), emit: nil) }
    var delivered: [NSDictionary] = []
    taps.markReady { delivered.append($0) }
    XCTAssertEqual(delivered.count, SinchPushLaunchTaps.capacity)
    XCTAssertEqual(ids(delivered).first, "m3")
    XCTAssertEqual(ids(delivered).last, "m\(SinchPushLaunchTaps.capacity + 2)")
  }

  func testTheMainQueueFormEmitsAfterTheModulesMainQueueSetup() {
    let taps = SinchPushLaunchTaps()
    taps.handOff(message("m1"), emit: nil)
    let done = expectation(description: "emitted")
    taps.markReadyAfterMainQueueSetup { delivered in
      XCTAssertTrue(Thread.isMainThread)
      XCTAssertEqual(delivered["tapped"] as? Bool, true)
      done.fulfill()
    }
    wait(for: [done], timeout: 2)
  }
}
