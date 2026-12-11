import Darwin
import Foundation

/// Calls back shortly after the accounts file changes, however it was written.
///
/// Editors, and this app's own save, replace the file with a new one rather than writing into
/// it, and the config may be a symlink into another folder, so a watch on the file alone would
/// go quiet after the first save. Instead this watches the folder holding each link on the way
/// to the real file, which notices it being replaced, deleted or created, plus the file itself
/// for editors that write in place, and sets the watches up again after every change. A folder
/// that doesn't exist yet is watched through its nearest existing parent.
///
/// A change is reported once the file has been quiet for `delay`, as editors may save in
/// several steps, and only when the file is a different one or its size or modification time
/// moved, so other files in the same folder, like the snapshot cache, don't wake the app.
final class ConfigWatcher: @unchecked Sendable {
    /// Identifies one version of a file on the path, or nil where nothing exists.
    private struct FileID: Equatable {
        var device: dev_t
        var inode: ino_t
        var size: off_t
        var seconds: Int
        var nanoseconds: Int
    }

    let path: String
    private let delay: TimeInterval
    private let onChange: @Sendable () -> Void
    /// Everything below is only touched on this queue, or in deinit.
    private let queue = DispatchQueue(label: "be.kletse.ai-usage.config-watcher")
    private var sources: [DispatchSourceFileSystemObject] = []
    private var settle: DispatchWorkItem?
    private var seen: [FileID?] = []

    init(path: String, delay: TimeInterval = 0.4, onChange: @escaping @Sendable () -> Void) {
        self.path = path
        self.delay = delay
        self.onChange = onChange
        queue.sync {
            watch()
            seen = Self.chain(of: path).map(Self.fileID)
        }
    }

    deinit {
        settle?.cancel()
        // Each source's cancel handler closes its descriptor.
        sources.forEach { $0.cancel() }
    }

    /// Something on the path stirred: wait for it to settle, then look.
    private func stirred() {
        settle?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.check() }
        settle = work
        queue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func check() {
        settle = nil
        // Watch the new layout before reading it, so a change made in between still wakes us.
        watch()
        let current = Self.chain(of: path).map(Self.fileID)
        guard current != seen else { return }
        seen = current
        onChange()
    }

    private func watch() {
        sources.forEach { $0.cancel() }
        sources = []
        let chain = Self.chain(of: path)
        var folders: [String] = []
        for link in chain {
            let folder = Self.existingFolder(containing: link)
            if !folders.contains(folder) { folders.append(folder) }
        }
        for folder in folders {
            add(folder, events: [.write, .delete, .rename])
        }
        // The real file, for writes into it; replacing it shows up in its folder instead.
        if let file = chain.last, FileManager.default.fileExists(atPath: file) {
            add(file, events: [.write, .extend, .delete, .rename, .attrib])
        }
    }

    private func add(_ path: String, events: DispatchSource.FileSystemEvent) {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: events, queue: queue)
        source.setEventHandler { [weak self] in self?.stirred() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        sources.append(source)
    }

    /// The path followed through any symlinks, ending at the real file, even when the last
    /// link points at a file that doesn't exist yet.
    static func chain(of path: String) -> [String] {
        var chain = [path]
        var current = path
        // A bound stops a symlink loop.
        while chain.count < 32, let target = try? FileManager.default.destinationOfSymbolicLink(atPath: current) {
            // Joined as text and left unnormalized, like `AppConfig.linkTarget`: the system takes
            // `..` from wherever the link's folder really is, which may itself be a link.
            let folder = (current as NSString).deletingLastPathComponent
            current = target.hasPrefix("/") || folder.isEmpty ? target : folder + "/" + target
            chain.append(current)
        }
        return chain
    }

    private static func existingFolder(containing path: String) -> String {
        var folder = (path as NSString).deletingLastPathComponent
        var isDirectory: ObjCBool = false
        while folder.count > 1,
              !(FileManager.default.fileExists(atPath: folder, isDirectory: &isDirectory) && isDirectory.boolValue) {
            folder = (folder as NSString).deletingLastPathComponent
        }
        return folder.isEmpty ? "/" : folder
    }

    private static func fileID(_ path: String) -> FileID? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return FileID(device: info.st_dev, inode: info.st_ino, size: info.st_size,
                      seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }
}
