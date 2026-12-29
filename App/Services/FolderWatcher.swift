import Foundation
#if os(macOS)
import CoreServices
#endif

/// Notices when something under the chosen folder changes while Sheaf is in front,
/// so a file renamed, added, or removed in Finder or Files shows up without the
/// user asking for a scan. It only reports that something changed; the scan decides
/// what. It reads nothing and writes nothing, and holding the lease keeps the
/// folder readable for as long as it watches.
///
/// On the Mac the system reports every change under the folder. On iPhone and iPad
/// it reports changes to the folder itself and those made through file coordination,
/// which is how Files and iCloud Drive make theirs; anything else is found at the
/// next activation, as before.
final class FolderWatcher: NSObject, @unchecked Sendable {
    private let lease: PDFFolderLease
    private let changed: @Sendable () -> Void
    private let queue = DispatchQueue(label: "Sheaf.FolderWatcher", qos: .utility)
    #if os(macOS)
    private var stream: FSEventStreamRef?
    #else
    private var source: (any DispatchSourceFileSystemObject)?
    private let presenterQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    #endif
    private let lock = NSLock()
    private var stopped = false

    /// `changed` is called off the main actor, possibly many times for one change.
    init(lease: PDFFolderLease, changed: @escaping @Sendable () -> Void) {
        self.lease = lease
        self.changed = changed
        super.init()
        start()
    }

    deinit { stop() }

    private func start() {
        #if os(macOS)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue().report()
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)
        guard let stream = FSEventStreamCreate(kCFAllocatorDefault, callback, &context,
                                               [lease.rootURL.path] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0, flags) else { return }
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return
        }
        self.stream = stream
        #else
        let descriptor = open(lease.rootURL.path, O_EVTONLY)
        if descriptor >= 0 {
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor, eventMask: [.write, .rename, .delete, .extend, .link], queue: queue)
            source.setEventHandler { [weak self] in self?.report() }
            source.setCancelHandler { close(descriptor) }
            source.resume()
            self.source = source
        }
        NSFileCoordinator.addFilePresenter(self)
        #endif
    }

    /// Ends watching. Safe to call more than once; nothing is reported afterwards.
    func stop() {
        lock.lock()
        let wasStopped = stopped
        stopped = true
        lock.unlock()
        guard !wasStopped else { return }
        #if os(macOS)
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        // A callback already on the queue finishes before this returns, so none
        // can reach this object after it is gone.
        queue.sync {}
        stream = nil
        #else
        source?.cancel()
        source = nil
        NSFileCoordinator.removeFilePresenter(self)
        #endif
    }

    private func report() {
        lock.lock()
        let isStopped = stopped
        lock.unlock()
        if !isStopped { changed() }
    }
}

#if !os(macOS)
extension FolderWatcher: NSFilePresenter {
    var presentedItemURL: URL? { lease.rootURL }
    var presentedItemOperationQueue: OperationQueue { presenterQueue }
    func presentedItemDidChange() { report() }
    func presentedSubitemDidChange(at url: URL) { report() }
    func presentedSubitemDidAppear(at url: URL) { report() }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { report() }
    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        report()
        completionHandler(nil)
    }
}
#endif
