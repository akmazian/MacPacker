//
//  LostFilesTests.swift
//  Modules
//
//  Files that used to go missing, or come out empty, without a word.
//

import Foundation
import Testing
@testable import Swift7zip
@testable import Core

extension AllCoreTests {
    @MainActor struct LostFilesTests {
        private func shell(_ script: String, in dir: URL) throws {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = ["-ec", script]
            p.currentDirectoryURL = dir
            try p.run()
            p.waitUntilExit()
            try #require(p.terminationStatus == 0, "\(script)")
        }

        private func text(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }

        private func folder(_ name: String, in dir: URL) throws -> URL {
            let url = dir.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        // MARK: Hard links

        /// `a/data.txt`, and `b/link.txt` and `c/again.txt` hard-linked to it.
        private func hardLinked(in dir: URL) throws -> SevenZipArchive {
            try shell("""
                mkdir -p t/a t/b t/c; echo genome > t/a/data.txt
                ln t/a/data.txt t/b/link.txt; ln t/a/data.txt t/c/again.txt
                tar -cf t.tar -C t a/data.txt b/link.txt c/again.txt
                """, in: dir)
            return try SevenZipArchive(url: dir.appendingPathComponent("t.tar"))
        }

        @Test func hardLinksComeOutWithTheirContents() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try hardLinked(in: dir)
            let out = try folder("out", in: dir)
            try archive.extractAll(to: out)
            for path in ["a/data.txt", "b/link.txt", "c/again.txt"] {
                #expect(try text(out.appendingPathComponent(path)) == "genome\n", "\(path)")
            }
        }

        /// The link alone: what it links to isn't extracted, and isn't left behind.
        @Test func aHardLinkByItselfComesOutWithItsContents() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let archive = try hardLinked(in: dir)
            let indices = try archive.entries.filter { $0.path != "a/data.txt" }.map(\.index)
            #expect(indices.count == 2)

            let both = try folder("both", in: dir)
            try archive.extract(indices: indices, to: both)
            #expect(try text(both.appendingPathComponent("b/link.txt")) == "genome\n")
            #expect(try text(both.appendingPathComponent("c/again.txt")) == "genome\n")
            #expect(!FileManager.default.fileExists(atPath: both.appendingPathComponent("a").path))

            let one = try folder("one", in: dir)
            try archive.extract(index: indices[1], to: one)
            #expect(try text(one.appendingPathComponent("c/again.txt")) == "genome\n")
        }

        /// A hard link to a symbolic link must not reach the file that one points at.
        @Test func aHardLinkDoesNotFollowASymbolicLink() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try shell("""
                echo private > victim.txt
                python3 - <<'P'
                import tarfile
                t = tarfile.open("t.tar", "w")
                a = tarfile.TarInfo("s"); a.type = tarfile.SYMTYPE; a.linkname = "../victim.txt"; t.addfile(a)
                b = tarfile.TarInfo("h"); b.type = tarfile.LNKTYPE; b.linkname = "s"; b.mode = 0o777; t.addfile(b)
                t.close()
                P
                """, in: dir)
            let out = try folder("out", in: dir)
            try? SevenZipArchive(url: dir.appendingPathComponent("t.tar")).extractAll(to: out)
            var status = stat()
            #expect(lstat(dir.appendingPathComponent("victim.txt").path, &status) == 0)
            #expect(status.st_nlink == 1)
            if lstat(out.appendingPathComponent("h").path, &status) == 0 {
                #expect(status.st_mode & S_IFMT == S_IFLNK)
            }
        }

        // MARK: gzip names

        /// A renamed gzip comes out under its own name, as gunzip does it. The
        /// name in its header is the one it had when it was compressed, so
        /// GSM1_barcodes.tsv.gz and GSM2_barcodes.tsv.gz both became
        /// barcodes.tsv and the second replaced the first.
        @Test func aRenamedGzipKeepsItsNewName() throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            try shell("""
                for n in 1 2; do echo cells$n > barcodes.tsv; gzip barcodes.tsv; mv barcodes.tsv.gz GSM${n}_barcodes.tsv.gz; done
                """, in: dir)
            let out = try folder("out", in: dir)
            for n in 1...2 {
                let archive = try SevenZipArchive(url: dir.appendingPathComponent("GSM\(n)_barcodes.tsv.gz"))
                #expect(try archive.entries.map(\.path) == ["GSM\(n)_barcodes.tsv"])
                try archive.extractAll(to: out)
            }
            #expect(try text(out.appendingPathComponent("GSM1_barcodes.tsv")) == "cells1\n")
            #expect(try text(out.appendingPathComponent("GSM2_barcodes.tsv")) == "cells2\n")
        }

        // MARK: Two files of one name

        private func sameName(in dir: URL) throws -> [URL] {
            try ["s1", "s2"].map {
                let url = try folder($0, in: dir).appendingPathComponent("reads.fastq")
                try Data($0.utf8).write(to: url)
                return url
            }
        }

        @Test(arguments: [StreamFormat.tar, .tarGz, .tarZst])
        func aTarOfTwoFilesOfOneNameIsRefused(format: StreamFormat) throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let files = try sameName(in: dir)
            let error = #expect(throws: (any Error).self) {
                try StreamCompressor.compress(files, as: format, in: dir) { _ in }
            }
            #expect(error?.localizedDescription.contains("reads.fastq") == true)
            #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() == ["s1", "s2"])
        }

        @Test func aZipOfTwoFilesOfOneNameIsRefused() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let compressor = DropCompressor(
                catalog: ArchiveTypeCatalog(), engineSelector: ArchiveEngineSelector7zip(), folderAccess: { _ in true })
            let job = try #require(compressor.compress(files: try sameName(in: dir), options: .init(format: .zip)))
            await job.task?.value
            guard case .failed(let message) = job.outcome else {
                Issue.record("one of the two files is missing: \(job.outcome)")
                return
            }
            #expect(message.contains("reads.fastq"))
        }

        // MARK: lz4

        /// Two frames, stored: "one\\n" and "two\\n".
        private static let frames = ["b25lCg==", "dHdvCg=="].map { text -> Data in
            let body = Data(base64Encoded: text)!
            return Data([0x04, 0x22, 0x4D, 0x18, 0x60, 0x40, 0x82, 4, 0, 0, 0x80]) + body + Data(count: 4)
        }

        @Test func everyFrameOfAnLZ4IsWritten() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("notes.txt.lz4")
            try (Self.frames[0] + Self.frames[1]).write(to: source)
            let item = ArchiveItem(name: "notes.txt", virtualPath: "notes.txt", type: .file)
            let (all, some) = (try folder("all", in: dir), try folder("some", in: dir))
            try await ArchiveSwcEngine().extract(source, to: all, passwordResolver: { _ in nil })
            _ = try await ArchiveSwcEngine().extract(items: [item], from: source, to: some, passwordResolver: { _ in nil })
            #expect(try text(all.appendingPathComponent("notes.txt")) == "one\ntwo\n")
            #expect(try text(some.appendingPathComponent("notes.txt")) == "one\ntwo\n")
        }

        @Test func aDamagedLZ4IsAnError() async throws {
            let dir = try makeTempDir()
            defer { try? FileManager.default.removeItem(at: dir) }
            let source = dir.appendingPathComponent("cut.txt.lz4")
            try Self.frames[0].prefix(13).write(to: source)
            await #expect(throws: (any Error).self) {
                try await ArchiveSwcEngine().extract(source, to: dir, passwordResolver: { _ in nil })
            }
        }
    }
}
