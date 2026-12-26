//
//  StreamSinks.swift
//  Modules
//
//  What the gz, zst and tar output of Quick Compress is written through:
//  each sink takes bytes in order and passes them on, compressed or not.
//

import Foundation
import libzstd
import zlib

protocol ByteSink: AnyObject {
    func write(_ data: Data) throws
    /// Writes what is still held back. Nothing may be written after it.
    func finish() throws
}

final class FileSink: ByteSink {
    private let handle: FileHandle

    init(_ url: URL) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) throws { try handle.write(contentsOf: data) }
    func finish() throws {
        try handle.synchronize()
        try handle.close()
    }
}

/// bgzip's gzip: independent blocks of at most 64 KB, each naming its own size,
/// and an empty one at the end. Any gzip reader opens it; tabix and samtools
/// can index it, which they can't with a plain gzip. Layout: SAM specification, 4.1.
final class BGZFSink: ByteSink {
    private static let blockInput = 65280
    private static let end = Data([31, 139, 8, 4, 0, 0, 0, 0, 0, 255, 6, 0, 66, 67, 2, 0, 27, 0, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0])
    /// Blocks compressed side by side.
    private static let batch = blockInput * 8 * ProcessInfo.processInfo.activeProcessorCount

    private let next: ByteSink
    private var pending = Data()

    init(_ next: ByteSink) { self.next = next }

    func write(_ data: Data) throws {
        pending.append(data)
        guard pending.count >= Self.batch else { return }
        let whole = pending.count / Self.blockInput * Self.blockInput
        try flush(Data(pending.prefix(whole)))
        pending = Data(pending.dropFirst(whole))
    }

    func finish() throws {
        try flush(pending)
        try next.write(Self.end)
        try next.finish()
    }

    private func flush(_ data: Data) throws {
        let count = (data.count + Self.blockInput - 1) / Self.blockInput
        guard count > 0 else { return }
        var blocks = [Data?](repeating: nil, count: count)
        data.withUnsafeBytes { input in
            blocks.withUnsafeMutableBufferPointer { slots in
                nonisolated(unsafe) let (input, slots) = (input, slots)
                DispatchQueue.concurrentPerform(iterations: count) { i in
                    let start = i * Self.blockInput
                    let part = UnsafeRawBufferPointer(rebasing: input[start..<min(start + Self.blockInput, input.count)])
                    // level 0 is for data that deflate would make larger than a block may be
                    slots[i] = Self.block(part, level: 6) ?? Self.block(part, level: 0)
                }
            }
        }
        for block in blocks {
            guard let block else { throw StreamError.compressionFailed }
            try next.write(block)
        }
    }

    /// One block, or `nil` when it does not fit in 64 KB.
    private static func block(_ input: UnsafeRawBufferPointer, level: Int32) -> Data? {
        let (header, footer, limit) = (18, 8, 65536)
        var out = [UInt8](repeating: 0, count: limit)
        var z = z_stream()
        guard deflateInit2_(&z, level, Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION,
                            Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
        defer { deflateEnd(&z) }
        let done = out.withUnsafeMutableBufferPointer { buffer in
            z.next_in = UnsafeMutablePointer(mutating: input.bindMemory(to: UInt8.self).baseAddress)
            z.avail_in = UInt32(input.count)
            z.next_out = buffer.baseAddress! + header
            z.avail_out = UInt32(limit - header - footer)
            return deflate(&z, Z_FINISH) == Z_STREAM_END
        }
        guard done else { return nil }
        let size = header + Int(z.total_out) + footer
        let crc = crc32(0, input.bindMemory(to: UInt8.self).baseAddress, UInt32(input.count))
        out.replaceSubrange(0..<header, with: end[0..<16] + (UInt16(size - 1)).littleEndianBytes)
        out.replaceSubrange((size - footer)..<size, with: UInt32(crc).littleEndianBytes + UInt32(input.count).littleEndianBytes)
        return Data(out[0..<size])
    }
}

final class ZstdSink: ByteSink {
    private let next: ByteSink
    private let context: OpaquePointer
    private var buffer = [UInt8](repeating: 0, count: ZSTD_CStreamOutSize())

    init(_ next: ByteSink) throws {
        guard let context = ZSTD_createCCtx() else { throw StreamError.compressionFailed }
        self.next = next
        self.context = context
        // the default, 3, makes a VCF larger than gzip does; 9 is still quicker than reading it
        ZSTD_CCtx_setParameter(context, ZSTD_c_compressionLevel, 9)
        ZSTD_CCtx_setParameter(context, ZSTD_c_checksumFlag, 1)
        // refused, and one thread used, where the library has no threads built in
        ZSTD_CCtx_setParameter(context, ZSTD_c_nbWorkers, Int32(ProcessInfo.processInfo.activeProcessorCount))
    }

    deinit { ZSTD_freeCCtx(context) }

    func write(_ data: Data) throws { try compress(data, ZSTD_e_continue) }
    func finish() throws {
        try compress(Data(), ZSTD_e_end)
        try next.finish()
    }

