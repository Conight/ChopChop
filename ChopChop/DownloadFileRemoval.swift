import Foundation
import AppKit
import Darwin

nonisolated enum DownloadTaskTrashPath {
    static func isReportedUserContentPath(_ path: String) -> Bool {
        let trimmed = path.trimmedForEngine
        guard !trimmed.isEmpty, trimmed != "/", trimmed != "." else { return false }
        return trimmed.hasPrefix("/")
    }
}

nonisolated struct DownloadTaskTrashPlan: Equatable, Sendable {
    var primaryTargets: [URL]
    var companionTargets: [URL]
    var emptyDirectories: [URL] = []
}

nonisolated enum DownloadTaskFileTrash {
    static func plan(for task: DownloadTask, fileManager: FileManager = .default) -> DownloadTaskTrashPlan {
        let destinationURL = task.destination.trimmedForEngine.isEmpty
            ? nil
            : URL(fileURLWithPath: task.destination).standardizedFileURL
        let reportedURLs = uniqueURLs(
            task.reportedTrashableFiles
                .filter { !task.isTorrentLike || $0.isSelected || $0.completedLength > 0 }
                .map(\.diskPath)
                .filter(DownloadTaskTrashPath.isReportedUserContentPath)
                .map { URL(fileURLWithPath: $0).standardizedFileURL }
                .filter { url in
                    guard url.path != "/" else { return false }
                    guard let destinationURL else { return true }
                    return url.path != destinationURL.path
                }
        )
        var companions = companionTargets(for: reportedURLs, task: task, destinationURL: destinationURL)
        let ownedDirectory = destinationURL?.path == task.torrentDirectory && task.isTorrentLike
        if ownedDirectory, let path = task.ownedTorrentCopy, let destinationURL,
           URL(fileURLWithPath: path).standardizedFileURL.deletingLastPathComponent().path == destinationURL.path {
            companions.append(URL(fileURLWithPath: path))
        }
        var directories = Set<URL>()
        if let root = destinationURL, root.path != "/" {
            for file in reportedURLs where file.path.hasPrefix(root.path + "/") {
                var parent = file.deletingLastPathComponent()
                while parent.path.hasPrefix(root.path + "/") {
                    directories.insert(parent)
                    parent = parent.deletingLastPathComponent()
                }
            }
            if ownedDirectory { directories.insert(root) }
        }
        return DownloadTaskTrashPlan(primaryTargets: reportedURLs, companionTargets: uniqueURLs(companions),
            emptyDirectories: directories.sorted { $0.path.count > $1.path.count })
    }

    static func pathIdentity(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func protectPaths(of task: DownloadTask, candidates: Set<String>, protected: inout Set<String>) {
        let plan = plan(for: task)
        let paths = task.files.map(\.path) + [task.destination]
        let urls = plan.primaryTargets + plan.companionTargets + plan.emptyDirectories
            + paths.filter(DownloadTaskTrashPath.isReportedUserContentPath).map { URL(fileURLWithPath: $0) }
        for url in urls {
            let key = pathIdentity(url)
            if candidates.contains(key) { protected.insert(key) }
        }
    }

    static func moveTaskFilesToTrash(_ task: DownloadTask, fileManager: FileManager = .default,
                                     protected: Set<String> = []) throws {
        let plan = plan(for: task, fileManager: fileManager)
        guard !plan.primaryTargets.isEmpty else {
            if task.errorCode != "14", !task.files.isEmpty && task.files.allSatisfy({ $0.storagePath == "" }) { return }
            throw DownloadFileTrashError.noReportedFiles(taskName: task.name)
        }

        var failures: [DownloadFileTrashError] = []
        for target in plan.primaryTargets where !protected.contains(pathIdentity(target)) {
            do {
                // fileExists also returns false on access errors. Only a missing path is success.
                let attributes = try fileManager.attributesOfItem(atPath: target.path)
                guard attributes[.type] as? FileAttributeType == .typeRegular else {
                    throw CocoaError(.fileWriteInvalidFileName)
                }
                try fileManager.trashItem(at: target, resultingItemURL: nil)
            } catch {
                // Finder may remove a file between our check and the Trash operation.
                if DownloadFilePresence.isMissing(error) { continue }
                failures.append(
                    .moveToTrashFailed(path: target.path, reason: error.localizedDescription)
                )
            }
        }

        if let failure = failures.first {
            throw failure
        }
        for companion in plan.companionTargets where !protected.contains(pathIdentity(companion)) {
            guard (try? fileManager.attributesOfItem(atPath: companion.path)[.type]) as? FileAttributeType == .typeRegular else { continue }
            try? fileManager.trashItem(at: companion, resultingItemURL: nil)
        }
        for directory in plan.emptyDirectories where !protected.contains(pathIdentity(directory)) {
            _ = rmdir(directory.path) // Refuses non-empty directories, even if a file just appeared.
        }
    }

    /// When the engine cannot be contacted, do not touch any potentially open files.
    /// An already absent payload can still have its history record removed.
    static func allReportedFilesAreMissing(_ task: DownloadTask, fileManager: FileManager = .default) throws -> Bool {
        let targets = plan(for: task, fileManager: fileManager).primaryTargets
        guard !targets.isEmpty else {
            return task.errorCode != "14" && !task.files.isEmpty && task.files.allSatisfy { $0.storagePath == "" }
        }
        for target in targets {
            if try DownloadFilePresence.exists(at: target, fileManager: fileManager) { return false }
        }
        return true
    }

    private static func companionTargets(
        for primaryTargets: [URL],
        task: DownloadTask,
        destinationURL: URL?
    ) -> [URL] {
        var companions = primaryTargets.map {
            URL(fileURLWithPath: $0.path + ".aria2").standardizedFileURL
        }
        if let destinationURL,
           let infoHash = task.infoHash?.trimmedForEngine,
           !infoHash.isEmpty, infoHash.allSatisfy({ $0.isASCII && $0.isHexDigit }) {
            companions.append(
                destinationURL
                    .appendingPathComponent(infoHash + ".aria2")
                    .standardizedFileURL
            )
        }
        return uniqueURLs(companions)
    }

    private static func uniqueURLs(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        var unique: [URL] = []
        for url in urls where seen.insert(url.path).inserted {
            unique.append(url)
        }
        return unique
    }
}

nonisolated enum DownloadFileTrashError: LocalizedError, Equatable, Sendable {
    case noReportedFiles(taskName: String)
    case moveToTrashFailed(path: String, reason: String)

    var errorDescription: String? {
        switch self {
        case .noReportedFiles(let taskName):
            String(localized: "Aria2 Next did not report any file paths for \(taskName), so ChopChop cannot move files to Trash safely.")
        case .moveToTrashFailed(let path, let reason):
            String(localized: "Could not move \(path) to Trash.\n\(reason)")
        }
    }
}
