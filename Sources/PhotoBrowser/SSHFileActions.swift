import AppKit
import PhotoBrowserCore

/// Remote clipboard and history are scoped to the original library. Commands
/// contain the actual selected entries. A matching filename stem is irrelevant.
@MainActor
final class SSHFileActions {
    struct Clipboard {
        var selection: SSHSelection
        let cut: Bool
        let generation: Int
    }
    struct Batch {
        let verb: String
        let operations: [SSHFileChange]
        var isTrash: Bool { !operations.isEmpty && operations.allSatisfy(\.isRestore) }
    }
    struct History {
        var undo = [Batch]()
        var redo = [Batch]()
    }
    var clipboard: Clipboard?
    var histories = [UUID: History]()
    var trashWindow: SSHTrashWindow?
    weak var exportItem: NSMenuItem?
    weak var trashItem: NSMenuItem?

    func revalidate() {
        let store = SSHLibraryStore.shared
        if let selection = clipboard?.selection, !store.isCurrent(selection) { clipboard = nil }
        histories = histories.filter { _, history in
            if let command = (history.undo.last ?? history.redo.last)?.operations.first {
                return store.isCurrent(command)
            }
            return false
        }
        trashWindow?.closeIfObsolete()
    }
}

private struct SSHBatchResult {
    var outcome: FileOperations.Outcome
    var completed = [SSHChangeResult]()
    var remaining = [SSHFileChange]()
    var uncertain = false

    static func execute(_ operations: [SSHFileChange], needed: @escaping () -> Bool,
                        report: @escaping (String) -> Void) -> SSHBatchResult {
        var results = Self(outcome: .init(requested: operations.count))
        guard let first = operations.first else { return results }
        var affected = Set<URL>()
        var lastReport: TimeInterval = 0
        do {
            let client = try SSHOrganizer(in: first.root)
            for (index, change) in operations.enumerated() {
                guard needed() else {
                    results.outcome.cancelled = true
                    results.remaining += operations[index...]
                    break
                }
                let message = "\(index + 1)/\(operations.count)  \(change.title)"
                let tell: (Int64) -> Void = { count in
                    let now = ProcessInfo.processInfo.systemUptime
                    guard now - lastReport >= 0.1 else { return }
                    lastReport = now
                    report(count > 0 ? message + " · " + ByteCountFormatter.string(fromByteCount: count, countStyle: .file) : message)
                }
                tell(0)
                let targets = [change.source, change.destination].compactMap { $0 }
                for url in targets { affected.insert(url.deletingLastPathComponent()) }
                do {
                    let result = try client.apply(change, needed: needed, progress: tell)
                    results.completed.append(result)
                    if let url = change.source ?? result.destination { results.outcome.done.append(url) }
                    if let url = result.destination { affected.insert(url.deletingLastPathComponent()) }
                } catch is CancellationError {
                    results.outcome.cancelled = true
                    results.remaining += operations[index...]
                    break
                } catch {
                    let uncertain = error as? SSHOrganizeError == .uncertain
                    let failure = change.title + " · " + error.localizedDescription
                    // The status bar only displays the first failure. An
                    // unresolved commit must take priority over a name conflict.
                    if uncertain {
                        results.outcome.failed.insert(failure, at: 0)
                    } else {
                        results.outcome.failed.append(failure)
                        results.remaining.append(change)
                    }
                    if uncertain || SSHLibraryError.isConnectionFailure(error) ||
                        error as? SSHLibraryError == .readOnly || error as? SSHOrganizeError == .rootChanged {
                        results.uncertain = uncertain
                        results.remaining += operations.dropFirst(index + 1)
                        break
                    }
                    continue
                }
                for url in targets where url.hasDirectoryPath {
                    _ = DirectoryIndexCache.shared.removeSubtree(of: url)
                }
            }
        } catch {
            results.outcome.failed.append(error.localizedDescription)
            results.remaining = operations
        }
        for folder in affected { DirectoryIndexCache.shared.invalidateDirectory(folder) }
        results.outcome.affectedDirectories = affected
        return results
    }
}

extension BrowserController {
    func refreshSSHCommands() {
        sshActions.exportItem?.isHidden = !isSSHLocation
        sshActions.trashItem?.isHidden = !allowsSSHOrganization
    }

