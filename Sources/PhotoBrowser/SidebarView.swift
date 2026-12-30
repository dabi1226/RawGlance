import AppKit
import PhotoBrowserCore

/// Left column: favorite folders and mounted volumes.
///
/// Rows are plain table rows (no disclosure triangles) because a photo browser only needs
/// destinations, not a full filesystem tree; directories still appear in the content list so
/// the tree remains walkable. File drops are handled by the grid and list.
final class SidebarView: AppearanceAwareView {
    static let preferredWidth: CGFloat = 200

    private struct Entry: Equatable {
        let title: String
        let url: URL?
        let symbol: String
        let isSection: Bool
        /// 挂载的磁盘：图标保持中性灰（访达也是这样），位置和文件夹才用强调色。
        var isVolume: Bool = false
    }

    private let table = NSTableView()
    private let scroll = NSScrollView()
    private var entries: [Entry] = []
    private var selectedPath: String?
    private var loadingPlaces = false
    private var placeEntries: [Entry] = []
    private var volumeScanRunning = false
    private var volumeRefreshNeeded = false
    private var volumeEntries: [Entry] = []
    private var isUpdatingTable = false
    var onSelect: ((URL) -> Void)?
    var onAddLibrary: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        fillColor = Theme.chrome
        build()
        reload()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func build() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("sidebar"))
        column.width = Self.preferredWidth - 32
        // 列的宽度跟着表格走，表格的宽度跟着可视区走。少了这两条，表格会停在创建时的宽度
        // （实测 200 点，可视只有 180 点），行右端的圆角就画到可视区外面去了。
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.autoresizingMask = [.width]
        table.headerView = nil
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(activateCurrentLibrary)
        table.rowHeight = 34
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.style = .sourceList
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    /// Test hook: whether a mounted volume with this name is listed.
    func containsEntry(named name: String) -> Bool {
        entries.contains { $0.title == name }
    }

    func selectDirectory(_ url: URL) {
        selectedPath = url.browsingPath
        updateTable()
    }

    // Keep the source highlighted below its root. A click on the already
    // selected source still navigates back to the top of that library.
    @objc private func activateCurrentLibrary() {
        let row = table.clickedRow
        guard entries.indices.contains(row), let url = entries[row].url, url.isSSHLibrary,
              selectedPath?.hasPrefix(url.browsingPath + "/") == true else { return }
        onSelect?(url)
    }

    func reloadLibraries() {
        if let selectedPath, selectedPath.hasPrefix("rawglance-ssh://"),
           SSHLibraryStore.shared.library(for: .directoryForCacheKey(selectedPath)) == nil {
            self.selectedPath = nil
        }
        displaySources()
    }

    /// Test hook: 重建过几次。挂载/卸载通知必须让它动起来，否则新插的盘不会出现。
    private(set) var reloadCountForTesting = 0
    /// Test hook: 表格宽度与可视宽度。表格比可视区宽时，行的右端圆角会被裁掉（左边圆、右边方）。
    var widthsForTesting: (table: CGFloat, visible: CGFloat) {
        (table.frame.width, scroll.contentView.bounds.width)
    }
    func reload() {
        reloadCountForTesting += 1
        if entries.isEmpty { displaySources() }
        // 个人目录可能在网络卷上，或通过符号链接指向已休眠的盘。
        // 收藏和挂载卷分别更新，任何一方阻塞时另一方及已有行都可继续使用。
        if !loadingPlaces {
            loadingPlaces = true
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let places = Self.existingPlaces()
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.loadingPlaces = false
                    self.placeEntries = places
                    self.displaySources()
                }
            }
        }
        loadVolumes()
    }

    private func displaySources() {
        let favorites = Entry(title: L("个人收藏"), url: nil, symbol: "", isSection: true)
        let locations = Entry(title: L("位置"), url: nil, symbol: "", isSection: true)
        var sources = [favorites] + placeEntries + [locations] + volumeEntries
        let store = SSHLibraryStore.shared
        if store.enabled {
            sources.append(Entry(title: L("远程图库"), url: nil, symbol: "", isSection: true))
            for library in store.libraries {
                sources.append(Entry(title: library.name, url: library.url, symbol: "server.rack", isSection: false))
            }
            sources.append(Entry(title: L("添加远程图库…"), url: nil, symbol: "plus", isSection: false))
        }
        updateTable(entries: sources)
    }

    nonisolated private static func existingPlaces() -> [Entry] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let places: [(String, URL, String)] = [
            (L("个人文件夹"), home, "house"),
            (L("图片"), home.appendingPathComponent("Pictures", isDirectory: true), "photo.on.rectangle"),
            (L("影片"), home.appendingPathComponent("Movies", isDirectory: true), "film"),
            (L("下载"), home.appendingPathComponent("Downloads", isDirectory: true), "arrow.down.circle"),
            (L("桌面"), home.appendingPathComponent("Desktop", isDirectory: true), "desktopcomputer"),
            (L("文稿"), home.appendingPathComponent("Documents", isDirectory: true), "doc")
        ]
        return places.compactMap { title, url, symbol in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return Entry(title: title, url: url, symbol: symbol, isSection: false)
        }
    }

    /// Reading a volume's name or icon can wait for a remote filesystem. Keep
    /// the existing rows usable and coalesce notifications during a slow read.
    private func loadVolumes() {
        guard !volumeScanRunning else { volumeRefreshNeeded = true; return }
        volumeScanRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeNameKey],
                options: [.skipHiddenVolumes]) ?? []
            let rows = volumes.sorted { $0.path < $1.path }.map { volume in
                let name = (try? volume.resourceValues(forKeys: [.volumeNameKey]).volumeName) ?? volume.lastPathComponent
                return Entry(title: name, url: volume, symbol: Self.symbol(for: volume),
                             isSection: false, isVolume: true)
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.volumeScanRunning = false
                if self.volumeRefreshNeeded {
                    self.volumeRefreshNeeded = false
                    self.reload()
                    return
                }
                self.volumeEntries = rows
                self.displaySources()
            }
        }
    }

    /// 用户点选发起导航。导航引起的高亮变化只更新表格。
    private func updateTable(entries newEntries: [Entry]? = nil) {
        isUpdatingTable = true
        defer { isUpdatingTable = false }
        if let newEntries, newEntries != entries {
            entries = newEntries
            table.reloadData()
        }
        let row = selectedPath.flatMap { path in
            entries.firstIndex { entry in
                guard let url = entry.url else { return false }
                return url.browsingPath == path || (url.isSSHLibrary && path.hasPrefix(url.browsingPath + "/"))
            }
        }
        let selection = row.map { IndexSet(integer: $0) } ?? []
        if selection != table.selectedRowIndexes {
            table.selectRowIndexes(selection, byExtendingSelection: false)
        }
    }

    override func layout() {
        super.layout()
        // 表格宽度跟上可视宽度。
        //
        // 光靠 `autoresizingMask` 不够：侧栏是被 split view 改宽的，实测表格会停在创建时的宽度
        // （200 点）而可视区只有 180 点，行右端的高亮圆角就画到裁剪区外面去了——看起来正是
        // "左边圆角、右边直角，拖一下侧栏宽度才正常"。这里每次布局都对一次。
        let width = scroll.contentView.bounds.width
        if width > 1, abs(table.frame.width - width) > 0.5 {
            table.setFrameSize(NSSize(width: width, height: table.frame.height))
            table.sizeLastColumnToFit()
        }
    }

    /// Test hook: 每一行的标题、是否分区、是否挂载磁盘。
    var rowSummariesForTesting: [(title: String, isSection: Bool, isVolume: Bool)] {
        entries.map { ($0.title, $0.isSection, $0.isVolume) }
    }

    /// Test hook: 某一行的图标颜色。挂载的磁盘是中性灰，位置与文件夹是强调色（和访达一致）。
    func iconTintForTesting(row: Int) -> NSColor? {
        guard entries.indices.contains(row) else { return nil }
        let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarCell
        return cell?.iconTintForTesting
    }

    /// Test hook: 某一行的行视图是否处于"强调"外观（必须恒为 false：外观不能跟窗口焦点走）。
    func rowEmphasisForTesting(row: Int) -> Bool? {
        (table.rowView(atRow: row, makeIfNecessary: false) as? StableViewRowView)?.isEmphasized
    }

    /// Test hook: 当前选中的行号，-1 表示没有选中。
    var selectedRowForTesting: Int { table.selectedRow }

    /// Test hook: 选中行（整行）在侧栏坐标里的位置。源列表的高亮是 AppKit 画的胶囊，
    /// 行本身必须整条落在可视宽度里，否则右端的圆角会被裁成直角。
    var selectedRowFrameForTesting: NSRect? {
        let row = table.selectedRow
        guard row >= 0, let rowView = table.rowView(atRow: row, makeIfNecessary: false) else { return nil }
        return convert(rowView.bounds, from: rowView)
    }

    nonisolated private static func symbol(for url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsLocalKey])
        if values?.volumeIsLocal == false { return "externaldrive.connected.to.line.below" }
        if values?.volumeIsRemovable == true { return "sdcard" }
        if values?.volumeIsInternal == true { return "internaldrive" }
        return "externaldrive"
    }
}

