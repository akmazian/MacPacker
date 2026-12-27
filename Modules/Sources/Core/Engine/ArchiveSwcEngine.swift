//
//  ArchiveSwcEngine.swift
//  Modules
//
//  Created by Stephan Arenswald on 14.12.25.
//

import Foundation
import SWCompression
import tb

private let log = tb.Logger(subsystem: "app.MacPacker", category: "engine")

final actor ArchiveSwcEngine: ArchiveEngine {
    private var statusContinuation: AsyncStream<EngineStatus>.Continuation?

    func statusStream() -> AsyncStream<EngineStatus> {
        AsyncStream { continuation in
            self.statusContinuation = continuation
            continuation.yield(.idle)
        }
    }
    
    private func emit(_ s: EngineStatus) {
        statusContinuation?.yield(s)
    }
    
    func cancel() async {
    }
    
    private func stripFileExtension( _ filename: String ) -> String {
        var components = filename.components(separatedBy: ".")
        guard components.count > 1 else { return filename }
        components.removeLast()
        return components.joined(separator: ".")
    }
    
    func loadArchive(
        url: URL,
        passwordResolver: ArchivePasswordResolver
    ) async throws -> ArchiveEngineLoadResult {
        let name = stripFileExtension(url.lastPathComponent)
        
        emit(.done)
        
        let item = ArchiveItem(name: String(name), virtualPath: name, type: .file)
        var items: [UUID: ArchiveItem] = [:]
        items[item.id] = item
        
        return ArchiveEngineLoadResult(
            items: items,
            hasTree: false,
            uncompressedSize: 0
        )
    }
    
    func extract(
        items: [ArchiveItem],
        from url: URL,
        to destination: URL,
        passwordResolver: @escaping ArchivePasswordResolver
    ) async throws -> ArchiveExtractionResult {
        let sourceFileName = url.lastPathComponent
        let extractedFileName = stripFileExtension(sourceFileName)
        let extractedFilePathName = destination.appendingPathComponent(extractedFileName, isDirectory: false)

        // blocking decompression — keep it off the cooperative pool
        return try await runBlocking {
            try Self.decompress(url, to: extractedFilePathName)
            let urlsByItemID: [UUID: URL] = [UUID(): extractedFilePathName]
            return ArchiveExtractionResult(urlsByItemID: urlsByItemID)
        }
    }
    
    func extract(
        _ url: URL,
        to destination: URL,
        passwordResolver: ArchivePasswordResolver
    ) async throws {
        let sourceFileName = url.lastPathComponent
        let extractedFileName = stripFileExtension(sourceFileName)
        let extractedFilePathName = destination.appendingPathComponent(extractedFileName, isDirectory: false)
        
        // blocking decompression — keep it off the cooperative pool
        try await runBlocking {
            try Self.decompress(url, to: extractedFilePathName)
        }
    }

    /// Every frame: a file that was appended to, or compressed in parts, has several.
    private static func decompress(_ url: URL, to destination: URL) throws {
        do {
            let frames = try LZ4.multiDecompress(data: Data(contentsOf: url, options: .mappedIfSafe))
            try Data(frames.joined()).write(to: destination)
        } catch let error as DataError {
            log.error("Could not decompress archive", context: ["error": "\(error)"])
            throw ArchiveError.extractionFailed("\(url.lastPathComponent) is damaged or incomplete")
        }
    }
    
    
}
