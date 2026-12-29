import Foundation
import Darwin
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import SheafCore

/// First-page pictures of PDFs, drawn on this device from the file where it lives.
/// A cover is named by the PDF's contents hash, so a renamed file keeps its cover
/// and a rewritten one gets a new one. Covers are kept in the system's Caches
/// folder, which the system may empty; they are drawn again when next shown. The
/// PDF itself is only read. A PDF still in iCloud is not downloaded for its cover.
actor SheafCoverStore {
    static let shared = SheafCoverStore()

    /// How large a cover is wanted. A row's cover is a few dozen points tall, so it gets a
    /// small picture made from the saved one, not the whole cover scaled down each time it is drawn.
    enum Size: Sendable {
        case full, row
        fileprivate var suffix: String { self == .full ? "" : "-row" }
    }

    /// The longest side of a saved cover, in pixels. Enough for the grid at 2x.
    private static let side: CGFloat = 480
    /// The longest side of a row's cover, in pixels. Enough for the list at 3x.
    private static let rowSide = 160
    /// The most the covers kept in memory may take, in bytes of pixels. A whole cover takes
    /// about 0.7 MB, so counting covers alone let a few hundred of them hold a few hundred MB.
    static let memoryLimit = Int(min(max(ProcessInfo.processInfo.physicalMemory / 128, 24 << 20), 96 << 20))
    private let cache: CoverDirectory?
    private let renderer: @Sendable (URL) async -> CGImage?
    /// NSCache is safe to use from any thread.
    private nonisolated(unsafe) let memory = NSCache<NSString, CGImage>()
    private var failed: Set<String> = []
    /// A verified picture belongs to every copy. Losing access to one path
    /// says nothing about another copy that joined the same request.
    private struct Pending {
        let path: String
        let folder: PDFFolder
        let task: Task<CGImage?, Never>

        func uses(_ otherPath: String, in otherFolder: PDFFolder) -> Bool {
            folder === otherFolder && path.utf8.elementsEqual(otherPath.utf8)
        }
    }

    /// Covers being read or made, by the key they are kept under.
    private var running: [String: Pending] = [:]
    /// Both sizes can share one verified first page.
    private var drawing: [String: Pending] = [:]

    init() {
        self.init(directory: (try? FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?
            .appendingPathComponent("Sheaf/Covers", isDirectory: true))
    }

    /// `directory` is where covers are saved. Checks give a folder of their own.
    init(directory: URL?, renderer: (@Sendable (URL) async -> CGImage?)? = nil) {
        memory.totalCostLimit = Self.memoryLimit
        self.cache = directory.flatMap(CoverDirectory.init)
        self.renderer = renderer ?? { await Self.render($0) }
    }

    /// A cover already in memory in this launch, without waiting.
    nonisolated func remembered(_ sha256: String, size: Size = .full) -> CGImage? {
        memory.object(forKey: (sha256 + size.suffix) as NSString)
    }

    /// The cover a PDF's tile or row shows. A PDF no longer in the folder is never opened or
    /// downloaded for its cover: it shows the one saved earlier, if there is one. Any other
    /// PDF's cover is read where it was saved, or drawn from the file where it lives.
    func load(sha256: String, relativePath: String, missing: Bool, in folder: PDFFolder, size: Size = .full) async -> CGImage? {
        if missing { return await savedCover(sha256: sha256, size: size) }
        return await cover(sha256: sha256, relativePath: relativePath, in: folder, size: size)
    }

    /// The cover saved for a PDF, read without opening the PDF and kept in memory once read.
    /// Nil when none was saved: nothing is drawn.
    func savedCover(sha256: String, size: Size = .full) async -> CGImage? {
        guard PDFLibraryPath.isDigest(sha256), let cache else { return nil }
        let key = sha256 + size.suffix
        if let image = memory.object(forKey: key as NSString) { return image }
        guard let image = await Self.read(sha256, in: cache, size: size) else { return nil }
        memory.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height)
        return image
    }

    func cover(sha256: String, relativePath: String, in folder: PDFFolder, size: Size = .full) async -> CGImage? {
        guard PDFLibraryPath.isDigest(sha256) else { return nil }
        let key = sha256 + size.suffix
        if let image = memory.object(forKey: key as NSString) { return image }
        while let pending = running[key] {
            let image = await pending.task.value
            if image != nil || pending.uses(relativePath, in: folder) || Task.isCancelled { return image }
        }
        guard !failed.contains(sha256) else { return nil }
        // Covers are what the person is looking at, so they are made ahead of background reading.
        // The saved picture is read and decoded off this actor, so several can be at once and
        // none is decoded on the main thread as it is first shown.
        let task = Task<CGImage?, Never>(priority: .userInitiated) {
            // Retire the task before any waiter can try a different copy.
            defer { self.running[key] = nil }
            let image: CGImage?
            if let cache = self.cache, let saved = await Self.read(sha256, in: cache, size: size) {
                image = saved
            } else if let drawn = await self.drawn(sha256: sha256, relativePath: relativePath, in: folder) {
                image = size == .full ? drawn : await Self.reduced(drawn)
            } else { return nil }
            if let image { self.memory.setObject(image, forKey: key as NSString, cost: image.bytesPerRow * image.height) }
            return image
        }
        running[key] = Pending(path: relativePath, folder: folder, task: task)
        return await task.value
    }

    /// Draws a PDF's first page and saves it. A file that cannot be opened now may be readable
    /// later: only a PDF that was read and has no first page to draw is remembered as having no cover.
    private func drawn(sha256: String, relativePath: String, in folder: PDFFolder) async -> CGImage? {
        while let pending = drawing[sha256] {
            let image = await pending.task.value
            if image != nil || pending.uses(relativePath, in: folder) || Task.isCancelled { return image }
        }
        guard !failed.contains(sha256) else { return nil }
        let task = Task<CGImage?, Never>(priority: .userInitiated) {
            defer { self.drawing[sha256] = nil }
            guard let lease = try? await folder.open(relativePath: relativePath, requestingDownload: false) else { return nil }
            defer { withExtendedLifetime(lease) {} }
            // The path might now hold a different PDF. Neither its pixels nor
            // a failed draw belong to the old digest, which other copies share.
            guard (try? await folder.contentMatches(lease, sha256: sha256)) == true else { return nil }
            let image = await self.renderer(lease.url)
            guard await folder.isUnchanged(lease) else { return nil }
            guard let image else {
                self.failed.insert(sha256)
                return nil
            }
            if let cache = self.cache { await Self.write(image, for: sha256, in: cache) }
            return image
        }
        drawing[sha256] = Pending(path: relativePath, folder: folder, task: task)
        return await task.value
    }

    /// Draws and saves the covers that are not saved yet, one at a time, so the
    /// covers are ready before they are scrolled to. They are saved, not kept in memory:
    /// a cover is read into memory when it is shown.
    func prepare(_ documents: [(sha256: String, relativePath: String)], in folder: PDFFolder) async {
        guard let fd = cache?.open() else { return }
        defer { Darwin.close(fd) }
        for document in documents {
            if Task.isCancelled { return }
            guard PDFLibraryPath.isDigest(document.sha256), !failed.contains(document.sha256) else { continue }
            var info = stat()
            guard drawing[document.sha256] == nil,
                  fstatat(fd, document.sha256 + ".jpg", &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { continue }
            _ = await drawn(sha256: document.sha256, relativePath: document.relativePath, in: folder)
            await Task.yield()
        }
    }

    /// Removes the saved covers that belong to no PDF in the library: a cover is named by a
    /// PDF's contents, so an edited file and a forgotten PDF each leave one behind. Only files
    /// in the covers folder that are named by a contents hash are removed, and one being
    /// drawn now is left. Returns how many were removed.
    @discardableResult
    func removeOrphans(keeping digests: Set<String>) -> Int {
        guard let fd = cache?.open() else { return 0 }
        guard let entries = fdopendir(fd) else { Darwin.close(fd); return 0 }
        defer { closedir(entries) }

        // Finish enumerating before changing the directory. Only a lowercase
        // hash plus ".jpg" can belong to us, even on a case-insensitive disk.
        var unused: [String] = []
        while true {
            if Task.isCancelled { return 0 }
            errno = 0
            guard let entry = readdir(entries) else {
                guard errno == 0 else { return 0 }
                break
            }
            guard entry.pointee.d_namlen == 68 else { continue }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(68), as: UTF8.self) }
            guard name.hasSuffix(".jpg") else { continue }
            let digest = String(name.dropLast(4))
            guard PDFLibraryPath.isDigest(digest), !digests.contains(digest), drawing[digest] == nil else { continue }
            unused.append(digest)
        }
        var removed = 0
        for digest in unused {
            if Task.isCancelled { break }
            let name = digest + ".jpg"
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  unlinkat(fd, name, 0) == 0 else { continue }
            removed += 1
            memory.removeObject(forKey: digest as NSString)
            memory.removeObject(forKey: (digest + Size.row.suffix) as NSString)
            failed.remove(digest)
        }
        return removed
    }

    /// Lets PDFs whose cover could not be drawn be tried again, such as after a download.
    func retryFailures() { failed.removeAll() }

    func releaseMemory() { memory.removeAllObjects() }

    /// Reads a saved cover, decoded here and now so that showing it decodes nothing.
    @concurrent
    private nonisolated static func read(_ digest: String, in cache: CoverDirectory, size: Size) async -> CGImage? {
        guard let data = cache.read(digest),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              (CGImageSourceGetType(source) as String?) == UTType.jpeg.identifier, CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0, max(width, height) <= Int(side) else { return nil }
        switch size {
        case .full:
            return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        case .row:
            return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: rowSide,
                kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        }
    }

    @concurrent
    private nonisolated static func render(_ url: URL) async -> CGImage? {
        draw(url)
    }

    /// A row's cover from a whole one that was just drawn.
    @concurrent
    private nonisolated static func reduced(_ image: CGImage) async -> CGImage? {
        let scale = min(1, CGFloat(rowSide) / CGFloat(max(image.width, image.height, 1)))
        let width = max(1, Int((CGFloat(image.width) * scale).rounded())), height = max(1, Int((CGFloat(image.height) * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return context.makeImage()
    }

    @concurrent
    private nonisolated static func write(_ image: CGImage, for digest: String, in cache: CoverDirectory) async {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return }
        cache.save(data as Data, for: digest)
    }

    /// Draws the first page on white. A locked or damaged PDF has no cover.
    private static func draw(_ url: URL) -> CGImage? {
        guard let document = CGPDFDocument(url as CFURL), document.isUnlocked, let page = document.page(at: 1) else { return nil }
        var box = page.getBoxRect(.cropBox)
        if box.isEmpty { box = page.getBoxRect(.mediaBox) }
        let turned = page.rotationAngle % 180 != 0
        let shown = turned ? CGSize(width: box.height, height: box.width) : box.size
        guard shown.width > 1, shown.height > 1, shown.width.isFinite, shown.height.isFinite else { return nil }
        let scale = side / max(shown.width, shown.height)
        let width = max(1, Int((shown.width * scale).rounded())), height = max(1, Int((shown.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        context.concatenate(page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        // getDrawingTransform never enlarges a page; small pages are scaled up to fill.
        let fitted = box.applying(page.getDrawingTransform(.cropBox, rect: target, rotate: 0, preserveAspectRatio: true))
        if fitted.width > 1, fitted.width < CGFloat(width) - 1, fitted.height < CGFloat(height) - 1 {
            let grow = min(CGFloat(width) / fitted.width, CGFloat(height) / fitted.height)
            context.concatenate(CGAffineTransform(translationX: box.midX, y: box.midY).scaledBy(x: grow, y: grow)
                .translatedBy(x: -box.midX, y: -box.midY))
        }
        context.drawPDFPage(page)
        return context.makeImage()
    }
}

/// Disk caching is optional. After the cache folder has been replaced, leave
/// the new contents alone until a fresh store opens the folder.
private struct CoverDirectory: Sendable {
    private let url: URL
    private let device: dev_t
    private let inode: ino_t

    init?(_ url: URL) {
        let parent = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        guard let fd = Self.openDirectory(url, create: true) else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        self.url = url
        device = info.st_dev
        inode = info.st_ino
    }

    /// The caller takes ownership of the descriptor.
    func open() -> Int32? {
        guard let fd = Self.openDirectory(url, create: false) else { return nil }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode else {
            Darwin.close(fd)
            return nil
        }
        return fd
    }

    // Even 480 x 480 uncompressed RGB pixels need less than 1 MiB.
    private static let maximumBytes = 2 << 20

    func read(_ digest: String) -> Data? {
        guard let directory = open() else { return nil }
        defer { Darwin.close(directory) }
        let fd = openat(directory, digest + ".jpg", O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= Self.maximumBytes,
              let data = try? handle.read(upToCount: Int(info.st_size) + 1),
              data.count == info.st_size else { return nil }
        return data
    }

    /// Publish only a finished JPEG. A damaged regular cache entry can be
    /// repaired, but an unexpected directory or link should be left alone.
    func save(_ data: Data, for digest: String) {
        guard !data.isEmpty, data.count <= Self.maximumBytes, let directory = open() else { return }
        defer { Darwin.close(directory) }
        let pending = "." + UUID().uuidString + ".tmp"
        let fd = openat(directory, pending, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        var installed = false
        defer { if !installed { unlinkat(directory, pending, 0) } }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch { return }
        let name = digest + ".jpg"
        var info = stat()
        if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
            guard info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1 else { return }
        } else if errno != ENOENT { return }
        installed = renameat(directory, pending, directory, name) == 0
    }

    private static func openDirectory(_ url: URL, create: Bool) -> Int32? {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let parent = Darwin.open(url.deletingLastPathComponent().path, flags)
        guard parent >= 0 else { return nil }
        defer { Darwin.close(parent) }
        let name = url.lastPathComponent
        if create, mkdirat(parent, name, S_IRWXU) != 0, errno != EEXIST { return nil }
        let fd = openat(parent, name, flags)
        return fd >= 0 ? fd : nil
    }
}
