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
    /// Runs when a request arrives, with how many there are now.
    var arrived: (@Sendable (Int) -> Void)?
    /// Holds an answer up for as long as it runs, cancelled or not.
    var hold: (@Sendable (Int) async -> Void)?

    init(_ replies: Reply...) { self.replies = replies }
    init(list: [Reply]) { replies = list }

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
        let count = requests.count
        arrived?(count)
        await hold?(count)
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
    var sender = CodeSender(
        appKey: key, apiURL: Commish.productionAPI, transport: recorder, service: UnsupportedDevice(),
        keys: MemoryKeyStore())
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

/// Stands in for Apple's service: does what its lists say and keeps every call.
final class FakeApple: AttestService, @unchecked Sendable {
    enum Call: Equatable {
        case generate(String)
        case attest(String, Data)
        case assert(String, Data)
    }

    let isSupported = true
    private let lock = NSLock()
    private var made = 0
    private var calls: [Call] = []
    private var attestFailures: [AttestFailure?]
    private var assertFailures: [AttestFailure?]
    private var vouchedFor: Set<String> = []
    /// Holds a call up for as long as it runs.
    var hold: (@Sendable (Call) async -> Void)?

    /// Each list says how the next calls fail. `nil`, and every call after the list, succeeds.
    init(attest: [AttestFailure?] = [], assert: [AttestFailure?] = []) {
        attestFailures = attest
        assertFailures = assert
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    var all: [Call] { locked { calls } }
    var keysMade: Int { locked { made } }
    var attested: [String] { all.compactMap { if case let .attest(id, _) = $0 { return id } else { return nil } } }
    var signed: [String] { all.compactMap { if case let .assert(id, _) = $0 { return id } else { return nil } } }

    /// The ID of the first, second, … key: base64 of 32 bytes, as Apple's are.
    static func keyID(_ number: Int) -> String { Data(repeating: UInt8(number), count: 32).base64EncodedString() }

    func generateKey() async throws -> String {
        let id = locked {
            made += 1
            calls.append(.generate(Self.keyID(made)))
            return Self.keyID(made)
        }
        await hold?(.generate(id))
        return id
    }

    func attestKey(_ id: String, clientDataHash: Data) async throws -> Data {
        locked { calls.append(.attest(id, clientDataHash)) }
        // Lets another call in, as the real service does.
        await Task.yield()
        await hold?(.attest(id, clientDataHash))
        return try locked {
            if !attestFailures.isEmpty, let failure = attestFailures.removeFirst() { throw failure }
            // Apple vouches for a key once.
            guard vouchedFor.insert(id).inserted else { throw AttestFailure.keyGone }
            return Data("attestation of \(id)".utf8)
        }
    }

    func generateAssertion(_ id: String, clientDataHash: Data) async throws -> Data {
        let count = locked {
            calls.append(.assert(id, clientDataHash))
            return calls.count
        }
        await Task.yield()
        await hold?(.assert(id, clientDataHash))
        return try locked {
            if !assertFailures.isEmpty, let failure = assertFailures.removeFirst() { throw failure }
            return Data("assertion \(count)".utf8)
        }
    }
}

/// A device that can't sign, such as a simulator.
struct UnsupportedDevice: AttestService {
    let isSupported = false
    func generateKey() async throws -> String { throw AttestFailure.other }
    func attestKey(_ id: String, clientDataHash: Data) async throws -> Data { throw AttestFailure.other }
    func generateAssertion(_ id: String, clientDataHash: Data) async throws -> Data { throw AttestFailure.other }
}

/// A key store that lasts as long as the test.
final class MemoryKeyStore: KeyStore, @unchecked Sendable {
    private let lock = NSLock()
    private var kept: [String: DeviceKey]
    private var times: [String: [Date]] = [:]

    init(_ key: DeviceKey? = nil) { kept = key.map { [appKey: $0] } ?? [:] }

    func key(for appKey: String) -> DeviceKey? {
        lock.lock()
        defer { lock.unlock() }
        return kept[appKey]
    }

    func keep(_ key: DeviceKey?, for appKey: String) {
        lock.lock()
        defer { lock.unlock() }
        kept[appKey] = key
    }

    func timesMade(for appKey: String) -> [Date] {
        lock.lock()
        defer { lock.unlock() }
        return times[appKey] ?? []
    }

    func keep(timesMade: [Date], for appKey: String) {
        lock.lock()
        defer { lock.unlock() }
        times[appKey] = timesMade
    }
}

/// A clock that moves only when a test says so.
final class Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var time = Date(timeIntervalSince1970: 1_800_000_000)

    var now: Date {
        lock.lock()
        defer { lock.unlock() }
        return time
    }

    func pass(_ seconds: TimeInterval) {
        lock.lock()
        defer { lock.unlock() }
        time += seconds
    }
}

/// A task that a test's own hooks can cancel. It starts once they can.
final class Cancellable<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<T, any Error>?

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        task?.cancel()
    }

    func run(_ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let (gate, open) = AsyncStream<Void>.makeStream()
        let task = Task {
            for await _ in gate {}
            return try await work()
        }
        set(task)
        open.finish()
        return try await task.value
    }

    private func set(_ task: Task<T, any Error>) {
        lock.lock()
        defer { lock.unlock() }
        self.task = task
    }
}

/// Cancels the task that runs this, which goes on until it looks.
func cancelThisTask() { withUnsafeCurrentTask { $0?.cancel() } }

/// Keeps the notes a developer would read.
final class Notes: @unchecked Sendable {
    private let lock = NSLock()
    private var said: [String] = []

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return said
    }

    func add(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        said.append(text)
    }
}

/// The nth one-time number: 43 characters.
func number(_ n: Int) -> String {
    let digits = String(n)
    return "Num_-" + String(repeating: "0", count: 38 - digits.count) + digits
}

func challenge(_ n: Int) -> Recorder.Reply { .answer(200, #"{"data":{"challenge":"\#(number(n))"}}"#) }

func refusal(_ status: Int, _ code: String) -> Recorder.Reply {
    .answer(status, #"{"error":{"code":"\#(code)","message":"No."}}"#)
}

let registered = Recorder.Reply.answer(200, #"{"data":{"status":"registered"}}"#)
let attestationRefused = refusal(422, "attestation_refused")
let attestationRequired = refusal(409, "attestation_required")
let staleSignature = refusal(409, "stale_signature")
let signatureRefused = refusal(422, "signature_refused")

/// A transport that never answers, and stops when it is cancelled as a real session does.
final class SlowTransport: Transport, @unchecked Sendable {
    private let lock = NSLock()
    private var asked = false
    private var stopped = false

    var isAsked: Bool { locked { asked } }
    var wasStopped: Bool { locked { stopped } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        locked { asked = true }
        do { try await Task.sleep(nanoseconds: 20_000_000_000) } catch {
            locked { stopped = true }
            throw URLError(.cancelled)
        }
        throw URLError(.timedOut)
    }
}
