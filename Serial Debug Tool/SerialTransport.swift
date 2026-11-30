import Foundation
import Darwin
import IOKit
import IOKit.serial

struct SerialTransportError: LocalizedError, Sendable {
    let message: String
    var bytesWritten: Int = 0
    var errorDescription: String? { message }
}

struct SerialReceiveBatch: Sendable {
    let data: Data
    /// Bytes skipped immediately before this batch, delivered atomically with the new tail.
    var discardedBytes: Int = 0
}

/// All descriptor access stays on this actor. Reads and writes never block the UI.
actor SerialTransport {
    private let receiveCapacity: Int

    init(receiveCapacity: Int = 8 * 1024 * 1024) {
        self.receiveCapacity = receiveCapacity
    }

    private var descriptor: Int32 = -1
    private var readBuffer = [UInt8](repeating: 0, count: 16_384)
    private var originalOptions: termios?
    private var receiveBuffer: SerialReceiveBuffer?
    private var reader: Task<Void, Never>?
    private var readEvents: DescriptorReadEvents?
    private var generation = UUID()
    private var writing = false
    private var leasedPath: String?

    deinit {
        reader?.cancel()
        readEvents?.cancel()
        if descriptor >= 0 {
            if var saved = originalOptions { _ = tcsetattr(descriptor, TCSANOW, &saved) }
            _ = ioctl(descriptor, TIOCNXCL)
            Darwin.close(descriptor)
        }
        if let leasedPath { SerialPortRegistry.shared.release(leasedPath) }
        receiveBuffer?.finish()
    }

    static func availablePorts() -> [SerialPort] {
        var iterator: io_iterator_t = 0
        guard let matching = IOServiceMatching(kIOSerialBSDServiceValue),
              IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }
        var paths = Set<String>()
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            if let value = IORegistryEntryCreateCFProperty(service, kIOCalloutDeviceKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String {
                paths.insert(value)
            }
            IOObjectRelease(service)
        }
        return paths.sorted().map { SerialPort(path: $0) }
    }

    func open(_ configuration: SerialConfiguration, generation token: UUID = UUID()) throws -> AsyncThrowingStream<SerialReceiveBatch, Error> {
        guard descriptor < 0 else { throw SerialTransportError(message: AppText.disconnectFirst) }
        guard configuration.path.hasPrefix("/dev/"),
              (1...4_000_000).contains(configuration.baudRate),
              (5...8).contains(configuration.dataBits),
              (1...2).contains(configuration.stopBits) else {
            throw SerialTransportError(message: AppText.invalidSerialParameters)
        }
        let path = URL(fileURLWithPath: configuration.path).resolvingSymlinksInPath().path
        guard SerialPortRegistry.shared.acquire(path) else {
            throw SerialTransportError(message: AppText.portAlreadyOpen)
        }
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            let error = Self.posixError(AppText.openFailed(configuration.path))
            SerialPortRegistry.shared.release(path)
            throw error
        }
        var saved = termios()
        var savedOptionsValid = false
        var configured = false
        defer {
            if !configured {
                if savedOptionsValid { _ = tcsetattr(fd, TCSANOW, &saved) }
                Darwin.close(fd)
                SerialPortRegistry.shared.release(path)
            }
        }
        guard tcgetattr(fd, &saved) == 0 else { throw Self.posixError(AppText.readSettingsFailed) }
        savedOptionsValid = true
        guard ioctl(fd, TIOCEXCL) == 0 else { throw Self.posixError(AppText.exclusiveAccessFailed) }

        var options = saved
        cfmakeraw(&options)
        options.c_cflag |= tcflag_t(CLOCAL | CREAD)
        options.c_cflag &= ~tcflag_t(CSIZE | PARENB | PARODD | CSTOPB | CRTSCTS)
        options.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY | INPCK | ISTRIP)
        let sizes = [5: CS5, 6: CS6, 7: CS7, 8: CS8]
        options.c_cflag |= tcflag_t(sizes[configuration.dataBits] ?? CS8)
        if configuration.stopBits == 2 { options.c_cflag |= tcflag_t(CSTOPB) }
        if configuration.parity != .none {
            options.c_cflag |= tcflag_t(PARENB)
            options.c_iflag |= tcflag_t(INPCK)
            if configuration.parity == .odd { options.c_cflag |= tcflag_t(PARODD) }
        }
        switch configuration.flowControl {
        case .none: break
        case .hardware: options.c_cflag |= tcflag_t(CRTSCTS)
        case .software: options.c_iflag |= tcflag_t(IXON | IXOFF)
        }
        withUnsafeMutableBytes(of: &options.c_cc) { bytes in
            bytes[Int(VMIN)] = 1
            bytes[Int(VTIME)] = 0
        }
        let standardRates: Set<Int> = [50, 75, 110, 134, 150, 200, 300, 600, 1200, 1800, 2400, 4800, 9600, 19200, 38400, 7200, 14400, 28800, 57600, 76800, 115200, 230400]
        let speed = speed_t(standardRates.contains(configuration.baudRate) ? configuration.baudRate : 9600)
        guard cfsetispeed(&options, speed) == 0,
              cfsetospeed(&options, speed) == 0,
              tcsetattr(fd, TCSANOW, &options) == 0 else {
            throw Self.posixError(AppText.unsupportedSettings)
        }
        if !standardRates.contains(configuration.baudRate) {
            var customSpeed = speed_t(configuration.baudRate)
            // IOSSIOSPEED is a C function-like macro, so Swift spells out _IOW('T', 2, speed_t).
            let request = UInt(0x80000000 | (UInt32(MemoryLayout<speed_t>.size) << 16) | (UInt32(0x54) << 8) | 2)
            guard ioctl(fd, request, &customSpeed) == 0 else {
                throw Self.posixError(AppText.unsupportedBaud(configuration.baudRate))
            }
        }
        let events = try DescriptorReadEvents(descriptors: [fd])
        readEvents = events
        descriptor = fd
        leasedPath = path
        originalOptions = saved
        generation = token
        let buffer = SerialReceiveBuffer(capacity: receiveCapacity)
        receiveBuffer = buffer
        let stream = buffer.stream { [weak self] in
            Task { await self?.close(ifGeneration: token) }
        }
        configured = true
        reader = Task { [weak self] in
            for await _ in events.stream {
                guard !Task.isCancelled, await self?.readAvailable(token: token) == true else { break }
                events.rearm()
            }
        }
        return stream
    }

    func close(ifGeneration token: UUID? = nil) {
        if let token, token != generation { return }
        generation = UUID()
        reader?.cancel()
        reader = nil
        readEvents?.cancel()
        readEvents = nil
        if descriptor >= 0 {
            if var saved = originalOptions { _ = tcsetattr(descriptor, TCSANOW, &saved) }
            _ = ioctl(descriptor, TIOCNXCL)
            Darwin.close(descriptor)
        }
        descriptor = -1
        if let leasedPath { SerialPortRegistry.shared.release(leasedPath) }
        leasedPath = nil
        originalOptions = nil
        receiveBuffer?.finish()
        receiveBuffer = nil
        writing = false
    }

    func write(_ data: Data) async throws -> Int {
        guard descriptor >= 0 else { throw SerialTransportError(message: AppText.portNotConnected) }
        guard !writing else { throw SerialTransportError(message: AppText.sendInProgress) }
        writing = true
        let token = generation
        defer { if token == generation { writing = false } }
        var offset = 0
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while offset < data.count {
            guard token == generation, descriptor >= 0, !Task.isCancelled else {
                throw SerialTransportError(message: AppText.sendInterrupted, bytesWritten: offset)
            }
            let count = data.withUnsafeBytes { bytes in
                Darwin.write(descriptor, bytes.baseAddress?.advanced(by: offset), data.count - offset)
            }
            if count > 0 {
                offset += count
                continue
            }
            if count < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
                throw SerialTransportError(message: Self.posixError(AppText.writeFailed).message, bytesWritten: offset)
            }
            if ContinuousClock.now >= deadline {
                throw SerialTransportError(message: AppText.sendTimeout, bytesWritten: offset)
            }
            do { try await Task.sleep(for: .milliseconds(5)) }
            catch { throw SerialTransportError(message: AppText.sendCancelled, bytesWritten: offset) }
        }
        return offset
    }

    private func readAvailable(token: UUID) -> Bool {
        guard token == generation, descriptor >= 0 else { return false }
        let capacity = readBuffer.count
        var received = Data()
        while received.count < 65_536 {
            let count = Darwin.read(descriptor, &readBuffer, capacity)
            if count > 0 {
                received.append(contentsOf: readBuffer.prefix(count))
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN || errno == EWOULDBLOCK {
                break
            } else {
                let message = count == 0 ? AppText.deviceDisconnected : Self.posixError(AppText.readFailed).message
                if !received.isEmpty { receiveBuffer?.append(received) }
                receiveBuffer?.finish(throwing: SerialTransportError(message: message))
                close(ifGeneration: token)
                return false
            }
        }
        if !received.isEmpty { receiveBuffer?.append(received) }
        return true
    }

    private static func posixError(_ operation: String) -> SerialTransportError {
        let code = errno
        return SerialTransportError(message: AppText.systemError(operation, String(cString: strerror(code)), code))
    }
}

