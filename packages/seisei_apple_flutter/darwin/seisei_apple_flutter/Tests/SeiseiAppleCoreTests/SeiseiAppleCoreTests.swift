import Foundation
import XCTest

@testable import SeiseiAppleCore

final class SeiseiAppleRequestTests: XCTestCase {
  func testParsesEveryField() throws {
    let request = try SeiseiAppleRequest.parse([
      "requestId": NSNumber(value: 7),
      "prompt": "Hi",
      "instructions": "Be brief.",
      "temperature": NSNumber(value: 0.5),
      "maximumResponseTokens": NSNumber(value: 64),
      "schema": "{\"type\":\"object\"}",
      "sessionId": "chat-1",
    ] as [String: Any])

    XCTAssertEqual(
      request,
      SeiseiAppleRequest(
        requestId: 7,
        prompt: "Hi",
        instructions: "Be brief.",
        temperature: 0.5,
        maximumResponseTokens: 64,
        schemaJSON: Data("{\"type\":\"object\"}".utf8),
        sessionId: "chat-1"
      )
    )
  }

  func testLeavesOptionalFieldsUnset() throws {
    let request = try SeiseiAppleRequest.parse(["prompt": "Hi"])
    XCTAssertEqual(request, SeiseiAppleRequest(prompt: "Hi"))
  }

  func testRejectsAMissingPrompt() {
    XCTAssertThrowsError(try SeiseiAppleRequest.parse(["schema": "{}"])) {
      XCTAssertEqual(($0 as? SeiseiAppleBridgeError)?.code, "invalid_arguments")
    }
    XCTAssertThrowsError(try SeiseiAppleRequest.parse(nil))
  }

  func testReadsCancelAndCloseArguments() {
    XCTAssertEqual(seiseiAppleRequestId(["requestId": NSNumber(value: 3)]), 3)
    XCTAssertNil(seiseiAppleRequestId("nope"))
    XCTAssertEqual(seiseiAppleSessionId(["sessionId": "s"]), "s")
    XCTAssertNil(seiseiAppleSessionId([:] as [String: Any]))
  }
}

private struct FakeGenerationError: Error, CustomStringConvertible {
  let description: String
}

/// Describes itself in prose, as the iOS 27 errors do.
private enum FakeModelError: Error, CustomDebugStringConvertible {
  case guardrailViolation(String)
  case refusal(String)
  case rateLimited(String)
  case contextSizeExceeded(String)
  case timeout(String)
  case unsupportedCapability(String)

  var debugDescription: String { "The request failed." }
}

final class SeiseiAppleErrorCodeTests: XCTestCase {
  func testMapsGenerationErrorsByDescription() {
    let cases = [
      "guardrailViolation(context)": "refused",
      "refusal(…)": "refused",
      "rateLimited(context)": "rate_limited",
      "concurrentRequests(context)": "rate_limited",
      "exceededContextWindowSize(context)": "context_window_exceeded",
      "decodingFailure(context)": "decode_failed",
      "assetsUnavailable(context)": "generation_failed",
    ]
    for (description, code) in cases {
      XCTAssertEqual(
        seiseiAppleErrorCode(for: FakeGenerationError(description: description)),
        code,
        description
      )
    }
  }

  func testMapsErrorsThatDescribeThemselvesInProseByCaseName() {
    let cases: [(FakeModelError, String)] = [
      (.guardrailViolation(""), "refused"),
      (.refusal(""), "refused"),
      (.rateLimited(""), "rate_limited"),
      (.contextSizeExceeded(""), "context_window_exceeded"),
      (.timeout(""), "timeout"),
      (.unsupportedCapability(""), "generation_failed"),
    ]
    for (error, code) in cases {
      XCTAssertEqual(seiseiAppleErrorCode(for: error), code)
    }
  }

  func testMapsCancellationAndBridgeErrors() {
    XCTAssertEqual(seiseiAppleErrorCode(for: CancellationError()), "cancelled")
    XCTAssertEqual(
      seiseiAppleErrorCode(
        for: SeiseiAppleBridgeError(code: "invalid_arguments", message: "")
      ),
      "invalid_arguments"
    )
  }
}

