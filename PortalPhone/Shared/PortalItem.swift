import SwiftUI
import PhotosUI
import AVFoundation
import UniformTypeIdentifiers
import QuickLookThumbnailing

/// Something ready to throw at the Mac.
struct PortalItem: Identifiable {
    enum Kind: String { case image, video, file, text }
    enum Payload { case file(URL), text(String) }

    let id = UUID()
    let kind: Kind
    let name: String
    let payload: Payload
    var thumbnail: UIImage?
    /// Shown instead of the computed subtitle (e.g. an incoming file not on disk yet).
    var detail: String?

    var subtitle: String {
        if let detail { return detail }
        switch payload {
        case .text(let s): return "\(s.count) characters"
        case .file(let url):
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? 0
            return ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
        }
    }
}

// MARK: - Landing styles (must match PortalStyle on the Mac)

enum LandingStyle: String, CaseIterable, Identifiable {
    case rainbow, plane, volcano, glide
    var id: String { rawValue }
    var title: String {
        switch self {
        case .rainbow: "Rainbow"
        case .plane: "Paper Plane"
        case .volcano: "Volcano"
        case .glide: "Glide"
        }
    }
    var symbol: String {
        switch self {
        case .rainbow: "rainbow"
        case .plane: "paperplane.fill"
        case .volcano: "mountain.2.fill"
        case .glide: "wind"
        }
    }
    var tint: Color {
        switch self {
        case .rainbow: Color(red: 1, green: 0.45, blue: 0.55)
        case .plane: Color(red: 0.45, green: 0.7, blue: 1)
        case .volcano: Color(red: 1, green: 0.55, blue: 0.2)
        case .glide: Color(red: 0.6, green: 0.9, blue: 0.8)
        }
    }
}

// MARK: - Loading from Photos / Files

/// A picked photo or video, copied out of the library at full quality.
struct PickedFile: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            PickedFile(url: try Loader.copyToTemp(received.file))
        }
        FileRepresentation(importedContentType: .image) { received in
            PickedFile(url: try Loader.copyToTemp(received.file))
        }
    }
}

enum Loader {
    static var tempDir: URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("outgoing", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Each copy gets its own folder, so the file keeps its real name (AirDrop
    /// and Portal both send the file name as-is).
    static func copyToTemp(_ src: URL) throws -> URL {
        let dir = tempDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent(src.lastPathComponent)
        try FileManager.default.copyItem(at: src, to: dst)
        return dst
    }

    static func cleanName(_ url: URL) -> String { url.lastPathComponent }

    static func item(fromPhoto pick: PhotosPickerItem) async -> PortalItem? {
        guard let file = try? await pick.loadTransferable(type: PickedFile.self) else { return nil }
        let isVideo = UTType(filenameExtension: file.url.pathExtension)?.conforms(to: .movie) ?? false
        return await item(for: file.url, kind: isVideo ? .video : .image)
    }

    static func item(fromImported url: URL) async -> PortalItem? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let local = try? copyToTemp(url) else { return nil }
        let type = UTType(filenameExtension: local.pathExtension)
        let kind: PortalItem.Kind = type?.conforms(to: .image) == true ? .image
            : type?.conforms(to: .movie) == true ? .video : .file
        return await item(for: local, kind: kind)
    }

    static func item(for url: URL, kind: PortalItem.Kind) async -> PortalItem {
        PortalItem(kind: kind, name: cleanName(url), payload: .file(url), thumbnail: await thumbnail(url))
    }

    static func thumbnail(_ url: URL) async -> UIImage? {
        let req = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 600, height: 600),
                                               scale: 3, representationTypes: .thumbnail)
        if let rep = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: req) {
            return rep.uiImage
        }
        return nil
    }

    static func cleanUp(_ item: PortalItem) {
        if case .file(let url) = item.payload, url.path.hasPrefix(tempDir.path) {
            let parent = url.deletingLastPathComponent()
            try? FileManager.default.removeItem(at: parent.path == tempDir.path ? url : parent)
        }
    }
}
