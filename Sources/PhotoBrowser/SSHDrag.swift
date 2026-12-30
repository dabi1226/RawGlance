import AppKit
import UniformTypeIdentifiers
import PhotoBrowserCore

/// Finder chooses the destination filename at drop time. The pasteboard owns
/// this delegate via userInfo, and never gets a synthetic file URL or SSH login.
final class SSHExportPromise: NSObject, NSFilePromiseProviderDelegate {
    private static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "RawGlance.export"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let item: MediaItem
    private let operations: FileOperations

    private init(item: MediaItem, operations: FileOperations) {
        self.item = item
        self.operations = operations
    }

    @MainActor static func provider(_ item: MediaItem, operations: FileOperations) -> NSFilePromiseProvider? {
        guard !item.isDirectory, item.url.sshRelativePath?.isEmpty == false,
              SSHLibraryStore.shared.library(for: item.url) != nil else { return nil }
        let type = UTType(filenameExtension: item.url.pathExtension, conformingTo: .data) ?? .data
        let writer = SSHExportPromise(item: item, operations: operations)
        let promise = NSFilePromiseProvider(fileType: type.identifier, delegate: writer)
        promise.userInfo = writer
        return promise
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        item.name
    }

    func operationQueue(for filePromiseProvider: NSFilePromiseProvider) -> OperationQueue { Self.queue }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL,
                             completionHandler: @escaping (Error?) -> Void) {
        do {
            try operations.fulfillPromise {
                try SSHLibraryStore.shared.export(item, to: url)
            }
            completionHandler(nil)
        } catch {
            completionHandler(error)
        }
    }
}

extension MediaDrag {
    private static let sshFolder = NSPasteboard.PasteboardType("io.github.dabi1226.RawGlance.ssh-drag")
    @MainActor static var dropTypes: [NSPasteboard.PasteboardType] {
        pasteboardTypes + [sshFolder] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }
    }

    @MainActor static func writer(_ item: MediaItem, internalOnly: Bool, browser: BrowserController?) -> NSPasteboardWriting? {
        if item.url.isFileURL { return pasteboardItem(for: item.url) }
        guard let browser, item.url.sshLibraryID != nil, item.url.sshLibraryID == browser.session.directory?.sshLibraryID
        else { return nil }
        if internalOnly || item.isDirectory {
            guard browser.canOrganizeSSH else { return nil }
            let marker = NSPasteboardItem()
            marker.setString(UUID().uuidString, forType: sshFolder)
            return marker
        }
        return SSHExportPromise.provider(item, operations: browser.fileOperations)
    }
}

extension BrowserController {
    @objc func exportSSHOriginals() {
        guard canUseFileMenu, canExportSSH, let window else { return }
        let items = sshSelectedItems
        let panel = NSOpenPanel()
        panel.title = L("导出原件到 Mac…")
        panel.prompt = L("导出")
        panel.message = L("将 %@ 个原件拷贝到本机或直连硬盘。同名文件自动加序号。", String(items.count))
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let target = panel.url, self.sshSelectedItems == items else { return }
            self.exportSSH(items, to: target)
        }
    }

    func exportSSH(_ items: [MediaItem], to target: URL) {
        guard !items.isEmpty, target.isFileURL, items.allSatisfy({ !$0.isDirectory && $0.url.isSSHLibrary }) else { return }
        let verb = L("导出")
        let started = fileOperations.runSSH({ [weak self] needed -> FileOperations.Outcome in
            var result = FileOperations.Outcome(requested: items.count)
            let store = SSHLibraryStore.shared
            var lastReport: TimeInterval = 0
            for (index, item) in items.enumerated() {
                guard needed() else { result.cancelled = true; break }
                do {
                    let url = target.appendingPathComponent(item.name, isDirectory: false)
                    try store.export(item, to: url, chooseUniqueName: true, needed: needed) { bytes in
                        let now = ProcessInfo.processInfo.systemUptime
                        guard now - lastReport > 0.1 else { return }
                        lastReport = now
                        let text = "\(verb) \(index + 1)/\(items.count)  \(item.name) · " +
                            ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                        DispatchQueue.main.async { self?.setStatus(text, .busy) }
                    }
                    result.done.append(item.url)
                } catch is CancellationError {
                    result.cancelled = true
                    break
                } catch {
                    result.failed.append(item.name + " · " + error.localizedDescription)
                    if SSHLibraryError.isConnectionFailure(error) || error as? SSHOrganizeError == .localOnly { break }
                }
            }
            return result
        }, completion: { [weak self] result in
            self?.setStatus(result.summary(verb: verb), result.failed.isEmpty ? .notice : .error)
        })
        if started { setStatus(L("正在%@…", verb), .busy) }
    }
}