extension SidebarView: NSTableViewDataSource, NSTableViewDelegate {
    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        StableViewRowView()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { entries.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let entry = entries[row]
        let identifier = NSUserInterfaceItemIdentifier(entry.isSection ? "section" : "row")
        let cell = tableView.makeView(withIdentifier: identifier, owner: self) as? SidebarCell
            ?? SidebarCell(identifier: identifier, isSection: entry.isSection)
        cell.configure(entry.title, symbol: entry.symbol, isSection: entry.isSection, isVolume: entry.isVolume)
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        let entry = entries[row]
        if !entry.isSection, entry.url == nil {
            onAddLibrary?()
            return false
        }
        return !entry.isSection
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isUpdatingTable else { return }
        let row = table.selectedRow
        guard entries.indices.contains(row), let url = entries[row].url else { return }
        onSelect?(url)
    }

}

private final class SidebarCell: NSTableCellView {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var tint: NSColor = Theme.accent
    private var isSectionCell = false

    init(identifier: NSUserInterfaceItemIdentifier, isSection: Bool) {
        super.init(frame: .zero)
        self.identifier = identifier
        isSectionCell = isSection
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.contentTintColor = Theme.accent
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = isSection ? .systemFont(ofSize: 10.5, weight: .semibold) : .systemFont(ofSize: 13)
        label.textColor = isSection ? NSColor.tertiaryLabelColor : Theme.primaryText
        label.lineBreakMode = .byTruncatingMiddle
        addSubview(icon)
        addSubview(label)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 行内文字和图标要跟着选中状态走：强调色胶囊上必须是白字白图标（访达就是这样），
    /// 否则强调色的图标压在强调色底上等于消失了。
    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { applyColors() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
    }

    func configure(_ title: String, symbol: String, isSection: Bool, isVolume: Bool) {
        label.stringValue = isSection ? title.uppercased() : title
        icon.isHidden = isSection
        icon.image = isSection ? nil : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        // 挂载的磁盘保持中性灰，位置和文件夹用强调色——和访达的边栏同一套规矩。
        tint = isVolume ? Theme.secondaryText : Theme.accent
        applyColors()
    }

    private func applyColors() {
        let onAccent = backgroundStyle == .emphasized
        icon.contentTintColor = onAccent ? .white : tint
        label.textColor = onAccent ? .white : (isSectionCell ? NSColor.tertiaryLabelColor : Theme.primaryText)
    }

    var iconTintForTesting: NSColor? { icon.contentTintColor }
}
