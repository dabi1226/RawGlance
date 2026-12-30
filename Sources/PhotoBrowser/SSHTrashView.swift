import AppKit
import SwiftUI
import PhotoBrowserCore

extension BrowserController {
    @objc func showSSHTrash() {
        guard canUseFileMenu, canOrganizeSSH, let folder = session.directory,
              let value = SSHLibraryStore.shared.library(for: folder), let window else { return }
        let sheet = SSHTrashWindow(library: value, browser: self)
        sshActions.trashWindow = sheet
        sheet.show(in: window)
    }
}

@MainActor
final class SSHTrashWindow: ObservableObject {
    let library: SSHLibrary
    private weak var browser: BrowserController?
    private weak var panel: NSWindow?
    private var task: BlockOperation?
    @Published private(set) var listing: SSHTrashListing?
    @Published private(set) var error: String?
    @Published var selected = Set<String>()

    init(library: SSHLibrary, browser: BrowserController) {
        self.library = library
        self.browser = browser
    }

    func show(in parent: NSWindow) {
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 440),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.contentView = NSHostingView(rootView: SSHTrashView(model: self))
        sheet.title = L("图库废纸篓")
        panel = sheet
        parent.beginSheet(sheet) { [weak self, weak browser] _ in
            guard let self else { return }
            self.task?.cancel()
            if browser?.sshActions.trashWindow === self { browser?.sshActions.trashWindow = nil }
        }
        load()
    }

    func closeIfObsolete() {
        if SSHLibraryStore.shared.library(for: library.url) != library { close() }
    }

    func close() {
        task?.cancel()
        task = nil
        if let panel { panel.sheetParent?.endSheet(panel) }
    }

    func load() {
        task?.cancel()
        selected.removeAll()
        error = nil
        listing = nil
        let work = BlockOperation()
        task = work
        work.addExecutionBlock { [weak self, weak work, library] in
            guard let work, !work.isCancelled else { return }
            let result = Result {
                try SSHOrganizer(in: library.url).contentsOfTrash { !work.isCancelled }
            }
            DispatchQueue.main.async {
                guard let self, self.task === work, !work.isCancelled else { return }
                self.task = nil
                switch result {
                case .success(let records): self.listing = records
                case .failure(let error): self.error = error.localizedDescription
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).async { work.start() }
    }

    func restore() {
        guard let browser, let listing, SSHLibraryStore.shared.isCurrent(listing),
              browser.session.directory?.sshLibraryID == library.id else { close(); return }
        let changes = listing.restore(ids: selected)
        guard !changes.isEmpty, changes.count == selected.count else { return }
        if browser.runSSHChanges(changes, verb: L("放回")) { close() }
    }
}

private struct SSHTrashView: View {
    @ObservedObject var model: SSHTrashWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("图库废纸篓"), systemImage: "trash").font(.headline)
                Text(verbatim: model.library.name).lineLimit(1).foregroundStyle(.secondary)
                Spacer()
                Button { model.load() } label: { Image(systemName: "arrow.clockwise") }
                    .help(L("重新读取文件夹"))
            }
            Text(L("项目保留在 NAS 上。放回原处时不会覆盖同名文件。"))
                .font(.callout).foregroundStyle(.secondary)
            Group {
                if let listing = model.listing {
                    if listing.entries.isEmpty {
                        Label(L("图库废纸篓为空"), systemImage: "trash")
                            .font(.title3).foregroundStyle(.secondary)
                    } else {
                        List(listing.entries, selection: $model.selected) { item in
                            HStack(spacing: 10) {
                                Image(systemName: item.isDirectory ? "folder" : "doc").frame(width: 20)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(verbatim: (item.path as NSString).lastPathComponent).lineLimit(1)
                                    Text(verbatim: "/" + item.path).lineLimit(1).truncationMode(.middle)
                                        .font(.callout).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 12)
                                VStack(alignment: .trailing, spacing: 3) {
                                    Text(Date(timeIntervalSince1970: Double(item.time)), format: .dateTime.year().month().day().hour().minute())
                                    Text(item.isDirectory ? L("文件夹") : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                        .font(.callout).foregroundStyle(.secondary)
                                }.fixedSize()
                            }
                            .padding(.vertical, 4)
                            .tag(item.id)
                            .help(item.path)
                        }
                        .listStyle(.inset)
                    }
                } else if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let skipped = model.listing?.skipped, skipped > 0 {
                Text(L("有 %@ 条记录无法核实，已保留在 NAS 上。", String(skipped)))
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                if let count = model.listing?.entries.count {
                    Text(L("已选 %@ / %@ 项", String(model.selected.count), String(count)))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("取消")) { model.close() }.keyboardShortcut(.cancelAction)
                Button(L("放回原处")) { model.restore() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.selected.isEmpty)
                    .accessibilityIdentifier("ssh.restore")
            }
        }
        .padding(20)
        .frame(width: 620, height: 440)
    }
}