/// Bounds queued bytes, not OS read events: a USB driver may deliver one byte per event.
/// A slow consumer receives coalesced batches. Overload evicts the oldest unread bytes,
/// reports the gap with the retained tail, and never stops the connection.
/// Mutable state is protected by lock; notifications carry no payload.
final class SerialReceiveBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private let batchSize: Int
    private var bytes = Data()
    private var offset = 0
    private var discardedBytes = 0
    private var finished = false
    private var failure: (any Error)?
    private let notifications: AsyncStream<Void>
    private let notification: AsyncStream<Void>.Continuation

    init(capacity: Int = 8 * 1024 * 1024, batchSize: Int = 65_536) {
        precondition(capacity > 0 && batchSize > 0)
        self.capacity = capacity
        self.batchSize = batchSize
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        notifications = pair.stream
        notification = pair.continuation
    }

    func append(_ data: Data) {
        let accepted = lock.withLock {
            guard !finished, !data.isEmpty else { return false }
            let unread = bytes.count - offset
            if data.count >= capacity {
                discardedBytes += unread + data.count - capacity
                bytes = Data(data.suffix(capacity))
                offset = 0
            } else {
                let overflow = unread + data.count - capacity
                if overflow > 0 {
                    // Leave headroom so sustained overload doesn't copy the whole buffer per read.
                    let removed = max(overflow, unread / 4)
                    offset += removed
                    discardedBytes += removed
                }
                if offset > 0 && bytes.count + data.count > capacity {
                    bytes = Data(bytes.dropFirst(offset))
                    offset = 0
                }
                bytes.append(data)
            }
            return true
        }
        if accepted { notification.yield(()) }
    }

    func finish(throwing error: (any Error)? = nil) {
        lock.withLock {
            guard !finished else { return }
            finished = true
            failure = error
        }
        notification.finish()
    }

    func stream(onTermination: @escaping @Sendable () -> Void = {}) -> AsyncThrowingStream<SerialReceiveBatch, Error> {
        let consumer = Consumer(buffer: self, onTermination: onTermination)
        return AsyncThrowingStream(unfolding: { try await consumer.next() })
    }

    private func next() async throws -> SerialReceiveBatch? {
        var iterator = notifications.makeAsyncIterator()
        while true {
            try Task.checkCancellation()
            let state: (SerialReceiveBatch?, Bool, (any Error)?) = lock.withLock {
                if offset < bytes.count {
                    let end = min(bytes.count, offset + batchSize)
                    let data = bytes.subdata(in: offset..<end)
                    offset = end
                    if offset == bytes.count {
                        bytes.removeAll(keepingCapacity: true)
                        offset = 0
                    }
                    let batch = SerialReceiveBatch(data: data, discardedBytes: discardedBytes)
                    discardedBytes = 0
                    return (batch, false, nil)
                }
                return (nil, finished, failure)
            }
            if let data = state.0 { return data }
            if let error = state.2 { throw error }
            if state.1 { return nil }
            // A notification posted between the locked check and this await is retained.
            _ = await iterator.next()
        }
    }

    /// The stream owns this token, so abandoning or cancelling it also closes the transport.
    private final class Consumer: Sendable {
        let buffer: SerialReceiveBuffer
        let onTermination: @Sendable () -> Void

        init(buffer: SerialReceiveBuffer, onTermination: @escaping @Sendable () -> Void) {
            self.buffer = buffer
            self.onTermination = onTermination
        }

        deinit { onTermination() }

        func next() async throws -> SerialReceiveBatch? {
            try await withTaskCancellationHandler {
                try await buffer.next()
            } onCancel: {
                buffer.finish()
                onTermination()
            }
        }
    }
}