    var allowsSSHOrganization: Bool {
        guard let directory = session.directory else { return false }
        return SSHLibraryStore.shared.allowsOrganizing(directory)
    }
    var canOrganizeSSH: Bool {
        allowsSSHOrganization && !fileOperations.hasPendingWrites && !session.isLoading && !session.browsingSuspended
    }
    var sshSelectedItems: [MediaItem] {
        if singleControllerIsVisible { return session.current.map { [$0] } ?? [] }
        return session.selectedItems
    }

    var canExportSSH: Bool {
        guard isSSHLocation, !fileOperations.hasPendingWrites, !session.selection.isEmpty else { return false }
        return sshSelectedItems.allSatisfy { !$0.isDirectory && $0.url.isSSHLibrary }
    }

    var sshClipboard: SSHFileActions.Clipboard? {
        guard let value = sshActions.clipboard, value.generation == fileClipboard.changeCount,
              value.selection.libraryID == session.directory?.sshLibraryID, SSHLibraryStore.shared.isCurrent(value.selection)
        else { return nil }
        return value
    }

    func sshCopySelection(cut: Bool) {
        guard canUseFileMenu, canOrganizeSSH else { return }
        do {
            let selected = try SSHLibraryStore.shared.selection(sshSelectedItems)
            guard let generation = fileClipboard.markSSHSelection() else {
                setStatus(L("无法写入剪贴板"), .error)
                return
            }
            sshActions.clipboard = .init(selection: selected, cut: cut, generation: generation)
            setStatus(cut ? L("已剪切 %@ 项，粘贴后移动", String(selected.items.count))
                          : L("已拷贝 %@ 项，请在同一图库中粘贴", String(selected.items.count)))
        } catch { setStatus(error.localizedDescription, .error) }
    }

    func sshPaste(move: Bool, context: PasteContext?) {
        guard canUseFileMenu, canOrganizeSSH, let pending = sshClipboard,
              let folder = context?.folder?.url ?? session.directory else { return }
        do {
            let dest = try SSHLibraryStore.shared.destination(folder, selectedFolder: context?.folder)
            _ = sshTransfer(pending.selection, to: dest, move: pending.cut || move, generation: pending.generation)
        } catch { setStatus(error.localizedDescription, .error) }
    }

    func sshTransfer(_ selected: SSHSelection, to folder: SSHDestination, move: Bool, generation: Int? = nil) -> Bool {
        guard canOrganizeSSH, selected.libraryID == session.directory?.sshLibraryID else { return false }
        do {
            let changes = try SSHLibraryStore.shared.transfer(selected, to: folder, move: move)
            return runSSHChanges(changes, verb: move ? L("移动") : L("拷贝"),
                                 movingClipboard: move ? generation : nil)
        } catch {
            setStatus(error.localizedDescription, .error)
            return false
        }
    }

    func sshRename() {
        guard canUseFileMenu, canOrganizeSSH, session.selection.count == 1, let item = session.current,
              let window else { return }
        do {
            let selected = try SSHLibraryStore.shared.selection([item])
            requestName(in: window, renaming: item) { [weak self] name in
                guard let self, self.session.current == item, self.session.selection.count == 1,
                      !name.utf8.elementsEqual(item.name.utf8) else { return }
                do {
                    let change = try SSHLibraryStore.shared.rename(selected, to: name)
                    self.runSSHChanges([change], verb: L("重命名"))
                } catch { self.setStatus(error.localizedDescription, .error) }
            }
        } catch { setStatus(error.localizedDescription, .error) }
    }

    func sshCreateFolder() {
        guard canUseFileMenu, canOrganizeSSH, let directory = session.directory, let window else { return }
        do {
            let destination = try SSHLibraryStore.shared.destination(directory)
            requestName(in: window, renaming: nil) { [weak self] name in
                guard let self, self.session.directory == directory else { return }
                do {
                    let change = try SSHLibraryStore.shared.createFolder(name, in: destination)
                    self.runSSHChanges([change], verb: L("新建文件夹"))
                } catch { self.setStatus(error.localizedDescription, .error) }
            }
        } catch { setStatus(error.localizedDescription, .error) }
    }

    func sshTrashSelection() {
        guard canUseFileMenu, canOrganizeSSH, let window else { return }
        do {
            let files = sshSelectedItems
            let changes = try SSHLibraryStore.shared.trash(SSHLibraryStore.shared.selection(files))
            let verb = L("移到图库废纸篓")
            if files.contains(where: \.isDirectory) {
                let confirm = NSAlert()
                confirm.messageText = L("将选中的 %@ 项移到图库废纸篓？", String(files.count))
                confirm.informativeText = L("选中的文件夹会连同所有内容一起移入，可从图库废纸篓放回。")
                confirm.beginConfirmation(for: window, action: verb, destructive: true) { [weak self] yes in
                    guard yes, let self, self.sshSelectedItems == files else { return }
                    self.runSSHChanges(changes, verb: verb)
                }
            } else {
                runSSHChanges(changes, verb: verb)
            }
        } catch { setStatus(error.localizedDescription, .error) }
    }

