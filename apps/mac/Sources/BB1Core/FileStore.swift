import Darwin
import Foundation

/// Why something about files didn't work, in words for people.
public struct FileProblem: Error {
    public let why: String
    public init(_ why: String) { self.why = why }
}

/// Files on this Mac's disk, for Files.swift: what's in a drop (`scan`), and the ones coming in (`Incoming`).
/// The Rust app has the same in core/filestore.rs.
///
/// What comes in is written to a hidden folder inside the save folder (`.bb1-incoming/<transfer>`), and only
/// moves next to the others once all of it is there, so a half-arrived film never looks finished. That folder
/// is also what lets a transfer carry on: `at` holds the index of the item being written, and `<index>.part`
/// is as long as what arrived of it.
///
/// Names come from another computer, so nothing here trusts them: they can't leave the transfer's folder,
/// can't overwrite anything, and links are only made at the very end and only inside it.
public enum FileStore {
    static let incoming = ".bb1-incoming"
    /// Left on the disk after the last byte.
    static let spare: UInt64 = 200_000_000

    // MARK: What to send

    /// One thing to send, and where it is here.
    struct Item {
        var item: FileItem
        var source: String
    }

    struct Info {
        var isFolder, isFile, isLink, executable: Bool
        var size: UInt64
        var modified: Int64

        init(_ s: stat) {
            let kind = s.st_mode & S_IFMT
            isFolder = kind == S_IFDIR
            isFile = kind == S_IFREG
            isLink = kind == S_IFLNK
            executable = s.st_mode & S_IXUSR != 0
            size = UInt64(max(0, s.st_size))
            modified = Int64(s.st_mtimespec.tv_sec) * 1000 + Int64(s.st_mtimespec.tv_nsec) / 1_000_000
        }
    }

    static func info(_ path: String, followLinks: Bool) -> Info? {
        var s = stat()
        guard (followLinks ? stat(path, &s) : lstat(path, &s)) == 0 else { return nil }
        return Info(s)
    }

    static func name(_ path: String) -> String {
        let n = (path as NSString).lastPathComponent
        return n.isEmpty || n == "/" ? "Files" : n
    }

    /// "holiday.mov", "Holiday" or "3 files": what a transfer of these is called.
    public static func label(_ paths: [String]) -> String {
        if paths.count == 1 { return name(paths[0]) }
        let folders = paths.filter { info($0, followLinks: true)?.isFolder == true }.count
        return "\(paths.count) \(folders == paths.count ? "folders" : folders > 0 ? "items" : "files")"
    }

    /// Everything in these files and folders, in the order it's sent: folders before what's in them, links last.
    static func scan(_ paths: [String]) throws -> [Item] {
        var items: [Item] = [], links: [Item] = [], tops: [String] = []
        for path in paths {
            // Two files of the same name from different folders.
            let top = unique(name(path)) { n in tops.contains { $0.lowercased() == n.lowercased() } }
            tops.append(top)
            // What was picked is followed if it's a link; links inside a folder stay links.
            guard let info = Self.info(path, followLinks: true) else { throw cantRead(path, errno) }
            try walk(path, top, info, &items, &links)
        }
        items += links
        for i in items.indices { items[i].item.index = i }
        return items
    }

