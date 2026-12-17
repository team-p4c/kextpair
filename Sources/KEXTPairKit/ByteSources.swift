import Compression
import Foundation

/// Random access to a local or remote KDK without mounting, copying or installing it.
package protocol ByteReading: Sendable {
    var length: UInt64 { get }
    func read(offset: UInt64, length: Int) async throws -> Data
}

/// No KDK source is anywhere near this size. Rejecting larger lengths up front means that
/// the sum of two values already checked against a length can never overflow.
let maximumSourceLength: UInt64 = 1 << 50

func inBounds(_ offset: UInt64, _ count: UInt64, _ limit: UInt64) -> Bool { offset <= limit && count <= limit - offset }
func damaged(_ reason: String = String(localized: "a structure is invalid")) -> KDKError { .malformedDiskImage(reason) }

/// `a + b` for values read from a file, which throws instead of trapping on overflow.
func checkedSum(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
    let (value, overflow) = a.addingReportingOverflow(b)
    guard !overflow else { throw damaged() }
    return value
}

/// `a * b` for values read from a file, which throws instead of trapping on overflow.
func checkedProduct(_ a: UInt64, _ b: UInt64) throws -> UInt64 {
    let (value, overflow) = a.multipliedReportingOverflow(by: b)
    guard !overflow else { throw damaged() }
    return value
}

extension Data {
    /// Big-endian integer at `offset`; throws instead of trapping on short input.
    func be<T: FixedWidthInteger>(_ offset: Int, as _: T.Type = T.self) throws -> T {
        guard offset >= 0, offset <= count - MemoryLayout<T>.size else { throw damaged() }
        return T(bigEndian: withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: T.self) })
    }
}

/// libbz2 has no Swift module in the SDK, so its one-shot decoder is bound at run time.
private let bunzip2 = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY).flatMap { dlsym($0, "BZ2_bzBuffToBuffDecompress") }.map {
    unsafeBitCast($0, to: (@convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt32>, UnsafeRawPointer, UInt32, Int32, Int32) -> Int32).self)
}

/// Decodes exactly `capacity` bytes. A nil algorithm means bzip2.
func decompress(_ data: Data, capacity: Int, algorithm: compression_algorithm?, skip: Int = 0) throws -> Data {
    guard capacity > 0, capacity < UInt32.max else { throw damaged(String(localized: "compressed data is damaged")) }
    var output = Data(count: capacity)
    let written = output.withUnsafeMutableBytes { out in
        data.withUnsafeBytes { input -> Int in
            guard let dst = out.baseAddress, let src = input.baseAddress, input.count > skip, input.count < UInt32.max else { return -1 }
            guard let algorithm else {
                var length = UInt32(capacity)
                return bunzip2?(dst, &length, src, UInt32(input.count), 0, 0) == 0 ? Int(length) : -1
            }
            return compression_decode_buffer(dst.assumingMemoryBound(to: UInt8.self), capacity, src.assumingMemoryBound(to: UInt8.self) + skip, input.count - skip, nil, algorithm)
        }
    }
    guard written == capacity else { throw damaged(String(localized: "compressed data is damaged")) }
    return output
}

package final class FileByteReader: ByteReading {
    package let length: UInt64
    private let descriptor: Int32

    package init(url: URL) throws {
        descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        var info = stat()
        guard descriptor >= 0, fstat(descriptor, &info) == 0 else {
            let code = POSIXErrorCode(rawValue: errno) ?? .EIO
            if descriptor >= 0 { close(descriptor) }
            throw POSIXError(code)
        }
        length = UInt64(max(info.st_size, 0))
        guard length <= maximumSourceLength else {
            close(descriptor)
            throw damaged()
        }
    }

    deinit { close(descriptor) }

    package func read(offset: UInt64, length count: Int) async throws -> Data {
        guard count >= 0, inBounds(offset, UInt64(count), length) else { throw damaged() }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            var done = 0
            while done < count, let base = buffer.baseAddress {
                let n = pread(descriptor, base + done, count - done, off_t(offset) + off_t(done))
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                done += n
            }
        }
        return data
    }
}

