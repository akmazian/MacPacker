//
//  StreamCompressorTests.swift
//  Modules
//
//  gz (as bgzip), zst and tar output, read back by other programs.
//

import Foundation
import Testing
@testable import Core

@Suite struct StreamCompressorTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("stream-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    private func file(_ name: String, _ data: Data) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
        return url
    }

    private func run(_ tool: String, _ args: [String]) throws -> Data {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0, "\(tool) \(args)")
        return data
    }

    /// Lines like a VCF's, longer than one batch of blocks.
    private static let text = Data((0..<900_000).map { "chr1\t\($0 * 7)\t.\tA\tG\n" }.joined().utf8)

    /// Walks the blocks by their stored sizes, as an indexer does.
    private func blockSizes(_ data: Data) throws -> [Int] {
        var sizes: [Int] = [], at = 0
        while at < data.count {
            let h = [UInt8](data[at..<at + 18])
            #expect(Array(h[0..<4]) == [31, 139, 8, 4])
            #expect(Array(h[10..<16]) == [6, 0, 66, 67, 2, 0])
            let size = Int(h[16]) + Int(h[17]) << 8 + 1
            sizes.append(size)
            at += size
        }
        #expect(at == data.count)
        return sizes
    }

    @Test func gzIsBlockGzipThatGzipReads() throws {
        let source = try file("calls.vcf", Self.text)
        let out = try StreamCompressor.compress([source], as: .gz, in: dir) { _ in }
        #expect(out.map(\.lastPathComponent) == ["calls.vcf.gz"])
        #expect(try run("/usr/bin/gzip", ["-dc", out[0].path]) == Self.text)
        let sizes = try blockSizes(Data(contentsOf: out[0]))
        #expect(sizes.count == Self.text.count / 65280 + 2)
        #expect(sizes.last == 28, "the end-of-file block")
    }

    @Test func dataThatDoesNotCompressStillFitsItsBlocks() throws {
        var random = SystemRandomNumberGenerator()
        let noise = Data((0..<300_000).map { _ in UInt8.random(in: 0...255, using: &random) })
        let out = try StreamCompressor.compress([try file("noise.bin", noise)], as: .gz, in: dir) { _ in }
        #expect(try run("/usr/bin/gzip", ["-dc", out[0].path]) == noise)
        _ = try blockSizes(Data(contentsOf: out[0]))
    }

    @Test func anEmptyFileIsJustTheEndBlock() throws {
        let out = try StreamCompressor.compress([try file("empty.bed", Data())], as: .gz, in: dir) { _ in }
        #expect(try Data(contentsOf: out[0]).count == 28)
        #expect(try run("/usr/bin/gzip", ["-dc", out[0].path]).isEmpty)
    }

    @Test func eachFileGetsItsOwnGzAndAFolderATar() throws {
        let a = try file("a_R1.fastq", Data("@r\nACGT\n+\nIIII\n".utf8))
        let b = try file("a_R2.fastq", Data("@r\nTTTT\n+\nIIII\n".utf8))
        _ = try file("run/x.txt", Data("x".utf8))
        let out = try StreamCompressor.compress([a, b, dir.appendingPathComponent("run")], as: .gz, in: dir) { _ in }
        #expect(out.map(\.lastPathComponent) == ["a_R1.fastq.gz", "a_R2.fastq.gz", "run.tar.gz"])
    }

    @Test func nothingIsOverwrittenOrLeftHalfWritten() throws {
        let source = try file("a.fastq", Data("one".utf8))
        let first = try StreamCompressor.compress([source], as: .gz, in: dir) { _ in }
        let before = try Data(contentsOf: first[0])
        try Data("two".utf8).write(to: source)
        let second = try StreamCompressor.compress([source], as: .gz, in: dir) { _ in }
        #expect(second[0].lastPathComponent == "a 2.fastq.gz")
        #expect(try Data(contentsOf: first[0]) == before)

        #expect(throws: (any Error).self) {
            try StreamCompressor.compress([dir.appendingPathComponent("gone.fastq")], as: .gz, in: dir) { _ in }
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(names.sorted() == ["a 2.fastq.gz", "a.fastq", "a.fastq.gz"])
    }

    @Test(arguments: [StreamFormat.tar, .tarGz, .tarZst])
    func tarKeepsTheTree(_ format: StreamFormat) throws {
        let fm = FileManager.default
        let long = String(repeating: "d", count: 90) + "/" + String(repeating: "f", count: 90) + "é.txt"
        _ = try file("run/\(long)", Data("long".utf8))
        _ = try file("run/.DS_Store", Data("mac".utf8))
        _ = try file("run/big.txt", Self.text)
        let script = try file("run/go.sh", Data("#!/bin/sh\n".utf8))
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try fm.createSymbolicLink(atPath: dir.appendingPathComponent("run/link").path, withDestinationPath: "go.sh")
        try fm.createDirectory(at: dir.appendingPathComponent("run/empty"), withIntermediateDirectories: true)

        let out = try StreamCompressor.compress([dir.appendingPathComponent("run")], as: format, in: dir) { _ in }
        #expect(out[0].lastPathComponent == "run." + format.rawValue)
        var tar = out[0]
        if format == .tarZst {
            tar = dir.appendingPathComponent("plain.tar")
            try ZstdSink.decompress(Data(contentsOf: out[0])).write(to: tar)
        }
        let back = dir.appendingPathComponent("back")
        try fm.createDirectory(at: back, withIntermediateDirectories: true)
        _ = try run("/usr/bin/tar", ["-xf", tar.path, "-C", back.path])
        let run = back.appendingPathComponent("run")
        #expect(try String(contentsOf: run.appendingPathComponent(long), encoding: .utf8) == "long")
        #expect(try Data(contentsOf: run.appendingPathComponent("big.txt")) == Self.text)
        #expect(try fm.destinationOfSymbolicLink(atPath: run.appendingPathComponent("link").path) == "go.sh")
        #expect(fm.isExecutableFile(atPath: run.appendingPathComponent("go.sh").path))
        #expect(fm.fileExists(atPath: run.appendingPathComponent("empty").path))
        #expect(!fm.fileExists(atPath: run.appendingPathComponent(".DS_Store").path))
    }

    @Test func zstReadsBack() throws {
        let out = try StreamCompressor.compress([try file("a.fasta", Self.text)], as: .zst, in: dir) { _ in }
        #expect(out[0].lastPathComponent == "a.fasta.zst")
        #expect(try ZstdSink.decompress(Data(contentsOf: out[0])) == Self.text)
    }

    @Test func progressEndsAtOneHundred() throws {
        nonisolated(unsafe) var seen: [Int] = []
        _ = try StreamCompressor.compress([try file("a.txt", Self.text)], as: .gz, in: dir, progress: { seen.append($0) })
        #expect(seen == seen.sorted() && seen.last == 100 && seen.count > 2)
    }
}
