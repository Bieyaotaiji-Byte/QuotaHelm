import Darwin
import Foundation

/// Runtime bridge to the system/Homebrew `libzstd` shared library.
///
/// DSH writes `session.vN.jsonl.zstd` as a concatenation of independent zstd
/// frames. Apple's Compression framework on the supported OS versions does not
/// expose a zstd codec, and adding a SwiftPM system-library target would change
/// the package manifest. This file therefore resolves `libzstd` at runtime with
/// `dlopen`; if it is absent the importer fails with a clear, actionable error
/// instead of silently dropping every DSH session.
enum DSHZstd {
    static let magic: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD]

    /// One DSH append batch is one frame. A frame larger than this is treated as
    /// hostile/corrupt input rather than being decompressed without a bound.
    static let maxFrameBytes = 64 * 1024 * 1024
    /// Bound on one file's decompressed payload. Real DSH logs are far smaller.
    static let maxTotalBytes = 512 * 1024 * 1024
    /// Refuse an implausibly large compressed file.
    static let maxCompressedBytes = 2 * 1024 * 1024 * 1024
    /// Bound one compressed frame held in memory while its header is parsed.
    static let maxFrameCompressedBytes = 128 * 1024 * 1024

    struct DecodeStats {
        var frames = 0
        var tornTail = false
        var decompressedBytes = 0
    }

    enum DecodeError: LocalizedError {
        case unavailable(String)
        case corruptFrame(offset: Int, detail: String)
        case frameTooLarge(offset: Int, bytes: Int)
        case outputTooLarge
        case empty

        var errorDescription: String? {
            switch self {
            case let .unavailable(detail):
                return "DSH zstd support is unavailable: \(detail)"
            case let .corruptFrame(offset, detail):
                return "DSH zstd frame at byte \(offset) is corrupt: \(detail)"
            case let .frameTooLarge(offset, bytes):
                return "DSH zstd frame at byte \(offset) expands past the \(bytes)-byte limit."
            case .outputTooLarge:
                return "DSH zstd session expands past the decompressed-size limit."
            case .empty:
                return "DSH zstd session is empty."
            }
        }
    }

    static var isAvailable: Bool { Runtime.shared != nil }

    static var unavailableReason: String {
        Runtime.loadFailure ?? "libzstd could not be loaded."
    }

    /// Decode every concatenated frame in `url`, handing complete decompressed
    /// chunks to `onChunk`. The caller owns line framing; this function never
    /// writes decompressed bytes to disk and never maps the compressed file, so
    /// a concurrent in-place truncate cannot fault the process.
    static func decode(url: URL, onChunk: (Data) throws -> Void) throws -> DecodeStats {
        let runtime = try runtimeOrThrow()
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard fileSize > 0 else { throw DecodeError.empty }
        guard fileSize <= Int64(maxCompressedBytes) else {
            throw DecodeError.frameTooLarge(offset: 0, bytes: maxCompressedBytes)
        }

        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var stats = DecodeStats()
        var buffer = Data()
        var eof = false
        var fileOffset = 0

        func fill() throws -> Bool {
            let chunk = try handle.read(upToCount: FileCursor.chunkSize) ?? Data()
            if chunk.isEmpty {
                eof = true
                return false
            }
            buffer.append(chunk)
            return true
        }

        while true {
            if buffer.isEmpty {
                if eof { break }
                if try !fill() { break }
            }
            guard buffer.count <= maxFrameCompressedBytes else {
                throw DecodeError.frameTooLarge(
                    offset: fileOffset,
                    bytes: maxFrameCompressedBytes
                )
            }
            if buffer.count < 4 {
                if eof {
                    if !buffer.isEmpty { stats.tornTail = true }
                    break
                }
                _ = try fill()
                continue
            }

            let frameSize = buffer.withUnsafeBytes { raw -> Int in
                runtime.findFrameCompressedSize(raw.baseAddress, raw.count)
            }
            if runtime.isError(frameSize) != 0 {
                if !eof {
                    if try fill() { continue }
                }
                if buffer.hasPrefixBytes(magic) {
                    stats.tornTail = true
                    break
                }
                throw DecodeError.corruptFrame(
                    offset: fileOffset,
                    detail: runtime.errorName(frameSize)
                )
            }
            guard frameSize > 0 else {
                throw DecodeError.corruptFrame(offset: fileOffset, detail: "zero frame length")
            }
            guard frameSize <= maxFrameCompressedBytes else {
                throw DecodeError.frameTooLarge(offset: fileOffset, bytes: maxFrameCompressedBytes)
            }
            if frameSize > buffer.count {
                if eof {
                    stats.tornTail = true
                    break
                }
                if buffer.count > maxFrameCompressedBytes {
                    throw DecodeError.frameTooLarge(
                        offset: fileOffset,
                        bytes: maxFrameCompressedBytes
                    )
                }
                _ = try fill()
                continue
            }

            let decoded = try buffer.withUnsafeBytes { raw -> Data in
                try decompressFrame(
                    runtime: runtime,
                    source: raw.baseAddress!,
                    compressedSize: frameSize,
                    offset: fileOffset
                )
            }
            guard decoded.count <= maxTotalBytes,
                  stats.decompressedBytes <= maxTotalBytes - decoded.count else {
                throw DecodeError.outputTooLarge
            }
            stats.decompressedBytes += decoded.count
            stats.frames += 1
            if !decoded.isEmpty {
                try onChunk(decoded)
            }
            buffer.removeFirst(frameSize)
            fileOffset += frameSize
        }
        return stats
    }

    /// Compress one independent frame. Used by synthetic tests to build the same
    /// concatenated-frame layout DSH writes; production never calls this.
    static func compressFrame(_ data: Data, level: Int32 = 3) throws -> Data {
        let runtime = try runtimeOrThrow()
        let bound = runtime.compressBound(data.count)
        guard bound > 0 else { throw DecodeError.unavailable("ZSTD_compressBound failed") }
        var output = Data(count: bound)
        let written = output.withUnsafeMutableBytes { destination -> Int in
            data.withUnsafeBytes { source -> Int in
                runtime.compress(
                    destination.baseAddress,
                    bound,
                    source.baseAddress,
                    data.count,
                    level
                )
            }
        }
        guard runtime.isError(written) == 0 else {
            throw DecodeError.unavailable(
                "ZSTD_compress failed: \(runtime.errorName(written))"
            )
        }
        return output.prefix(written)
    }

    private static func decompressFrame(
        runtime: Runtime,
        source: UnsafeRawPointer,
        compressedSize: Int,
        offset: Int
    ) throws -> Data {
        guard let context = runtime.createDCtx() else {
            throw DecodeError.unavailable("ZSTD_createDCtx returned NULL")
        }
        defer { _ = runtime.freeDCtx(context) }

        let declared = runtime.getFrameContentSize(source, compressedSize)
        let unknown = UInt64.max
        let invalid = UInt64.max - 1
        if declared == invalid {
            throw DecodeError.corruptFrame(offset: offset, detail: "frame header is invalid")
        }

        var capacity: Int
        if declared == unknown {
            capacity = min(1 * 1024 * 1024, maxFrameBytes)
        } else {
            guard declared <= UInt64(maxFrameBytes) else {
                throw DecodeError.frameTooLarge(offset: offset, bytes: maxFrameBytes)
            }
            capacity = max(1, Int(declared))
        }

        while true {
            var output = Data(count: capacity)
            let written = output.withUnsafeMutableBytes { destination -> Int in
                runtime.decompressDCtx(
                    context,
                    destination.baseAddress,
                    capacity,
                    source,
                    compressedSize
                )
            }
            if runtime.isError(written) == 0 {
                return output.prefix(written)
            }

            let detail = runtime.errorName(written)
            let tooSmall = detail.contains("Destination buffer is too small")
                || detail.contains("dstSize_tooSmall")
            if tooSmall, declared == unknown, capacity < maxFrameBytes {
                capacity = min(maxFrameBytes, capacity * 2)
                continue
            }
            if tooSmall, declared == unknown {
                throw DecodeError.frameTooLarge(offset: offset, bytes: maxFrameBytes)
            }
            throw DecodeError.corruptFrame(offset: offset, detail: detail)
        }
    }

    private static func runtimeOrThrow() throws -> Runtime {
        if let runtime = Runtime.shared {
            return runtime
        }
        throw DecodeError.unavailable(Runtime.loadFailure ?? "libzstd could not be loaded")
    }

    // MARK: - dlopen bridge

    final class Runtime {
        typealias CreateDCtx = @convention(c) () -> UnsafeMutableRawPointer?
        typealias FreeDCtx = @convention(c) (UnsafeMutableRawPointer?) -> Int
        typealias DecompressDCtx = @convention(c) (
            UnsafeMutableRawPointer?,
            UnsafeMutableRawPointer?,
            Int,
            UnsafeRawPointer?,
            Int
        ) -> Int
        typealias FindFrameCompressedSize = @convention(c) (UnsafeRawPointer?, Int) -> Int
        typealias GetFrameContentSize = @convention(c) (UnsafeRawPointer?, Int) -> UInt64
        typealias IsError = @convention(c) (Int) -> UInt32
        typealias GetErrorName = @convention(c) (Int) -> UnsafePointer<CChar>?
        typealias CompressBound = @convention(c) (Int) -> Int
        typealias Compress = @convention(c) (
            UnsafeMutableRawPointer?,
            Int,
            UnsafeRawPointer?,
            Int,
            Int32
        ) -> Int

        let createDCtx: CreateDCtx
        let freeDCtx: FreeDCtx
        let decompressDCtx: DecompressDCtx
        let findFrameCompressedSize: FindFrameCompressedSize
        let getFrameContentSize: GetFrameContentSize
        let isError: IsError
        let getErrorName: GetErrorName
        let compressBound: CompressBound
        let compress: Compress

        static let shared: Runtime? = Runtime()
        static let loadFailure: String? = Runtime.shared == nil
            ? Runtime.lastFailure
            : nil

        private static var lastFailure: String?

        private init?() {
            let candidates = [
                "/opt/homebrew/lib/libzstd.1.dylib",
                "/opt/homebrew/lib/libzstd.dylib",
                "/opt/homebrew/opt/zstd/lib/libzstd.1.dylib",
                "/usr/local/lib/libzstd.1.dylib",
                "/usr/local/lib/libzstd.dylib",
                "/usr/local/opt/zstd/lib/libzstd.1.dylib",
                "/opt/local/lib/libzstd.1.dylib",
                "/usr/lib/libzstd.1.dylib",
                "/usr/lib/libzstd.dylib",
                "libzstd.1.dylib",
                "libzstd.dylib"
            ]

            var handle: UnsafeMutableRawPointer?
            var failures: [String] = []
            for candidate in candidates {
                if let opened = dlopen(candidate, RTLD_NOW | RTLD_LOCAL) {
                    handle = opened
                    break
                }
                if let error = dlerror() {
                    failures.append("\(candidate): \(String(cString: error))")
                }
            }
            guard let handle else {
                Runtime.lastFailure = "libzstd was not found (tried \(candidates.joined(separator: ", "))). "
                    + "Install zstd or provide libzstd. "
                    + (failures.last ?? "")
                return nil
            }

            func symbol<T>(_ name: String, _ type: T.Type) -> T? {
                guard let pointer = dlsym(handle, name) else { return nil }
                return unsafeBitCast(pointer, to: T.self)
            }

            guard let createDCtx = symbol("ZSTD_createDCtx", CreateDCtx.self),
                  let freeDCtx = symbol("ZSTD_freeDCtx", FreeDCtx.self),
                  let decompressDCtx = symbol("ZSTD_decompressDCtx", DecompressDCtx.self),
                  let findFrameCompressedSize = symbol(
                      "ZSTD_findFrameCompressedSize",
                      FindFrameCompressedSize.self
                  ),
                  let getFrameContentSize = symbol(
                      "ZSTD_getFrameContentSize",
                      GetFrameContentSize.self
                  ),
                  let isError = symbol("ZSTD_isError", IsError.self),
                  let getErrorName = symbol("ZSTD_getErrorName", GetErrorName.self),
                  let compressBound = symbol("ZSTD_compressBound", CompressBound.self),
                  let compress = symbol("ZSTD_compress", Compress.self) else {
                dlclose(handle)
                Runtime.lastFailure = "libzstd loaded but is missing required symbols."
                return nil
            }

            self.createDCtx = createDCtx
            self.freeDCtx = freeDCtx
            self.decompressDCtx = decompressDCtx
            self.findFrameCompressedSize = findFrameCompressedSize
            self.getFrameContentSize = getFrameContentSize
            self.isError = isError
            self.getErrorName = getErrorName
            self.compressBound = compressBound
            self.compress = compress
        }

        func errorName(_ code: Int) -> String {
            guard let pointer = getErrorName(code) else { return "unknown zstd error \(code)" }
            return String(cString: pointer)
        }
    }
}

private extension Data {
    func hasPrefixBytes(_ bytes: [UInt8]) -> Bool {
        guard count >= bytes.count else { return false }
        return withUnsafeBytes { raw in
            let buffer = raw.bindMemory(to: UInt8.self)
            for index in bytes.indices where buffer[index] != bytes[index] {
                return false
            }
            return true
        }
    }
}
