import Foundation
import XCTest

@testable import CommishKit

let appKey = "cm_app_" + String(repeating: "K", count: 43)

/// A transport that answers from a list and keeps what it was sent.
final class Recorder: Transport, @unchecked Sendable {
    enum Reply {
        case answer(Int, String, [String: String] = [:])
        case failure(URLError.Code)
        case other(any Error)
    }

    private let lock = NSLock()
    private var replies: [Reply]
    private var sent: [URLRequest] = []

    init(_ replies: Reply...) { self.replies = replies }

    var requests: [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return sent
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let reply: Reply = {
            lock.lock()
            defer { lock.unlock() }
            sent.append(request)
            return replies.isEmpty ? .failure(.unknown) : replies.removeFirst()
        }()
        switch reply {
        case let .answer(status, body, headers):
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            return (Data(body.utf8), response)
        case let .failure(code):
            throw URLError(code)
        case let .other(error):
            throw error
        }
    }
}

/// The pauses a sender asked for, in order.
final class Pauses: @unchecked Sendable {
    private let lock = NSLock()
    private var asked: [TimeInterval] = []

    var all: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    func add(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        asked.append(seconds)
    }
}

let saved = Recorder.Reply.answer(200, #"{"data":{"status":"saved"}}"#)
let unknown = Recorder.Reply.answer(200, #"{"data":{"status":"unknown_code"}}"#)

func sender(_ recorder: Recorder, key: String = appKey, pauses: Pauses = Pauses()) -> CodeSender {
    var sender = CodeSender(appKey: key, apiURL: Commish.productionAPI, transport: recorder)
    sender.pause = { pauses.add($0) }
    return sender
}

/// Runs `body` and hands back what it threw.
func thrown<T>(_ body: () async throws -> T, file: StaticString = #filePath, line: UInt = #line) async -> (any Error)? {
    do {
        _ = try await body()
        XCTFail("Nothing was thrown.", file: file, line: line)
        return nil
    } catch {
        return error
    }
}
