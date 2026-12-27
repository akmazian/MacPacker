//
//  StreamCompressor.swift
//  Modules
//
//  Quick Compress's formats beside zip and 7z: the ones sequencing data and
//  Linux machines use. Written here rather than by 7-Zip, and only ever as new
//  files, so none of the editing the other two formats allow applies.
//

import Foundation

public enum StreamFormat: String, CaseIterable, Sendable {
    case gz
    case tarGz = "tar.gz"
    case zst
    case tarZst = "tar.zst"
    case tar

    /// One file in, one file out. A folder needs the tar around it.
    var isSingleFile: Bool { self == .gz || self == .zst }
    var withTar: StreamFormat { self == .gz ? .tarGz : self == .zst ? .tarZst : self }
}

enum StreamError: LocalizedError {
    case compressionFailed
    case changed(String)
    case unreadable(String)
    case sameName(String)

    var errorDescription: String? {
        switch self {
        case .compressionFailed: "The data could not be compressed."
        case .changed(let name): "\(name) changed while it was being compressed. Try again once nothing is writing to it."
        case .unreadable(let name): "\(name) could not be read."
        case .sameName(let name): "Two of these are called \(name), and an archive can hold only one of them. Rename one and try again."
        }
    }

    /// Throws when two of `urls` would get the same name at the top of an
    /// archive, where the second would take the place of the first.
    static func checkNames(_ urls: [URL]) throws {
        var names = Set<String>()
        for url in Set(urls.map(\.standardizedFileURL)) where !names.insert(url.lastPathComponent).inserted {
            throw StreamError.sameName(url.lastPathComponent)
        }
    }
}

enum StreamCompressor {
    /// Writes `files` into `folder` and returns what it wrote: for gz and zst one
    /// file each, `reads.fastq` to `reads.fastq.gz`, with a folder as a tar; for
    /// the tars, one archive of everything. Existing files are never replaced,
    /// and a file only gets its name once it is complete.
    static func compress(
        _ files: [URL], as format: StreamFormat, in folder: URL, progress: @escaping (Int) -> Void
    ) throws -> [URL] {
        if !format.isSingleFile { try StreamError.checkNames(files) }
        let jobs: [(files: [Entry], format: StreamFormat, name: String)] = try outputs(files, format, folder).map {
            (try $0.files.flatMap { try entries($0, path: $0.lastPathComponent) }, $0.format, $0.name)
        }
        let total = max(1, jobs.flatMap(\.files).reduce(0) { $0 + $1.size })
        var done: UInt64 = 0, shown = -1
        let count = { (bytes: Int) in
            done += UInt64(bytes)
            let percent = Int(min(done, total) * 100 / total)
            if percent > shown { shown = percent; progress(percent) }
        }

        var written: [URL] = []
        do {
            for job in jobs {
                let part = folder.appendingPathComponent(".\(UUID().uuidString).part")
                defer { try? FileManager.default.removeItem(at: part) }
                try write(job.files, as: job.format, to: part, count: count)
                let target = unique(job.name, extensions: job.format.rawValue, in: folder)
                try FileManager.default.moveItem(at: part, to: target)
                written.append(target)
            }
        } catch {
            for url in written { try? FileManager.default.removeItem(at: url) }
            throw error
        }
        if shown < 100 { progress(100) }
        return written
    }

    /// What `compress` will call its first file, unless that is taken.
    static func name(_ files: [URL], as format: StreamFormat, in folder: URL) -> String {
        let first = outputs(files, format, folder)[0]
        return "\(first.name).\(first.format.rawValue)"
    }

    private static func outputs(
        _ files: [URL], _ format: StreamFormat, _ folder: URL
    ) -> [(files: [URL], format: StreamFormat, name: String)] {
        if format.isSingleFile {
            return files.map { ([$0], $0.isFolder ? format.withTar : format, $0.lastPathComponent) }
        }
        return [(files, format, files.count == 1 ? files[0].lastPathComponent : folder.lastPathComponent)]
    }

    private static func write(_ files: [Entry], as format: StreamFormat, to url: URL, count: (Int) -> Void) throws {
        let file = try FileSink(url)
        let sink: ByteSink = switch format {
        case .gz, .tarGz: BGZFSink(file)
        case .zst, .tarZst: try ZstdSink(file)
        case .tar: file
        }
        if format.isSingleFile {
            try copy(files[0], to: sink, count: count)
            return try sink.finish()
        }
        let tar = TarWriter(sink: sink)
        for entry in files {
            try tar.header(entry.path, kind: entry.kind, size: entry.size, link: entry.link, status: entry.status)
            guard entry.kind == .file else { continue }
            try copy(entry, to: sink, count: count)
            try tar.pad(entry.size)
        }
        try tar.finish()
    }

    private static func copy(_ entry: Entry, to sink: ByteSink, count: (Int) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: entry.url)
        defer { try? handle.close() }
        var size: UInt64 = 0
        while try autoreleasepool(invoking: {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { return false }
            size += UInt64(data.count)
            // checked before it is written: a tar's header has promised the size
            guard size <= entry.size else { throw StreamError.changed(entry.url.lastPathComponent) }
            try sink.write(data)
            count(data.count)
            return true
        }) {}
        guard size == entry.size else { throw StreamError.changed(entry.url.lastPathComponent) }
    }

    // MARK: What is compressed

    private struct Entry {
        let url: URL
        let path: String
        let kind: TarWriter.Kind
        let status: stat
        var link = ""
        var size: UInt64 { kind == .file ? UInt64(status.st_size) : 0 }
    }

    /// `url` and everything below it, sorted. A link dropped by itself stands for
    /// its file; one inside a folder is stored as a link.
    private static func entries(_ url: URL, path: String, inside: Bool = false) throws -> [Entry] {
        let name = url.lastPathComponent
        if inside, name == ".DS_Store" || name.hasPrefix("._") { return [] }
        var status = stat()
        guard (inside ? lstat(url.path, &status) : stat(url.path, &status)) == 0 else { throw StreamError.unreadable(name) }
        let fm = FileManager.default
        switch status.st_mode & S_IFMT {
        case S_IFREG: return [Entry(url: url, path: path, kind: .file, status: status)]
        case S_IFLNK:
            return [Entry(url: url, path: path, kind: .link, status: status, link: try fm.destinationOfSymbolicLink(atPath: url.path))]
        case S_IFDIR:
            return try [Entry(url: url, path: path, kind: .folder, status: status)]
                + fm.contentsOfDirectory(atPath: url.path).sorted().flatMap {
                    try entries(url.appendingPathComponent($0), path: "\(path)/\($0)", inside: true)
                }
        default: return []   // sockets and pipes hold nothing to store
        }
    }

    /// "a.fastq.gz", "a 2.fastq.gz", …: the number goes before the extensions.
    private static func unique(_ name: String, extensions: String, in folder: URL) -> URL {
        let (stem, ext) = ((name as NSString).deletingPathExtension, (name as NSString).pathExtension)
        let tail = (ext.isEmpty ? "" : ".\(ext)") + ".\(extensions)"
        var url = folder.appendingPathComponent(stem + tail), n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(stem) \(n)\(tail)")
            n += 1
        }
        return url
    }
}

private extension URL {
    var isFolder: Bool {
        var folder: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &folder) && folder.boolValue
    }
}