    private static func walk(_ source: String, _ path: String, _ info: Info, _ items: inout [Item], _ links: inout [Item]) throws {
        // As other systems write it: "é" as one letter, not two.
        let path = path.precomposedStringWithCanonicalMapping
        if info.isFolder {
            items.append(Item(item: FileItem(index: 0, path: path, kind: "folder", modified: info.modified), source: source))
            let inside: [String]
            do { inside = try FileManager.default.contentsOfDirectory(atPath: source) } catch { throw cantRead(source, code(error)) }
            for n in inside.sorted() where n != ".DS_Store" {
                let child = source + "/" + n
                guard let info = Self.info(child, followLinks: false) else { throw cantRead(child, errno) }
                if info.isLink {
                    if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: child) {
                        links.append(Item(item: FileItem(index: 0, path: "\(path)/\(n)", kind: "link", target: target), source: child))
                    }
                } else if info.isFolder || info.isFile {
                    try walk(child, "\(path)/\(n)", info, &items, &links)
                }
                // Sockets, pipes and devices aren't files.
            }
        } else if info.isFile {
            items.append(Item(item: FileItem(index: 0, path: path, kind: "file", size: info.size, modified: info.modified,
                                             executable: info.executable ? true : nil), source: source))
        } else {
            throw FileProblem("\(name(source)) isn't a file or folder")
        }
    }

    private static func cantRead(_ path: String, _ code: Int32) -> FileProblem {
        switch code {
        case ENOENT: return FileProblem("\(name(path)) isn't there any more")
        case EACCES, EPERM: return FileProblem("bb1 isn't allowed to read \(name(path))")
        default: return FileProblem("couldn't read \(name(path)) (\(String(cString: strerror(code))))")
        }
    }

    /// Open a file to send from `offset`. It has to be the one that was scanned: carrying on halfway into one
    /// that changed since would mix the two.
    static func openSource(_ it: Item, at offset: UInt64) throws -> Int32 {
        let fd = open(it.source, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw cantRead(it.source, errno) }
        var s = stat()
        guard fstat(fd, &s) == 0 else { let e = errno; close(fd); throw cantRead(it.source, e) }
        let now = Info(s)
        guard now.size == it.item.size, now.modified == it.item.modified else {
            close(fd)
            throw FileProblem("\(name(it.source)) changed while it was being sent")
        }
        if offset > 0, lseek(fd, off_t(offset), SEEK_SET) < 0 { let e = errno; close(fd); throw cantRead(it.source, e) }
        return fd
    }

    /// Adds exactly `count` bytes from the file to `data`.
    static func read(_ fd: Int32, _ count: Int, into data: inout Data, of it: Item) throws {
        let start = data.count
        data.count += count
        var got = 0
        while got < count {
            let n = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress! + start + got, count - got) }
            if n < 0, errno == EINTR { continue }
            guard n > 0 else { throw n == 0 ? FileProblem("\(name(it.source)) changed while it was being sent") : cantRead(it.source, errno) }
            got += n
        }
    }

    // MARK: Names

    /// "a.jpg", or "a (2).jpg" when that's taken.
    static func unique(_ name: String, taken: (String) -> Bool) -> String {
        if !taken(name) { return name }
        var stem = name, ext = ""
        if let dot = name.lastIndex(of: "."), dot != name.startIndex { stem = String(name[..<dot]); ext = String(name[dot...]) }
        var n = 2
        while taken("\(stem) (\(n))\(ext)") { n += 1 }
        return "\(stem) (\(n))\(ext)"
    }

    static func freeName(_ path: String) -> String {
        let folder = (path as NSString).deletingLastPathComponent
        return folder + "/" + unique(name(path)) { info(folder + "/" + $0, followLinks: false) != nil }
    }

    /// A name from the other computer as a path that stays inside its folder.
    static func safePath(_ path: String) throws -> String {
        var out: [String] = []
        // By byte, not by letter: a "/" with an accent on it is still a "/" to the disk.
        for part in path.utf8.split(separator: UInt8(ascii: "/")) {
            let p = String(decoding: part.map { $0 == 0 ? UInt8(ascii: "_") : $0 }, as: UTF8.self)
            if p == "." { continue }
            if p == ".." { throw FileProblem("a file's name leads outside its folder") }
            out.append(p.lowercased() == incoming ? "_" + p : p)
        }
        guard !out.isEmpty else { throw FileProblem("a file has no name") }
        return out.joined(separator: "/")
    }

    // MARK: Saving

    static func makeFolders(_ path: String, for folder: String) throws {
        do { try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true) } catch { throw cantSave(folder, code(error)) }
    }

    static func code(_ error: Error) -> Int32 {
        let e = error as NSError
        if e.domain == NSPOSIXErrorDomain { return Int32(e.code) }
        if let under = e.userInfo[NSUnderlyingErrorKey] as? NSError, under.domain == NSPOSIXErrorDomain { return Int32(under.code) }
        switch e.code {
        case NSFileWriteOutOfSpaceError: return ENOSPC
        case NSFileReadNoPermissionError, NSFileWriteNoPermissionError: return EACCES
        case NSFileNoSuchFileError, NSFileReadNoSuchFileError: return ENOENT
        default: return EIO
        }
    }

    static func cantSave(_ folder: String, _ code: Int32) -> FileProblem {
        switch code {
        case ENOSPC, EDQUOT: return FileProblem("the disk is full")
        case EACCES, EPERM, EROFS: return FileProblem("bb1 isn't allowed to save in \(shortPath(folder))")
        case EFBIG: return FileProblem("that disk can't hold a file this big")
        default: return FileProblem("couldn't save it (\(String(cString: strerror(code))))")
        }
    }

    /// `path` for people: "Downloads/bb1" when it's in the home folder, else as it is.
    public static func shortPath(_ path: String) -> String {
        let home = NSHomeDirectory() + "/"
        return path.hasPrefix(home) && path.count > home.count ? String(path.dropFirst(home.count)) : path
    }

    static func freeSpace(_ folder: String) -> UInt64? {
        // Counts what macOS can clear away by itself; not every disk says.
        let url = URL(fileURLWithPath: folder)
        let important = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage ?? 0
        var s = statfs()
        let plain = statfs(folder, &s) == 0 ? UInt64(s.f_bavail) * UInt64(s.f_bsize) : 0
        let free = max(UInt64(max(0, important)), plain)
        return free == 0 ? nil : free
    }

    /// Transfers that never finished and nobody came back for. Looking in Downloads also makes macOS ask for it
    /// now, while someone's at the Mac, instead of when the first file comes in.
    public static func cleanUp(_ folder: String) {
        let parent = (folder as NSString).deletingLastPathComponent
        _ = try? FileManager.default.contentsOfDirectory(atPath: parent)
        let all = folder + "/" + incoming
        for n in (try? FileManager.default.contentsOfDirectory(atPath: all)) ?? [] {
            let dir = all + "/" + n
            guard let last = info(dir + "/at", followLinks: false) ?? info(dir, followLinks: false) else { continue }
            if Date().timeIntervalSince1970 * 1000 - Double(last.modified) > 3 * 86_400_000 { try? FileManager.default.removeItem(atPath: dir) }
        }
        rmdir(all) // only if it's empty
    }

    /// "4.2 GB"
    public static func size(_ bytes: UInt64) -> String {
        let b = Double(bytes)
        switch bytes {
        case 0..<1_000: return "\(bytes) bytes"
        case 1_000..<1_000_000: return String(format: "%.0f KB", b / 1e3)
        case 1_000_000..<100_000_000: return String(format: "%.1f MB", b / 1e6)
        case 100_000_000..<1_000_000_000: return String(format: "%.0f MB", b / 1e6)
        default: return String(format: "%.1f GB", b / 1e9)
        }
    }
}

