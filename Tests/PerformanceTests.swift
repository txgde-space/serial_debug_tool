import Foundation
import Darwin
import Testing
@testable import SerialDebugToolCore

@Suite("Performance workloads")
struct PerformanceTests {
    @Test func receiveBufferCoalescesFragmentsAndReclaimsConsumedCapacity() async throws {
        let buffer = SerialReceiveBuffer(capacity: 4096, batchSize: 1024)
        let first = Data((0..<4000).map { UInt8($0 % 256) })
        for byte in first { buffer.append(Data([byte])) }
        var iterator = buffer.stream().makeAsyncIterator()
        #expect(try await iterator.next()?.data == first.prefix(1024))
        let second = Data(repeating: 0xAB, count: 1120)
        buffer.append(second) // Exactly 4096 unread bytes after prefix compaction.
        buffer.finish()
        var remainder = Data()
        while let chunk = try await iterator.next() {
            #expect(chunk.data.count <= 1024)
            #expect(chunk.discardedBytes == 0)
            remainder.append(chunk.data)
        }
        #expect(remainder == Data(first.dropFirst(1024)) + second)
    }

    @Test func receiveBufferDrainsAcceptedBytesBeforeReportingFailure() async throws {
        let buffer = SerialReceiveBuffer(capacity: 8, batchSize: 3)
        let expected = Data([0, 1, 2, 3, 4, 5, 6, 7])
        buffer.append(expected)
        buffer.finish(throwing: SerialTransportError(message: "device removed"))
        buffer.finish() // Closing the descriptor must not overwrite the original failure.
        var received = Data()
        do {
            for try await chunk in buffer.stream() { received.append(chunk.data) }
            Issue.record("Expected device failure")
        } catch let error as SerialTransportError {
            #expect(error.message == "device removed")
        }
        #expect(received == expected)
    }

    @Test func repeatedOverloadKeepsLatestBytesAndReportsTheGapOnce() async throws {
        let buffer = SerialReceiveBuffer(capacity: 64, batchSize: 16)
        var sent = Data()
        for index in 0..<1000 {
            let fragment = Data(repeating: UInt8(index % 256), count: 17)
            sent.append(fragment)
            buffer.append(fragment)
        }
        buffer.finish()
        var received = Data()
        var gaps: [Int] = []
        for try await batch in buffer.stream() {
            received.append(batch.data)
            if batch.discardedBytes > 0 { gaps.append(batch.discardedBytes) }
        }
        #expect(received.count <= 64)
        #expect(!received.isEmpty)
        #expect(received == sent.suffix(received.count))
        #expect(gaps == [sent.count - received.count])
    }

    @Test func oversizedReadRetainsTailAndLaterReadsContinue() async throws {
        let buffer = SerialReceiveBuffer(capacity: 8)
        buffer.append(Data([0, 1, 2]))
        buffer.append(Data(3..<20))
        var iterator = buffer.stream().makeAsyncIterator()
        let tail = try #require(try await iterator.next())
        #expect(tail.data == Data(12..<20))
        #expect(tail.discardedBytes == 12)
        buffer.append(Data([20, 21]))
        let next = try #require(try await iterator.next())
        #expect(next.data == Data([20, 21]))
        #expect(next.discardedBytes == 0)
        buffer.finish()
        #expect(try await iterator.next() == nil)
    }

    @Test func cancellingIdleReceiveUnblocksConsumer() async throws {
        let buffer = SerialReceiveBuffer()
        let stream = buffer.stream()
        let consumer = Task {
            for try await _ in stream {}
        }
        try await Task.sleep(for: .milliseconds(20))
        consumer.cancel()
        await #expect(throws: CancellationError.self) { try await consumer.value }
    }

    @Test func descriptorEventsStayIdleAndResumeAcrossSeparateBursts() async throws {
        let pipe = Pipe()
        let input = pipe.fileHandleForReading
        let output = pipe.fileHandleForWriting
        let fd = input.fileDescriptor
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let events = try DescriptorReadEvents(descriptors: [fd])
        let received = ReadEventResult()
        let consumer = Task {
            for await _ in events.stream {
                var bytes = [UInt8](repeating: 0, count: 1024)
                let count = Darwin.read(fd, &bytes, bytes.count)
                await received.record(count > 0 ? Data(bytes.prefix(count)) : Data())
                if count == 0 { events.remove(fd) }
                else { events.rearm() }
            }
        }
        defer {
            consumer.cancel()
            events.cancel()
            try? input.close()
            try? output.close()
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(await received.wakeups == 0)
        for index in 0..<3 {
            try output.write(contentsOf: Data(repeating: UInt8(index), count: 256))
            let deadline = ContinuousClock.now.advanced(by: .seconds(2))
            while await received.data.count < (index + 1) * 256, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            #expect(await received.data.count == (index + 1) * 256)
        }
        #expect(await received.data == Data((0..<3).flatMap { Array(repeating: UInt8($0), count: 256) }))
        try output.close()
        try await Task.sleep(for: .milliseconds(80))
        let countAfterEOF = await received.wakeups
        try await Task.sleep(for: .milliseconds(80))
        #expect(await received.wakeups == countAfterEOF)
        events.cancel()
        await consumer.value
    }

    // Opt-in timing keeps machine load out of correctness assertions.
    @Test func rollingFilteredLogBenchmark() throws {
        guard ProcessInfo.processInfo.environment["SERIAL_PERFORMANCE_CHECK"] == "1" else { return }
        let batches = (0..<2_000).map { batch in
            (0..<4).map { offset in
                let text = "$GNGGA,中文🙂,\(batch * 4 + offset),quality=1,altitude=123.45\r\n"
                return LogEntry(date: Date(timeIntervalSince1970: Double(batch)), direction: .received,
                                data: Data(text.utf8), text: text)
            }
        }
        var renderer = TerminalLogRenderer()
        var entries: [LogEntry] = []
        var discarded = 0
        let options = LogDisplayOptions(search: "quality=1")
        let elapsed = ContinuousClock().measure {
            for batch in batches {
                entries.append(contentsOf: batch)
                let removed = entries.count > 1_500 ? Array(entries.prefix(300).map(\.id)) : []
                entries.removeFirst(removed.count)
                discarded += removed.count
                renderer.render(entries: entries, discardedEntries: discarded, options: options,
                                appendedEntries: batch, removedEntryIDs: removed)
            }
        }
        #expect(renderer.text.contains("7999,quality=1"))
        print("PERFORMANCE rolling filtered log (8000 lines): \(elapsed)")
    }
}

private actor ReadEventResult {
    var wakeups = 0
    var data = Data()
    func record(_ bytes: Data) {
        wakeups += 1
        data.append(bytes)
    }
}