/// Byte ranges of a remote file. Every request is retried with backoff after a timeout, a lost
/// connection, HTTP 429 or a 5xx. GitHub release assets redirect to a signed URL; the first
/// request learns that URL so later ranges skip the redirect, and a 403 or 404 from it, which
/// means the signature expired, resolves it again through the original URL.
package final class HTTPByteReader: ByteReading, @unchecked Sendable {
    package static let defaultSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: configuration)
    }()
    static let attempts = 3

    package let url: URL
    package let length: UInt64
    private let session: URLSession
    private let counter: (@Sendable (Int64) -> Void)?
    private let retryDelay: TimeInterval
    private let lock = NSLock()
    private var cachedResolvedURL: URL?

    /// The signed URL the original URL redirects to, once known.
    package var resolvedURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return cachedResolvedURL
    }

    private init(url: URL, resolved: URL?, length: UInt64, session: URLSession, counter: (@Sendable (Int64) -> Void)?, retryDelay: TimeInterval) {
        (self.url, cachedResolvedURL, self.length, self.session, self.counter, self.retryDelay) = (url, resolved, length, session, counter, retryDelay)
    }

    /// Learns the size from a one-byte range request without downloading the body.
    package static func open(_ url: URL, session: URLSession = defaultSession, counter: (@Sendable (Int64) -> Void)? = nil,
                             retryDelay: TimeInterval = 0.5) async throws -> HTTPByteReader {
        let (response, final) = try await withRetries(delay: retryDelay) { () -> (HTTPURLResponse?, URL?) in
            var request = URLRequest(url: url)
            request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
            let (bytes, response) = try await session.bytes(for: request)
            bytes.task.cancel()
            let http = response as? HTTPURLResponse
            if let status = http?.statusCode, isRetryable(status) { throw RetryableStatus(status: status, retryAfter: retryAfter(http)) }
            return (http, response.url)
        }
        guard response?.statusCode == 206 else { throw KDKError.httpStatus(response?.statusCode ?? 0) }
        guard let total = response?.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ UInt64($0) }),
              total > 0, total <= maximumSourceLength else { throw damaged() }
        return HTTPByteReader(url: url, resolved: final == url ? nil : final, length: total, session: session, counter: counter, retryDelay: retryDelay)
    }

    package func read(offset: UInt64, length count: Int) async throws -> Data {
        guard count > 0, inBounds(offset, UInt64(count), length) else { throw damaged() }
        let range = "\(offset)-\(offset + UInt64(count) - 1)"
        var reresolved = false
        while true {
            let target = resolvedURL ?? url
            let (data, http) = try await Self.withRetries(delay: retryDelay) { () -> (Data, HTTPURLResponse?) in
                var request = URLRequest(url: target)
                request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
                let (data, response) = try await session.data(for: request)
                let http = response as? HTTPURLResponse
                if let status = http?.statusCode, Self.isRetryable(status) { throw RetryableStatus(status: status, retryAfter: Self.retryAfter(http)) }
                if target == url, let final = response.url, final != url, http?.statusCode == 206 { remember(final) }
                return (data, http)
            }
            if target != url, [403, 404].contains(http?.statusCode), !reresolved {
                // The signed URL expired: go through the original URL again, which redirects to a new one.
                reresolved = true
                remember(nil)
                continue
            }
            guard http?.statusCode == 206 else { throw KDKError.httpStatus(http?.statusCode ?? 0) }
            guard http?.value(forHTTPHeaderField: "Content-Range") == "bytes \(range)/\(length)", data.count == count else {
                throw damaged(String(localized: "the server returned an unexpected byte range"))
            }
            counter?(Int64(count))
            return data
        }
    }

    private func remember(_ resolved: URL?) {
        lock.lock()
        defer { lock.unlock() }
        cachedResolvedURL = resolved
    }

    private struct RetryableStatus: Error { let status: Int; let retryAfter: TimeInterval? }

    private static func isRetryable(_ status: Int) -> Bool { status == 429 || (500...599).contains(status) }

    private static func retryAfter(_ response: HTTPURLResponse?) -> TimeInterval? {
        response?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init).map { min(max($0, 0), 30) }
    }

    /// Runs `body` up to `attempts` times, waiting `delay`, then twice as long, between attempts.
    private static func withRetries<T>(delay: TimeInterval, _ body: () async throws -> T) async throws -> T {
        for attempt in 1... {
            do {
                return try await body()
            } catch let error as RetryableStatus {
                guard attempt < attempts else { throw KDKError.httpStatus(error.status) }
                try await Task.sleep(nanoseconds: UInt64(max(error.retryAfter ?? 0, delay * Double(1 << (attempt - 1))) * 1e9))
            } catch let error as URLError where attempt < attempts && [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) {
                try await Task.sleep(nanoseconds: UInt64(delay * Double(1 << (attempt - 1)) * 1e9))
            }
        }
        throw URLError(.networkConnectionLost)
    }
}

/// A window of another reader.
struct SliceReader: ByteReading {
    let base: any ByteReading
    let offset, length: UInt64

    func read(offset start: UInt64, length count: Int) async throws -> Data {
        guard count >= 0, inBounds(start, UInt64(count), length) else { throw damaged() }
        return try await base.read(offset: try checkedSum(offset, start), length: count)
    }
}