    func sshHistory(_ redo: Bool) -> SSHFileActions.Batch? {
        guard let id = session.directory?.sshLibraryID, let history = sshActions.histories[id] else { return nil }
        return redo ? history.redo.last : history.undo.last
    }

    func sshReplay(redo: Bool) {
        guard let batch = sshHistory(redo) else { return }
        runSSHChanges(batch.operations, verb: batch.verb, replay: redo)
    }

    @discardableResult
    func runSSHChanges(_ changes: [SSHFileChange], verb: String, replay: Bool? = nil,
                       movingClipboard: Int? = nil) -> Bool {
        guard let first = changes.first, let id = first.root.sshLibraryID, canOrganizeSSH,
              session.directory?.sshLibraryID == id, SSHLibraryStore.shared.isCurrent(first) else { return false }
        let label = replay.map { $0 ? L("重做%@", verb) : L("撤销%@", verb) } ?? verb
        let started = fileOperations.runSSH({ [weak self] needed in
            SSHBatchResult.execute(changes, needed: needed) { text in
                DispatchQueue.main.async { self?.setStatus(label + " " + text, .busy) }
            }
        }, completion: { [weak self] result in
            guard let self else { return }
            if let generation = movingClipboard, var prior = self.sshActions.clipboard,
               prior.generation == generation {
                self.sshActions.clipboard = nil
                if !result.uncertain, let remaining = prior.selection.excluding(Set(result.outcome.done)) {
                    prior.selection = remaining
                    self.sshActions.clipboard = prior
                }
            }
            if result.uncertain {
                self.sshActions.histories.removeValue(forKey: id)
            } else if !result.completed.isEmpty, SSHLibraryStore.shared.isCurrent(first) {
                var history = self.sshActions.histories[id] ?? .init()
                let inverse = SSHFileActions.Batch(verb: verb, operations: result.completed.reversed().map(\.undo))
                if let replay {
                    let rest = SSHFileActions.Batch(verb: verb, operations: result.remaining)
                    if replay {
                        _ = history.redo.popLast()
                        if !rest.operations.isEmpty { history.redo.append(rest) }
                        history.undo.append(inverse)
                    } else {
                        _ = history.undo.popLast()
                        if !rest.operations.isEmpty { history.undo.append(rest) }
                        history.redo.append(inverse)
                    }
                } else {
                    // Manually restoring part of a trash batch retires just
                    // those records, preserving undo for the remaining items.
                    if first.isRestore {
                        let restored = Set(result.completed.compactMap { $0.change.trashEntryID })
                        history.undo = history.undo.compactMap { batch in
                            let remaining = batch.operations.filter { change in
                                change.trashEntryID.map(restored.contains) != true
                            }
                            return remaining.isEmpty ? nil : .init(verb: batch.verb, operations: remaining)
                        }
                    }
                    history.undo.append(inverse)
                    history.redo.removeAll()
                    if history.undo.count > 20 { history.undo.removeFirst() }
                }
                self.sshActions.histories[id] = history
            }
            if let folder = self.session.directory, folder.sshLibraryID == id {
                var removed = [URL]()
                for done in result.completed where done.change.removesSource {
                    guard let url = done.change.source,
                          url.deletingLastPathComponent().browsingPath == folder.browsingPath else { continue }
                    if let target = done.destination, target.deletingLastPathComponent().browsingPath == folder.browsingPath {
                        self.session.followRename(from: url, to: target)
                    } else {
                        removed.append(url)
                    }
                }
                self.applyDeletion(removed)
                if result.outcome.affectedDirectories.contains(where: { path in
                    path.browsingPath == folder.browsingPath ||
                    path.deletingLastPathComponent().browsingPath == folder.browsingPath
                }) {
                    self.session.refresh(trustingCache: false, forceRescan: true)
                }
            }
            self.setStatus(result.outcome.summary(verb: label), result.outcome.failed.isEmpty ? .notice : .error)
        })
        if started { setStatus(L("正在%@…", label), .busy) }
        return started
    }
}