final class SeiseiAppleStreamTests: XCTestCase {
  func testTextDeltaSendsOnlyNewText() {
    var delta = SeiseiAppleTextDelta()
    XCTAssertEqual(delta.next("Hel"), "Hel")
    XCTAssertEqual(delta.next("Hello"), "lo")
    XCTAssertEqual(delta.next("Hello"), "")
    // A rewrite of earlier text is sent whole.
    XCTAssertEqual(delta.next("Help"), "Help")
    XCTAssertEqual(delta.content, "Help")
  }

  func testTextDeltaExtendsTheLastCharacter() {
    var delta = SeiseiAppleTextDelta()
    XCTAssertEqual(delta.next("Hi \u{1F44B}"), "Hi \u{1F44B}")
    XCTAssertEqual(delta.next("Hi \u{1F44B}\u{1F3FD}!"), "\u{1F3FD}!")
  }

  func testEventsCarryTheirRequestId() {
    let chunk = SeiseiAppleStreamEvent.chunk(4, "a")
    XCTAssertEqual(chunk["requestId"] as? Int, 4)
    XCTAssertEqual(chunk["type"] as? String, "chunk")
    XCTAssertEqual(chunk["value"] as? String, "a")

    let done = SeiseiAppleStreamEvent.done(4, nil)
    XCTAssertEqual(done["type"] as? String, "done")
    XCTAssertTrue(done["value"] is NSNull)

    let error = SeiseiAppleStreamEvent.error(
      5,
      FakeGenerationError(description: "rateLimited(context)")
    )
    XCTAssertEqual(error["requestId"] as? Int, 5)
    XCTAssertEqual(error["type"] as? String, "error")
    XCTAssertEqual(error["code"] as? String, "rate_limited")
    XCTAssertEqual(error["message"] as? String, "rateLimited(context)")
  }
}

final class SeiseiAppleTaskRegistryTests: XCTestCase {
  func testCancelsOneRequestAndLeavesTheOthers() {
    let registry = SeiseiAppleTaskRegistry()
    var cancelled: [Int] = []
    registry.register(1) { cancelled.append(1) }
    registry.register(2) { cancelled.append(2) }

    registry.cancel(1)

    XCTAssertEqual(cancelled, [1])
    XCTAssertEqual(registry.count, 1)
    registry.cancel(1)
    XCTAssertEqual(cancelled, [1], "a second cancel does nothing")
  }

  func testFinishForgetsWithoutCancelling() {
    let registry = SeiseiAppleTaskRegistry()
    var cancelled = false
    registry.register(1) { cancelled = true }
    registry.finish(1)
    registry.cancel(1)
    XCTAssertFalse(cancelled)
    XCTAssertEqual(registry.count, 0)
  }

  func testCancelAllStopsEverything() {
    let registry = SeiseiAppleTaskRegistry()
    var cancelled = Set<Int>()
    for id in 0..<3 {
      registry.register(id) { cancelled.insert(id) }
    }
    registry.cancelAll()
    XCTAssertEqual(cancelled, [0, 1, 2])
    XCTAssertEqual(registry.count, 0)
  }

  func testReusingAnIdCancelsTheEarlierWork() {
    let registry = SeiseiAppleTaskRegistry()
    var cancelled: [String] = []
    registry.register(1) { cancelled.append("first") }
    registry.register(1) { cancelled.append("second") }
    XCTAssertEqual(cancelled, ["first"])
  }
}

final class SeiseiAppleSessionStoreTests: XCTestCase {
  final class Session {}

  func testReusesANamedSession() {
    let store = SeiseiAppleSessionStore<Session>()
    var made = 0
    let make = { () -> Session in
      made += 1
      return Session()
    }
    let first = store.session(for: "chat", make: make)
    let second = store.session(for: "chat", make: make)
    XCTAssertTrue(first === second)
    XCTAssertEqual(made, 1)
  }

  func testMakesAFreshSessionWithoutAnId() {
    let store = SeiseiAppleSessionStore<Session>()
    let first = store.session(for: nil) { Session() }
    let second = store.session(for: nil) { Session() }
    XCTAssertFalse(first === second)
    XCTAssertEqual(store.count, 0)
  }

  func testClosingStartsANewTranscript() {
    let store = SeiseiAppleSessionStore<Session>()
    let first = store.session(for: "chat") { Session() }
    store.close("chat")
    let second = store.session(for: "chat") { Session() }
    XCTAssertFalse(first === second)
    XCTAssertEqual(store.count, 1)
  }
}
