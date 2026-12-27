import Darwin
import Foundation
import os

/// Walk every directory, including historical ones. A resumed session changes the
/// file's mtime without necessarily changing its parent's mtime. Avoid allocating
/// URLs for old files by filtering the kernel's packed directory records first.
enum UsageDirectory {
    private enum Entry: Sendable {
        case directory(URL)
        case file(String, UInt64)
    }

    static func files(in root: TokenUsageScanner.Root, since start: Date) -> [(String, UInt64)]? {
        // More concurrent metadata reads can increase kernel CPU time without
        // reducing the scan latency. Bound both the workers and their buffers.
        let limit = max(1, min(ProcessInfo.processInfo.activeProcessorCount, 4))
        var level = [root.directory]
        var tree: [URL: [Entry]] = [:]
        while !level.isEmpty {
            let directories = level
            let workers = min(limit, directories.count)
            let next = OSAllocatedUnfairLock(initialState: 0)
            let results = OSAllocatedUnfairLock(initialState: [[Entry]?](repeating: nil, count: directories.count))
            @Sendable func readBatch() {
                let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 128 * 1024, alignment: 8)
                defer { buffer.deallocate() }
                var batch: [(Int, [Entry])] = []
                while true {
                    // Claim one directory at a time so a large project cannot
                    // hold up unrelated work assigned to the same worker.
                    let i = next.withLock { index in
                        defer { index += 1 }
                        return index
                    }
                    guard i < directories.count else { break }
                    var entries: [Entry] = []
                    guard list(directories[i], root: root, start: start, buffer: buffer, into: &entries) else { return }
                    batch.append((i, entries))
                }
                results.withLock { [batch] slots in
                    for (i, entries) in batch { slots[i] = entries }
                }
            }
            if workers == 1 {
                readBatch()
            } else {
                DispatchQueue.concurrentPerform(iterations: workers) { _ in readBatch() }
            }

            let completed = results.withLock { $0 }
            level = []
            for (i, directory) in directories.enumerated() {
                // No cursor has advanced if a worker failed. Retry the whole root via Foundation.
                guard let entries = completed[i] else { return nil }
                tree[directory] = entries
                for case let .directory(child) in entries { level.append(child) }
            }
        }

        // Duplicates are first-wins, so replay the original depth-first order.
        var stack: [Entry] = [.directory(root.directory)]
        var files: [(String, UInt64)] = []
        while let entry = stack.popLast() {
            switch entry {
            case let .file(path, size): files.append((path, size))
            case let .directory(url):
                guard let children = tree[url] else { return nil }
                stack.append(contentsOf: children.reversed())
            }
        }
        return files
    }

    private static func list(
        _ directory: URL, root: TokenUsageScanner.Root, start: Date,
        buffer: UnsafeMutableRawBufferPointer, into stack: inout [Entry]
    ) -> Bool {
        let fd = directory.withUnsafeFileSystemRepresentation { path in
            path.map { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard fd >= 0 else { return false }
        defer { close(fd) }

        var request = attrlist()
        request.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
        request.commonattr = ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_NAME | ATTR_CMN_OBJTYPE | ATTR_CMN_MODTIME)
        request.dirattr = UInt32(ATTR_DIR_MOUNTSTATUS)
        request.fileattr = UInt32(ATTR_FILE_DATALENGTH)
        while true {
            let count = getattrlistbulk(fd, &request, buffer.baseAddress!, buffer.count, 0)
            guard count > 0 else { return count == 0 }
            var offset = 0
            for _ in 0..<count {
                // getattrlistbulk(2): records start with length and returned masks.
                // Fields use 4-byte packing. With no PACK_INVAL_ATTRS flag the
                // object-specific field after the common prefix depends on type.
                guard buffer.count - offset >= 4 else { return false }
                let record = buffer.baseAddress! + offset
                let length = Int(record.loadUnaligned(as: UInt32.self))
                guard length >= 52, length <= buffer.count - offset else { return false }
                offset += length
                let returned = record.loadUnaligned(fromByteOffset: 4, as: attribute_set_t.self)
                guard returned.commonattr == request.commonattr else { return false }
                let type = record.loadUnaligned(fromByteOffset: 32, as: fsobj_type_t.self)
                let isDirectory = type == VDIR.rawValue
                if isDirectory {
                    guard returned.dirattr == request.dirattr, length >= 56,
                          record.loadUnaligned(fromByteOffset: 52, as: UInt32.self) == 0 else { return false }
                } else {
                    guard type == VREG.rawValue else { continue }
                    let mtime = record.loadUnaligned(fromByteOffset: 36, as: timespec.self)
                    guard Double(mtime.tv_sec) + Double(mtime.tv_nsec) / 1e9 >= start.timeIntervalSince1970 else { continue }
                    guard returned.fileattr == request.fileattr, length >= 60 else { return false }
                }

                let ref = record.loadUnaligned(fromByteOffset: 24, as: attrreference_t.self)
                let first = 24 + Int(ref.attr_dataoffset)
                let end = first + Int(ref.attr_length)
                guard first >= (isDirectory ? 56 : 60), end > first + 1, end <= length,
                      record.load(fromByteOffset: end - 1, as: UInt8.self) == 0 else { return false }
                let bytes = UnsafeRawBufferPointer(start: record + first, count: end - first - 1)
                guard let name = String(bytes: bytes, encoding: .utf8), !name.hasPrefix("._"),
                      !name.contains("/"), !name.contains("\0"), name != ".", name != ".." else { return false }
                let url = directory.appendingPathComponent(name, isDirectory: isDirectory)
                if isDirectory {
                    guard let package = try? url.resourceValues(forKeys: [.isPackageKey]).isPackage else { return false }
                    if !package { stack.append(.directory(url)) }
                } else if url.pathExtension == "jsonl" {
                    let path = url.path
                    if let required = root.requiredPathComponent, !path.contains(required) { continue }
                    let size = record.loadUnaligned(fromByteOffset: 52, as: off_t.self)
                    guard size >= 0 else { return false }
                    stack.append(.file(path, UInt64(size)))
                }
            }
        }
    }
}
