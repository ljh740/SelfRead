import Foundation

/// 简单的 JSON 文件存储。
/// - `caches`：Caches 目录，系统空间不足时可能被清理（普通缓存）。
/// - `persistent`：Application Support 目录，不会被系统清理，且不进入 iCloud 备份（书架书籍的离线内容）。
final class DiskCache: @unchecked Sendable {
    enum Location {
        case caches, persistent
    }

    let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(name: String = "TwkanCache", location: Location = .caches) {
        let base = FileManager.default.urls(
            for: location == .caches ? .cachesDirectory : .applicationSupportDirectory, in: .userDomainMask)[0]
        var directory = base.appending(path: name, directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if location == .persistent {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        self.directory = directory
    }

    private func file(_ key: String) -> URL {
        // 个别网站的章号可能含斜杠
        directory.appending(path: key.replacingOccurrences(of: "/", with: "%2F") + ".json")
    }

    func contains(_ key: String) -> Bool {
        FileManager.default.fileExists(atPath: file(key).path)
    }

    /// 某本书的全部文件名（详情、目录、章节）
    private func bookFiles(_ bookId: String) throws -> [String] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names.filter {
            $0 == "book-\(bookId).json" || $0 == "catalog-\(bookId).json" || $0.hasPrefix("chapter-\(bookId)-")
        }
    }

    /// 把某本书的全部内容移动到另一个存储（已存在的同名文件以本存储为准覆盖）
    @discardableResult
    func moveBook(_ bookId: String, to other: DiskCache) -> Bool {
        let fm = FileManager.default
        do {
            for name in try bookFiles(bookId) {
                let source = directory.appending(path: name)
                let target = other.directory.appending(path: name)
                if fm.fileExists(atPath: target.path) {
                    _ = try fm.replaceItemAt(target, withItemAt: source)
                } else {
                    try fm.moveItem(at: source, to: target)
                }
            }
            return true
        } catch {
            NSLog("[Cache] 迁移失败：%@", error.localizedDescription)
            return false
        }
    }

    func write<T: Encodable>(_ value: T, as key: String) throws {
        try encoder.encode(value).write(to: file(key), options: .atomic)
    }

    func save<T: Encodable>(_ value: T, as key: String) {
        do { try write(value, as: key) }
        catch { NSLog("[Cache] 写入失败：%@", error.localizedDescription) }
    }

    func load<T: Decodable>(_ type: T.Type, from key: String) -> T? {
        guard let data = try? Data(contentsOf: file(key)) else { return nil }
        return try? decoder.decode(type, from: data)
    }

    @concurrent
    func sizeInBytes() async -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        var total = 0
        for file in files {
            if Task.isCancelled { break }
            total += (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        return total
    }

    func clear() {
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}