/// A transfer arriving, on disk. Where it is (`index`, `offset`) is where it carries on.
final class Incoming {
    private let folder: String
    private let dir: String
    private var at: Int32 = -1
    private(set) var index = 0
    private(set) var offset: UInt64 = 0
    private var part: (fd: Int32, item: FileItem)?
    private var linksStarted = false
    /// Bytes of whole files already here.
    private(set) var finished: UInt64 = 0

    /// Start, or carry on with, transfer `id` into `folder`.
    init(folder: String, id: String, bytes: UInt64) throws {
        self.folder = folder
        // The ID names a folder: only what one of ours looks like.
        guard !id.isEmpty, id.utf8.count <= 64, id.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }) else {
            throw FileProblem("that isn't a bb1 transfer")
        }
        dir = "\(folder)/\(FileStore.incoming)/\(id)"
        try FileStore.makeFolders(dir + "/items", for: folder)
        let numbers = ((try? String(contentsOfFile: dir + "/at", encoding: .utf8)) ?? "").split(whereSeparator: \.isWhitespace)
        if numbers.count == 2, let i = Int(numbers[0]), let f = UInt64(numbers[1]), i >= 0 { (index, finished) = (i, f) }
        offset = FileStore.info("\(dir)/\(index).part", followLinks: false)?.size ?? 0
        if let free = FileStore.freeSpace(folder) {
            let here = finished &+ offset
            let needed = bytes > here ? bytes - here : 0
            if needed > free || free - needed < FileStore.spare {
                throw FileProblem("there isn't enough room: it needs \(FileStore.size(needed)), and \(FileStore.size(free)) is free")
            }
        }
        at = open(dir + "/at", O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        guard at >= 0 else { throw FileStore.cantSave(folder, errno) }
    }

    deinit { letGo() }

    private func letGo() {
        if at >= 0 { close(at); at = -1 }
        if let part { close(part.fd) }
        part = nil
    }

    private var partPath: String { "\(dir)/\(index).part" }

    /// The next file, folder or link. A file's contents follow through `write`.
    func begin(_ item: FileItem) throws {
        guard item.index == index, part == nil else { throw FileProblem("the files came in the wrong order") }
        let path = "\(dir)/items/\(try FileStore.safePath(item.path))"
        switch item.kind {
        case "folder":
            try noLinksYet()
            try FileStore.makeFolders(path, for: folder)
            try next(0)
        case "file":
            try noLinksYet()
            guard offset <= item.size else { throw FileProblem("it changed since the last try") }
            let fd = open(partPath, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw FileStore.cantSave(folder, errno) }
            part = (fd, item)
            guard ftruncate(fd, off_t(offset)) == 0, lseek(fd, 0, SEEK_END) >= 0 else { throw FileStore.cantSave(folder, errno) }
            try finishIfWhole()
        case "link":
            // From here on nothing is written any more, so a link can't lead a file elsewhere.
            linksStarted = true
            link(item, path)
            try next(0)
        default:
            try next(0) // something newer: leave it out
        }
    }

    private func noLinksYet() throws {
        if linksStarted { throw FileProblem("the files came in the wrong order") }
    }

    /// `data`: a chunk's bytes, after its header.
    func write(index: UInt32, offset: UInt64, _ data: Data) throws {
        guard let part, Int(index) == self.index, offset == self.offset, UInt64(data.count) <= part.item.size - offset else {
            throw FileProblem("the files came in the wrong order")
        }
        try writeAll(part.fd, data)
        self.offset += UInt64(data.count)
        try finishIfWhole()
    }

    private func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            var done = 0
            while done < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + done, raw.count - done)
                if n < 0, errno == EINTR { continue }
                guard n > 0 else { throw FileStore.cantSave(folder, n == 0 ? EIO : errno) }
                done += n
            }
        }
    }

    private func finishIfWhole() throws {
        guard let (fd, item) = part, offset >= item.size else { return }
        if let ms = item.modified, ms > 0 {
            let t = timeval(tv_sec: Int(ms / 1000), tv_usec: Int32(ms % 1000) * 1000)
            futimes(fd, [t, t])
        }
        if item.executable == true {
            var s = stat()
            if fstat(fd, &s) == 0 { fchmod(fd, (s.st_mode & 0o7777) | 0o111) }
        }
        close(fd)
        part = nil
        let wanted = "\(dir)/items/\(try FileStore.safePath(item.path))"
        try FileStore.makeFolders((wanted as NSString).deletingLastPathComponent, for: folder)
        guard rename(partPath, FileStore.freeName(wanted)) == 0 else { throw FileStore.cantSave(folder, errno) }
        try next(item.size)
    }

    private func next(_ size: UInt64) throws {
        index += 1
        offset = 0
        finished += size
        // Fixed width, so a shorter number never leaves a digit of a longer one behind.
        let line = "\(index)".padding(toLength: 20, withPad: " ", startingAt: 0) + " " + "\(finished)".padding(toLength: 20, withPad: " ", startingAt: 0) + "\n"
        lseek(at, 0, SEEK_SET)
        try writeAll(at, Data(line.utf8))
    }

    /// A link that points at something inside the same folder. Others are left out: they'd point at nothing here,
    /// or at something they shouldn't.
    private func link(_ item: FileItem, _ path: String) {
        guard let target = item.target, !target.isEmpty, !target.utf8.contains(0), target.utf8.first != UInt8(ascii: "/") else { return }
        let slash = UInt8(ascii: "/")
        // How deep the link is below the transfer's own top folder, and how far the target climbs.
        var depth = item.path.utf8.split(separator: slash).count - 2
        for part in target.utf8.split(separator: slash) {
            switch String(decoding: part, as: UTF8.self) {
            case ".": break
            case "..": depth -= 1
            default: depth += 1
            }
            if depth < 0 { return }
        }
        let items = dir + "/items"
        let parent = (path as NSString).deletingLastPathComponent
        var p = parent
        while p != items {
            // A link inside a link: its real depth isn't the one counted above.
            if FileStore.info(p, followLinks: false)?.isLink == true || p.utf8.count <= items.utf8.count { return }
            p = (p as NSString).deletingLastPathComponent
        }
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        symlink(target, path)
    }

    /// Everything's here: move it out of the hidden folder. Returns where it is: the file or folder itself, or the
    /// save folder when there are several.
    func finish() throws -> String {
        guard part == nil else { throw FileProblem("some of it is missing") }
        var saved: [String] = []
        let inside: [String]
        do { inside = try FileManager.default.contentsOfDirectory(atPath: dir + "/items") } catch { throw FileStore.cantSave(folder, FileStore.code(error)) }
        for n in inside.sorted() {
            let to = FileStore.freeName(folder + "/" + n)
            guard rename("\(dir)/items/\(n)", to) == 0 else { throw FileStore.cantSave(folder, errno) }
            saved.append(to)
        }
        discard()
        return saved.count == 1 ? saved[0] : folder
    }

    /// Throw away what arrived.
    func discard() {
        letGo()
        try? FileManager.default.removeItem(atPath: dir)
        rmdir((dir as NSString).deletingLastPathComponent) // only if it's empty
    }
}