    private func compress(_ data: Data, _ mode: ZSTD_EndDirective) throws {
        try data.withUnsafeBytes { bytes in
            var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
            var left = 0
            repeat {
                let written: Int = try buffer.withUnsafeMutableBytes { raw in
                    var output = ZSTD_outBuffer(dst: raw.baseAddress, size: raw.count, pos: 0)
                    left = ZSTD_compressStream2(context, &output, &input, mode)
                    guard ZSTD_isError(left) == 0 else { throw StreamError.compressionFailed }
                    return output.pos
                }
                if written > 0 { try next.write(Data(buffer[0..<written])) }
            } while mode == ZSTD_e_end ? left != 0 : input.pos < input.size
        }
    }

    /// For the tests: the whole of `data`, unpacked.
    static func decompress(_ data: Data) throws -> Data {
        guard let context = ZSTD_createDCtx() else { throw StreamError.compressionFailed }
        defer { ZSTD_freeDCtx(context) }
        var result = Data(), buffer = [UInt8](repeating: 0, count: ZSTD_DStreamOutSize())
        try data.withUnsafeBytes { bytes in
            var input = ZSTD_inBuffer(src: bytes.baseAddress, size: bytes.count, pos: 0)
            var full = false
            while input.pos < input.size || full {
                let written: Int = try buffer.withUnsafeMutableBytes { raw in
                    var output = ZSTD_outBuffer(dst: raw.baseAddress, size: raw.count, pos: 0)
                    guard ZSTD_isError(ZSTD_decompressStream(context, &output, &input)) == 0 else {
                        throw StreamError.compressionFailed
                    }
                    return output.pos
                }
                full = written == buffer.count
                result.append(contentsOf: buffer[0..<written])
            }
        }
        return result
    }
}

/// A tar other systems read without surprises: no Mac sidecar files, and pax
/// records for what the old header can't hold — long or accented names, 8 GB files.
struct TarWriter {
    let sink: ByteSink

    enum Kind: String { case file = "0", link = "2", folder = "5" }

    func header(_ path: String, kind: Kind, size: UInt64, link: String = "", status: stat) throws {
        let path = (path + (kind == .folder ? "/" : "")).precomposedStringWithCanonicalMapping
        var records = Data()
        if path.utf8.count > 100 || !path.utf8.allSatisfy({ $0 < 128 }) { records += Self.record("path", path) }
        if link.utf8.count > 100 || !link.utf8.allSatisfy({ $0 < 128 }) { records += Self.record("linkpath", link) }
        if size >= 1 << 33 { records += Self.record("size", String(size)) }
        if !records.isEmpty {
            try sink.write(Self.block("pax", type: "x", size: UInt64(records.count), link: "", status: status))
            try sink.write(records)
            try pad(UInt64(records.count))
        }
        try sink.write(Self.block(path, type: kind.rawValue, size: size, link: link, status: status))
    }

    func pad(_ size: UInt64) throws {
        let rest = Int(size % 512)
        if rest > 0 { try sink.write(Data(count: 512 - rest)) }
    }

    func finish() throws {
        try sink.write(Data(count: 1024))
        try sink.finish()
    }

    /// "<length> key=value\n", where the length counts itself.
    private static func record(_ key: String, _ value: String) -> Data {
        let rest = " \(key)=\(value)\n"
        var length = rest.utf8.count
        while String(length).utf8.count + rest.utf8.count != length { length = String(length).utf8.count + rest.utf8.count }
        return Data("\(length)\(rest)".utf8)
    }

    private static func block(_ path: String, type: String, size: UInt64, link: String, status: stat) -> Data {
        var block = [UInt8](repeating: 0, count: 512)
        func put(_ bytes: some Sequence<UInt8>, _ at: Int, _ width: Int) {
            for (i, byte) in bytes.prefix(width).enumerated() { block[at + i] = byte }
        }
        /// Octal, or 0 where the number does not fit: a pax record or nobody then says it.
        func number(_ value: UInt64, _ at: Int, _ width: Int) {
            let digits = String(value, radix: 8)
            let text = digits.count < width ? digits : "0"
            put((String(repeating: "0", count: width - 1 - text.count) + text).utf8, at, width)
        }
        put(path.utf8, 0, 100)
        number(UInt64(status.st_mode & 0o7777), 100, 8)
        number(UInt64(status.st_uid), 108, 8)
        number(UInt64(status.st_gid), 116, 8)
        number(size, 124, 12)
        number(UInt64(max(0, status.st_mtimespec.tv_sec)), 136, 12)
        put(repeatElement(32, count: 8), 148, 8)
        put(type.utf8, 156, 1)
        put(link.utf8, 157, 100)
        put("ustar\u{0}00".utf8, 257, 8)
        number(block.reduce(0) { $0 + UInt64($1) }, 148, 7)
        return Data(block)
    }
}

private extension FixedWidthInteger {
    var littleEndianBytes: [UInt8] { withUnsafeBytes(of: littleEndian, Array.init) }
}