/// TIOCEXCL alone does not reject every same-process reopen on macOS.
/// This registry protects multiple windows; its only mutable value is guarded by the lock.
private final class SerialPortRegistry: @unchecked Sendable {
    static let shared = SerialPortRegistry()
    private let lock = NSLock()
    private var paths = Set<String>()

    func acquire(_ path: String) -> Bool {
        lock.withLock { paths.insert(path).inserted }
    }

    func release(_ path: String) {
        _ = lock.withLock { paths.remove(path) }
    }
}


/// Coalesces descriptor readiness into one wake-up until the consumer drains the input.
/// Sources watch duplicated descriptors so asynchronous cancellation cannot observe a
/// newly opened connection that reuses an old descriptor number.
final class DescriptorReadEvents: @unchecked Sendable {
    private struct Watch {
        let source: DispatchSourceRead
        var armed = true
    }

    let stream: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation
    private let queue = DispatchQueue(label: "serial.read-events", qos: .userInitiated)
    // Accessed only on queue after initialization.
    private var watches: [Int32: Watch] = [:]
    private var stopped = false

    init(descriptors: [Int32]) throws {
        let pair = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        stream = pair.stream
        continuation = pair.continuation
        var copies: [(original: Int32, copy: Int32)] = []
        for fd in descriptors {
            let copy = dup(fd)
            guard copy >= 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                for item in copies { Darwin.close(item.copy) }
                throw error
            }
            _ = fcntl(copy, F_SETFD, FD_CLOEXEC)
            copies.append((fd, copy))
        }
        // Populate all state before activating any handler.
        for item in copies {
            let source = DispatchSource.makeReadSource(fileDescriptor: item.copy, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self, var watch = self.watches[item.original], watch.armed else { return }
                watch.source.suspend()
                watch.armed = false
                self.watches[item.original] = watch
                self.continuation.yield(())
            }
            source.setCancelHandler { Darwin.close(item.copy) }
            watches[item.original] = Watch(source: source)
        }
        queue.async { [self] in
            for watch in watches.values { watch.source.resume() }
        }
    }

    func wake() { continuation.yield(()) }

    func rearm() {
        queue.async { [self] in
            guard !stopped else { return }
            for fd in Array(watches.keys) {
                guard var watch = watches[fd], !watch.armed else { continue }
                watch.armed = true
                watches[fd] = watch
                watch.source.resume()
            }
        }
    }

    func remove(_ descriptor: Int32) {
        queue.async { [self] in
            guard let watch = watches.removeValue(forKey: descriptor) else { return }
            watch.source.cancel()
            if !watch.armed { watch.source.resume() }
        }
    }

    func cancel() {
        queue.async { [self] in
            guard !stopped else { return }
            stopped = true
            for watch in watches.values {
                watch.source.cancel()
                if !watch.armed { watch.source.resume() }
            }
            watches.removeAll()
            continuation.finish()
        }
    }
}
