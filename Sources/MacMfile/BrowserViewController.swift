import AppKit
import Quartz
import UniformTypeIdentifiers
import MfileCore

/// Một tab duyệt thư mục: nút điều hướng, thanh địa chỉ, ô tìm kiếm, thanh lệnh, ngăn điều hướng,
/// vùng nội dung chế độ Chi tiết và thanh trạng thái (9 vùng ở Mục 4).
final class BrowserViewController: NSViewController, NSSplitViewDelegate, NSTableViewDataSource, NSTableViewDelegate,
    NSTextFieldDelegate, NSSearchFieldDelegate, NSMenuDelegate, QLPreviewPanelDataSource,
    NSCollectionViewDataSource, NSCollectionViewDelegate {

    private(set) var history: NavigationHistory
    var currentPath: String { history.current }
    var onLocationChange: ((String, String) -> Void)?

    private var allItems: [FileItem] = []
    private var items: [FileItem] = []
    private var sortKey: SortKey = .name
    private var ascending = true
    private var showHidden = UserDefaults.standard.bool(forKey: "MacMfile.showHidden")
    private static var cutPaths: [String] = []

    let table = FileTableView()
    let collection = FileCollectionView()
    private let flow = NSCollectionViewFlowLayout()
    private var tableScroll: NSScrollView!
    private var collectionScroll: NSScrollView!
    private(set) var viewMode: ViewMode = .details
    private var compact = UserDefaults.standard.bool(forKey: "MacMfile.compact")
    private var detailsToggle: FlatButton!, iconsToggle: FlatButton!, themeButton: FlatButton!
    private let sidebar = SidebarController()
    private let sidePane = SidePaneController()
    private let specialPage = SpecialPageController()
    var isSpecialPage: Bool { SpecialLocation.isSpecial(currentPath) }
    private var body: NSSplitView!
    private var paneButton: FlatButton!
    private let address = AddressField()
    private let breadcrumb = BreadcrumbBar()
    private let search = NSSearchField()
    private let status = label("")
    private let message = label("", color: Theme.accent)
    private let langButton = FlatButton(title: "VI", symbol: nil, target: nil, action: nil)
    private var backB: FlatButton!, fwdB: FlatButton!, upB: FlatButton!, refreshB: FlatButton!
    private var commandButtons: [(FlatButton, String)] = []
    private weak var commandBar: CollapsingBar?
    private var messageTimer: Timer?
    /// Tự làm mới danh sách khi thư mục đang xem thay đổi (tệp mới, đổi tên, xóa).
    private let folderWatcher = FolderWatcher()
    /// Trạng thái đồng bộ đã đọc của các mục đang xem (đường dẫn → trạng thái), đọc lại định kỳ ở luồng nền.
    private var cloudInfo: [String: CloudStatus.Info] = [:]
    private var cloudTimer: Timer?
    private var cloudTick = 0
    /// Sau khi bấm tải về/giải phóng: kiểm tra mỗi giây cho tới mốc này.
    private var cloudFastUntil = Date.distantPast
    private var cloudScanning = false
    private let cloudQueue = DispatchQueue(label: "MacMfile.cloudStatus", qos: .utility)

    init(startPath: String) {
        history = NavigationHistory(start: startPath)
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    deinit {
        cloudTimer?.invalidate()
        folderWatcher.stop()
    }

    // MARK: Dựng giao diện

    override func loadView() {
        let root = ColorView(Theme.background)
        root.frame = NSRect(x: 0, y: 0, width: 1280, height: 720)

        let nav = buildNavBar()
        let cmd = buildCommandBar()
        let body = NSSplitView()
        body.isVertical = true
        body.dividerStyle = .thin
        body.translatesAutoresizingMaskIntoConstraints = false
        body.addArrangedSubview(sidebar.scroll)
        body.addArrangedSubview(buildTable())
        body.addArrangedSubview(sidePane.view)
        self.body = body
        body.delegate = self
        sidebar.scroll.widthAnchor.constraint(greaterThanOrEqualToConstant: 120).isActive = true
        let statusBar = buildStatusBar()

        for v in [nav, cmd, body, statusBar] { root.addSubview(v) }
        NSLayoutConstraint.activate([
            nav.topAnchor.constraint(equalTo: root.topAnchor),
            nav.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            nav.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            nav.heightAnchor.constraint(equalToConstant: 44),
            cmd.topAnchor.constraint(equalTo: nav.bottomAnchor),
            cmd.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            cmd.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            cmd.heightAnchor.constraint(equalToConstant: 46),
            body.topAnchor.constraint(equalTo: cmd.bottomAnchor),
            body.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            body.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            body.bottomAnchor.constraint(equalTo: statusBar.topAnchor),
            statusBar.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            statusBar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            statusBar.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            statusBar.heightAnchor.constraint(equalToConstant: 24),
        ])
        view = root
        // Ngăn điều hướng giữ nguyên bề rộng, vùng nội dung nhận phần dư khi cửa sổ to ra (như Windows 11).
        body.setHoldingPriority(NSLayoutConstraint.Priority(260), forSubviewAt: 0)
        body.setHoldingPriority(NSLayoutConstraint.Priority(200), forSubviewAt: 1)
        body.setHoldingPriority(NSLayoutConstraint.Priority(270), forSubviewAt: 2)
        sidebar.scroll.widthAnchor.constraint(lessThanOrEqualToConstant: 720).isActive = true

        setupHelp()
        sidebar.onSelect = { [weak self] p in self?.navigate(to: p) }
        folderWatcher.onChange = { [weak self] in self?.folderDidChange() }
        // Quay lại ứng dụng hoặc cửa sổ: kiểm tra lại thư mục, phòng khi có thay đổi lúc không theo dõi được.
        NotificationCenter.default.addObserver(self, selector: #selector(recheckFolder), name: NSApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(recheckFolder), name: NSWindow.didBecomeKeyNotification, object: nil)
        sidebar.onOpenNewWindow = { p in (NSApp.delegate as? AppDelegate)?.openWindow(at: p) }
        sidebar.onOpenNewTab = { [weak self] p in (self?.view.window?.windowController as? MainWindowController)?.addTab(path: p) }
        NotificationCenter.default.addObserver(self, selector: #selector(languageChanged), name: L10n.didChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: Settings.didChange, object: nil)
        reloadTexts()
        setViewMode(viewPrefs.mode(for: currentPath), remember: false)
        // Ngăn Chi tiết luôn ẩn khi mở ứng dụng; bấm "Chi tiết" mới hiện (Dũng, 11/11/2026).
        load()
    }

    private func buildNavBar() -> NSView {
        let bar = ColorView(Theme.chrome)
        backB = FlatButton(title: "", symbol: "arrow.left", target: self, action: #selector(goBack(_:)))
        fwdB = FlatButton(title: "", symbol: "arrow.right", target: self, action: #selector(goForward(_:)))
        upB = FlatButton(title: "", symbol: "arrow.up", target: self, action: #selector(goUp(_:)))
        refreshB = FlatButton(title: "", symbol: "arrow.clockwise", target: self, action: #selector(refresh(_:)))
        for b in [backB!, fwdB!, upB!, refreshB!] { b.widthAnchor.constraint(equalToConstant: 32).isActive = true }

        address.font = Theme.font(12)
        address.bezelStyle = .roundedBezel
        address.focusRingType = .exterior
        address.delegate = self
        address.target = self
        address.action = #selector(addressEntered(_:))
        address.cell?.sendsActionOnEndEditing = false
        address.lineBreakMode = .byTruncatingHead
        address.translatesAutoresizingMaskIntoConstraints = false
        let addrMenu = NSMenu()
        addrMenu.addItem(NSMenuItem(title: "", action: #selector(copyAddress(_:)), keyEquivalent: ""))
        addrMenu.addItem(NSMenuItem(title: "", action: #selector(editAddress(_:)), keyEquivalent: ""))
        addrMenu.addItem(NSMenuItem(title: "", action: #selector(pasteAndGo(_:)), keyEquivalent: ""))
        addrMenu.items.forEach { $0.target = self }
        address.menu = addrMenu

        search.font = Theme.font(12)
        search.delegate = self
        search.sendsSearchStringImmediately = true
        search.translatesAutoresizingMaskIntoConstraints = false
        search.widthAnchor.constraint(equalToConstant: 260).isActive = true

        let stack = NSStackView(views: [backB, fwdB, upB, refreshB, address, search])
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.pin(stack, insets: .init(top: 7, left: 10, bottom: 7, right: 10))
        address.setContentHuggingPriority(.defaultLow, for: .horizontal)
        // Kích thước cửa sổ chỉ đổi khi người dùng kéo: nội dung dài (đường dẫn sâu) không được đẩy cửa sổ giãn ra.
        // Ô địa chỉ co lại trước tiên; nút Quay lại/Tiến/Lên/Làm mới và ô tìm kiếm luôn hiện đủ.
        address.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
        for v in [backB!, fwdB!, upB!, refreshB!, search] { v.setContentCompressionResistancePriority(.required, for: .horizontal) }
        bar.addSubview(breadcrumb)
        NSLayoutConstraint.activate([
            breadcrumb.leadingAnchor.constraint(equalTo: address.leadingAnchor, constant: 2),
            breadcrumb.trailingAnchor.constraint(equalTo: address.trailingAnchor, constant: -2),
            breadcrumb.topAnchor.constraint(equalTo: address.topAnchor, constant: 2),
            breadcrumb.bottomAnchor.constraint(equalTo: address.bottomAnchor, constant: -2),
        ])
        breadcrumb.onNavigate = { [weak self] p in self?.navigate(to: p) }
        breadcrumb.onEdit = { [weak self] in self?.focusAddress(nil) }
        return bar
    }

    private func buildCommandBar() -> NSView {
        let bar = CollapsingBar(Theme.chrome)
        bar.bottomBorder = true
        func b(_ key: String, _ symbol: String, _ sel: Selector) -> FlatButton {
            let x = FlatButton(title: L10n.t(key), symbol: symbol, target: self, action: sel)
            commandButtons.append((x, key))
            return x
        }
        func sep() -> NSView {
            let v = ColorView(Theme.border)
            v.widthAnchor.constraint(equalToConstant: 1).isActive = true
            v.heightAnchor.constraint(equalToConstant: 24).isActive = true
            return v
        }
        let newB = b("new", "plus.circle.fill", #selector(showNewMenu(_:)))
        newB.contentTintColor = Theme.accent
        let views: [NSView] = [
            newB, sep(),
            b("cut", "scissors", #selector(cut(_:))),
            b("copy", "doc.on.doc", #selector(copy(_:))),
            b("paste", "doc.on.clipboard", #selector(paste(_:))),
            b("rename", "character.cursor.ibeam", #selector(renameSelected(_:))),
            b("share", "square.and.arrow.up", #selector(shareSelected(_:))),
            b("delete", "trash", #selector(trashSelected(_:))),
            sep(),
            b("sort", "arrow.up.arrow.down", #selector(showSortMenu(_:))),
            b("view", "list.bullet", #selector(showViewMenu(_:))),
            b("seeMore", "ellipsis", #selector(showMoreMenu(_:))),
        ]
        let stack = NSStackView(views: views)
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        // Cửa sổ hẹp: các nút cuối thanh lệnh được gom vào "Xem thêm (…)", không đẩy cửa sổ giãn ra.
        stack.setClippingResistancePriority(NSLayoutConstraint.Priority(200), for: .horizontal)
        bar.addSubview(stack)
        // Nút "Chi tiết" ở góc phải thanh lệnh như Windows 11: bật/tắt ngăn chi tiết.
        paneButton = b("details", "sidebar.right", #selector(toggleDetailsPane(_:)))
        bar.addSubview(paneButton)
        bar.collapsible = Array(views.dropLast())
        bar.moreButton = views.last
        bar.trailingFixed = paneButton
        commandBar = bar
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 10),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: paneButton.leadingAnchor, constant: -10),
            paneButton.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -10),
            paneButton.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    private func buildTable() -> NSView {
        let columns: [(String, String, CGFloat)] = [("name", "colName", 380), ("status", "colStatus", 70), ("folder", "colFolder", 220), ("modified", "colModified", 150), ("type", "colType", 140), ("size", "colSize", 90)]
        for (id, _, w) in columns {
            let c = NSTableColumn(identifier: .init(id))
            c.width = w
            c.minWidth = 60
            c.sortDescriptorPrototype = ["folder", "status"].contains(id) ? nil : NSSortDescriptor(key: id, ascending: true)
            c.isHidden = id == "folder" || id == "status"
            table.addTableColumn(c)
        }
        // Cột giữ đúng bề rộng người dùng kéo, không chia lại cho các cột khác; tổng rộng hơn khung thì cuộn ngang
        // (như File Explorer). Kiểu mặc định co các cột khác để vừa khung nên ở cửa sổ hẹp cột Tên không kéo rộng ra được.
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.autosaveName = "MacMfile.detailsColumns"
        table.autosaveTableColumns = true
        table.rowHeight = Theme.rowHeight
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = false
        table.gridStyleMask = []
        table.style = .plain
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(openSelected(_:))
        table.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        table.registerForDraggedTypes([.fileURL])
        let menu = NSMenu()
        menu.delegate = self
        table.menu = menu
        table.onOpen = { [weak self] in self?.openSelected(nil) }
        table.onTrash = { [weak self] in self?.trashSelected(nil) }
        table.onDeleteForever = { [weak self] in self?.deleteForever(nil) }
        table.onRename = { [weak self] in self?.renameSelected(nil) }
        table.onSlowClickRename = { [weak self] i in self?.beginInlineRename(at: i) }
        table.onQuickLook = { [weak self] in self?.quickLook(nil) }
        table.onProperties = { [weak self] in self?.showInfo(nil) }
        table.onBack = { [weak self] in self?.goBack(nil) }

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        tableScroll = scroll

        flow.minimumInteritemSpacing = 2
        flow.minimumLineSpacing = 2
        flow.sectionInset = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        collection.collectionViewLayout = flow
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.backgroundColors = [Theme.background]
        collection.register(FileCellItem.self, forItemWithIdentifier: FileCellItem.id)
        collection.dataSource = self
        collection.delegate = self
        collection.setDraggingSourceOperationMask([.copy, .move], forLocal: false)
        collection.registerForDraggedTypes([.fileURL])
        let cmenu = NSMenu()
        cmenu.delegate = self
        collection.menu = cmenu
        collection.onOpen = { [weak self] in self?.openSelected(nil) }
        collection.onTrash = { [weak self] in self?.trashSelected(nil) }
        collection.onDeleteForever = { [weak self] in self?.deleteForever(nil) }
        collection.onRename = { [weak self] in self?.renameSelected(nil) }
        collection.onSlowClickRename = { [weak self] i in self?.beginInlineRename(at: i) }
        collection.onQuickLook = { [weak self] in self?.quickLook(nil) }
        collection.onProperties = { [weak self] in self?.showInfo(nil) }
        collection.onBack = { [weak self] in self?.goBack(nil) }
        let cs = NSScrollView()
        cs.documentView = collection
        cs.hasVerticalScroller = true
        cs.hasHorizontalScroller = true
        cs.autohidesScrollers = true
        cs.translatesAutoresizingMaskIntoConstraints = false
        cs.isHidden = true
        cs.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(contentResized), name: NSView.frameDidChangeNotification, object: cs)
        collectionScroll = cs

        let container = ColorView(Theme.background)
        container.pin(scroll, insets: .init())
        container.pin(cs, insets: .init())
        container.pin(specialPage.scroll, insets: .init())
        specialPage.onOpen = { [weak self] p in self?.openPath(p) }
        specialPage.onReveal = { [weak self] p in self?.navigate(to: p) }
        specialPage.onOpenNewTab = { [weak self] p in (self?.view.window?.windowController as? MainWindowController)?.addTab(path: p) }
        specialPage.onOpenNewWindow = { p in (NSApp.delegate as? AppDelegate)?.openWindow(at: p) }
        specialPage.onSelectionChange = { [weak self] _ in self?.selectionChanged() }
        return container
    }

    /// Số điểm màn hình ứng với một milimét thật (tính từ kích thước vật lý của màn hình).
    static func pointsPerMM(on screen: NSScreen?) -> CGFloat {
        let fallback: CGFloat = 4.8
        guard let screen = screen ?? NSScreen.main,
              let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return fallback }
        let mm = CGDisplayScreenSize(CGDirectDisplayID(num.uint32Value)).width
        guard mm > 50 else { return fallback }
        return screen.frame.width / mm
    }

    /// Ngăn điều hướng: mặc định khoảng 4,8 cm thật (Dũng, 11/11/2026: bằng 60% mức 8 cm của bản trước),
    /// mỗi lần mở đều trở về mức này; người dùng kéo rộng hoặc hẹp khi cần.
    static func defaultSidebarWidth(on screen: NSScreen?) -> CGFloat {
        min(max((48 * pointsPerMM(on: screen)).rounded(), 180), 400)
    }

    /// Ngăn chi tiết / xem trước bên phải: mặc định khoảng 4 cm, kéo hẹp được tới khoảng 2 cm.
    static func defaultPaneWidth(on screen: NSScreen?) -> CGFloat {
        min(max((40 * pointsPerMM(on: screen)).rounded(), 150), 320)
    }
    static func minPaneWidth(on screen: NSScreen?) -> CGFloat {
        min(max((20 * pointsPerMM(on: screen)).rounded(), 72), 160)
    }

    /// Bề rộng tối thiểu của ngăn Chi tiết, chỉ bật khi ngăn đang hiện (ngăn ẩn thì thu hẳn về 0, không để lại khoảng trống).
    /// Dùng ràng buộc thay cho hàm giới hạn vị trí vạch chia của delegate, vì hàm đó làm NSSplitView bỏ qua mức giữ bề rộng.
    private lazy var paneMinWidth: NSLayoutConstraint = sidePane.view.widthAnchor.constraint(greaterThanOrEqualToConstant: 72)

    /// Đặt bề rộng ngăn điều hướng khi khung đã có kích thước thật; đặt trong loadView thì bị bỏ qua vì lúc đó bề rộng còn 0.
    private var didPlaceDividers = false
    override func viewDidLayout() {
        super.viewDidLayout()
        guard !didPlaceDividers, body.bounds.width > 500 else { return }
        didPlaceDividers = true
        body.setPosition(Self.defaultSidebarWidth(on: view.window?.screen), ofDividerAt: 0)
        let w = body.bounds.width
        body.setPosition(sidePane.kind == .none ? w : max(400, w - Self.defaultPaneWidth(on: view.window?.screen)), ofDividerAt: 1)
    }

    // MARK: Ngăn chi tiết / xem trước (FR-07)

    var paneKind: SidePaneKind { sidePane.kind }

    func showPane(_ k: SidePaneKind) {
        let newKind = sidePane.kind == k ? SidePaneKind.none : k
        let wasOpen = sidePane.kind != .none
        if newKind == .none { paneMinWidth.isActive = false }
        sidePane.show(newKind)
        paneButton.isActive = newKind == .details
        sidePane.update(selection: selectedItems, folder: currentPath)
        body.layoutSubtreeIfNeeded()
        let w = body.bounds.width
        if newKind == .none {
            body.setPosition(w, ofDividerAt: 1)
        } else {
            // Mỗi lần bấm hiện ngăn: khoảng 4 cm. Đổi qua lại Chi tiết / Xem trước thì giữ bề rộng người dùng đã kéo.
            if !wasOpen {
                let sidebarRight = body.subviews.first?.frame.maxX ?? 0
                body.setPosition(max(sidebarRight + 200, w - Self.defaultPaneWidth(on: view.window?.screen)), ofDividerAt: 1)
            }
            paneMinWidth.constant = Self.minPaneWidth(on: view.window?.screen)
            paneMinWidth.isActive = true
        }
    }

    @objc func toggleDetailsPane(_ sender: Any?) { showPane(.details) }

    /// F1: ngăn Hướng dẫn sử dụng (bản mẫu bảng 23).
    @objc func showHelp(_ sender: Any?) {
        if sidePane.kind != .help { showPane(.help) }
        sidePane.help.focusSearch()
    }
    @objc func showWindowsGuide(_ sender: Any?) {
        if sidePane.kind != .help { showPane(.help) }
        sidePane.help.focusSearch(HelpTopics.topic("windowsUsers")?.title() ?? "")
    }

    private func setupHelp() {
        let h = sidePane.help
        h.onClose = { [weak self] in self?.showPane(.help) }
        h.selectionName = { [weak self] in self?.selectedItems.first?.name }
        h.perform = { [weak self] sel in
            guard let self else { return }
            if !NSApp.sendAction(Selector(sel), to: nil, from: self) { _ = NSApp.sendAction(Selector(sel), to: self, from: self) }
        }
        h.showSteps = { [weak self] tp in
            guard let self else { return }
            let vi = L10n.current == .vi
            let steps: [(NSView, String)] = tp.steps.compactMap { st in
                guard let v = self.helpTarget(st.target) else { return nil }
                return (v, vi ? st.vi : st.en)
            }
            CoachMarks.run(steps)
        }
    }

    private func helpTarget(_ name: String) -> NSView? {
        switch name {
        case "content": return viewMode == .details ? tableScroll : collectionScroll
        case "address": return address
        case "search": return search
        case "sidebar": return sidebar.scroll
        case "theme": return themeButton
        case "language": return langButton
        default: return commandButtons.first { $0.1 == name }?.0
        }
    }
    @objc func togglePreviewPane(_ sender: Any?) { showPane(.preview) }

    // MARK: Chế độ xem (FR-06, FR-21)

    private static let modesKey = "MacMfile.viewModes"
    private static let defaultModeKey = "MacMfile.defaultView"

    private var viewPrefs: ViewPreferences {
        get {
            let d = UserDefaults.standard
            let def = d.string(forKey: Self.defaultModeKey).flatMap(ViewMode.init(rawValue:)) ?? .details
            return ViewPreferences(defaultMode: def, perFolder: d.dictionary(forKey: Self.modesKey) as? [String: String] ?? [:])
        }
        set {
            UserDefaults.standard.set(newValue.perFolder, forKey: Self.modesKey)
            UserDefaults.standard.set(newValue.defaultMode.rawValue, forKey: Self.defaultModeKey)
        }
    }

    /// Đổi chế độ xem cho thư mục hiện tại và ghi nhớ (như Windows nhớ theo từng thư mục).
    func setViewMode(_ mode: ViewMode, remember: Bool = true) {
        renameEditor?.cancel()
        let keep = selectionIndexes
        let hadFocus = view.window?.firstResponder === table || view.window?.firstResponder === collection
        viewMode = mode
        if remember { var p = viewPrefs; p.set(mode, for: currentPath); viewPrefs = p }
        let isTable = mode == .details
        tableScroll.isHidden = !isTable || isSpecialPage
        collectionScroll.isHidden = isTable || isSpecialPage
        table.rowHeight = compact ? (24 * max(1, Theme.textScale)).rounded() : Theme.rowHeight
        updateFlowLayout()
        reloadContent()
        selectIndexes(keep, scroll: true)
        if hadFocus { view.window?.makeFirstResponder(isTable ? table : collection) }
        detailsToggle?.isActive = isTable
        iconsToggle?.isActive = mode == .largeIcons
    }

    @objc func setViewModeFromMenu(_ sender: NSMenuItem) {
        let all = ViewMode.allCases
        if all.indices.contains(sender.tag) { setViewMode(all[sender.tag]) }
    }
    @objc func viewDetails(_ sender: Any?) { setViewMode(.details) }
    @objc func viewLargeIcons(_ sender: Any?) { setViewMode(.largeIcons) }

    @objc func toggleCompact(_ sender: Any?) {
        compact.toggle()
        UserDefaults.standard.set(compact, forKey: "MacMfile.compact")
        setViewMode(viewMode, remember: false)
    }
    var isCompact: Bool { compact }
    var isShowingHidden: Bool { showHidden }

    @objc private func contentResized() { updateFlowLayout() }

    private func updateFlowLayout() {
        let size = viewMode.itemSize(compact: compact)
        flow.scrollDirection = viewMode.flowsInColumns ? .horizontal : .vertical
        let fullWidth = max(200, collectionScroll.contentSize.width - 18)
        flow.itemSize = NSSize(width: size.width == 0 ? fullWidth : size.width, height: size.height)
        flow.minimumLineSpacing = viewMode == .content ? 0 : 2
        flow.invalidateLayout()
    }

    /// Nạp lại cả bảng Chi tiết lẫn lưới biểu tượng (lưới đang ẩn cũng nạp) để hai bên luôn khớp với `items`.
    private func reloadContent() {
        table.reloadData()
        collection.reloadData()
    }

    /// Chỉ số các mục đang chọn, dùng chung cho bảng Chi tiết và các chế độ biểu tượng.
    private var selectionIndexes: IndexSet {
        viewMode == .details ? table.selectedRowIndexes : collection.selectedIndexes
    }

    private func selectIndexes(_ set: IndexSet, scroll: Bool = false) {
        if viewMode == .details {
            table.selectRowIndexes(set, byExtendingSelection: false)
            if scroll, let r = set.first { table.scrollRowToVisible(r) }
        } else {
            collection.select(set, scroll: scroll)
        }
        updateStatus()
    }

    private var clickedIndex: Int { viewMode == .details ? table.clickedRow : collection.clickedIndex }

    // MARK: Lưới biểu tượng

    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { items.count }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let cell = collectionView.makeItem(withIdentifier: FileCellItem.id, for: indexPath)
        if let c = cell as? FileCellItem, items.indices.contains(indexPath.item) {
            let it = items[indexPath.item]
            c.configure(it, mode: viewMode)
            c.dimmed = Self.cutPaths.contains(it.path)
        }
        return cell
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }
    func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { selectionChanged() }

    func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
        items.indices.contains(indexPath.item) ? URL(fileURLWithPath: items[indexPath.item].path) as NSURL : nil
    }

    func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                        proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                        dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
        let i = proposedDropIndexPath.pointee.item
        if proposedDropOperation.pointee != .on || !items.indices.contains(i) || !items[i].isDirectory {
            proposedDropOperation.pointee = .before
        }
        return NSEvent.modifierFlags.contains(.option) ? .copy : .move
    }

    func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                        indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
        let urls = draggingInfo.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let i = indexPath.item
        let dest = (dropOperation == .on && items.indices.contains(i) && items[i].isDirectory) ? items[i].path : currentPath
        transfer(urls.map(\.path), to: dest, move: dropMoves(urls.map(\.path), to: dest))
        return true
    }

    private func selectionChanged() {
        updateStatus()
        sidePane.update(selection: selectedItems, folder: currentPath)
        if QLPreviewPanel.sharedPreviewPanelExists(), QLPreviewPanel.shared().isVisible { QLPreviewPanel.shared().reloadData() }
    }

    private func buildStatusBar() -> NSView {
        let bar = ColorView(Theme.background)
        langButton.target = self
        langButton.action = #selector(toggleLanguage(_:))
        langButton.font = Theme.font(11, weight: .semibold)
        detailsToggle = FlatButton(title: "", symbol: "list.bullet", target: self, action: #selector(viewDetails(_:)))
        iconsToggle = FlatButton(title: "", symbol: "square.grid.2x2", target: self, action: #selector(viewLargeIcons(_:)))
        themeButton = FlatButton(title: "", symbol: Theme.isDark ? "moon" : "sun.max", target: self, action: #selector(toggleTheme(_:)))
        NotificationCenter.default.addObserver(self, selector: #selector(appearanceChanged), name: Theme.appearanceChanged, object: nil)
        let stack = NSStackView(views: [status, message, NSView(), langButton, themeButton, detailsToggle, iconsToggle])
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        // Chữ trạng thái co lại (cắt bớt); các nút VI/EN, sáng/tối, kiểu xem bên phải luôn hiện.
        for v in [status, message] {
            v.setContentCompressionResistancePriority(NSLayoutConstraint.Priority(1), for: .horizontal)
            v.lineBreakMode = .byTruncatingTail
        }
        bar.pin(stack, insets: .init(top: 0, left: 12, bottom: 0, right: 8))
        for b in [langButton, detailsToggle!, iconsToggle!, themeButton!] { b.fixedHeight.constant = 22 }
        return bar
    }

    // MARK: Tự làm mới và trạng thái đồng bộ

    /// Thư mục đang xem vừa thay đổi: đọc lại danh sách, giữ nguyên lựa chọn, vị trí cuộn và ô tìm kiếm.
    private func folderDidChange() {
        reloadListingKeepingState()
        if cloudTimer != nil {
            cloudFastUntil = max(cloudFastUntil, Date().addingTimeInterval(10))
            rescanCloudStatus()
        }
    }

    /// Gọi khi tab được chọn và khi quay lại ứng dụng/cửa sổ: tab đang ẩn lúc thư mục thay đổi
    /// (không nằm trong cửa sổ nên bỏ qua sự kiện) sẽ được làm mới ngay khi hiện lại.
    @objc func recheckFolder() {
        guard view.window != nil else { return }
        reloadListingKeepingState()
        // Trạng thái đồng bộ cũng đọc lại ngay, không chờ lượt kiểm tra kế tiếp.
        rescanCloudStatus()
    }

    private func reloadListingKeepingState() {
        // Đang sửa tên tại chỗ: để sau, kẻo danh sách xếp lại dưới ô đang gõ.
        if renameEditor != nil { reloadAfterRename = true; return }
        guard !isSpecialPage, view.window != nil,
              let fresh = try? DirectoryReader.list(currentPath, showHidden: showHidden) else { return }
        let byPath: ([FileItem]) -> [FileItem] = { $0.sorted { $0.path < $1.path } }
        guard byPath(fresh) != byPath(allItems) else { return }
        let sel = Set(selectedItems.map(\.path))
        let origin = tableScroll.contentView.bounds.origin
        allItems = fresh
        applySortAndFilter()
        selectIndexes(IndexSet(items.indices.filter { sel.contains(items[$0].path) }))
        tableScroll.contentView.scroll(to: origin)
        tableScroll.reflectScrolledClipView(tableScroll.contentView)
        updateStatus()
        sidePane.update(selection: selectedItems, folder: currentPath)
    }

    /// Trạng thái của một mục: lấy bản đã đọc, chưa có thì đọc ngay.
    private func cloudStatusInfo(for path: String) -> CloudStatus.Info? {
        if let i = cloudInfo[path] { return i }
        let i = CloudStatus.info(path)
        cloudInfo[path] = i
        return i
    }

    /// Chỉ theo dõi khi đang ở trong ổ đám mây (iCloud, OneDrive, Google Drive…).
    private func updateCloudMonitoring() {
        let active = !isSpecialPage && CloudStatus.isCloudPath(currentPath + "/")
        guard active else { cloudTimer?.invalidate(); cloudTimer = nil; return }
        guard cloudTimer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.cloudTimerFired() }
        RunLoop.main.add(t, forMode: .common)
        cloudTimer = t
    }

    /// Mỗi giây khi có mục đang tải xuống/tải lên/chờ đồng bộ (hoặc vừa bấm lệnh đám mây); bình thường 4 giây một lần
    /// để bắt cả thay đổi do dịch vụ đám mây hay ứng dụng khác gây ra.
    private func cloudTimerFired() {
        guard view.window != nil, !cloudScanning else { return }
        cloudTick += 1
        let fast = Date() < cloudFastUntil || cloudInfo.values.contains { $0.status.isTransient }
        guard fast || cloudTick % 4 == 0 else { return }
        rescanCloudStatus()
    }

    /// Đọc lại trạng thái mọi mục đang hiện ở luồng nền, chỉ vẽ lại những dòng đã đổi.
    private func rescanCloudStatus() {
        guard cloudTimer != nil, !cloudScanning else { return }
        let paths = Array(items.prefix(5000).map(\.path))
        guard !paths.isEmpty else { return }
        cloudScanning = true
        let folder = currentPath
        cloudQueue.async { [weak self] in
            var fresh: [String: CloudStatus.Info] = [:]
            for p in paths { if let i = CloudStatus.info(p) { fresh[p] = i } }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.cloudScanning = false
                guard folder == self.currentPath else { return }
                self.applyCloudInfo(fresh, paths: paths)
            }
        }
    }

    private func applyCloudInfo(_ fresh: [String: CloudStatus.Info], paths: [String]) {
        var changed: [String] = []
        for p in paths where cloudInfo[p] != fresh[p] {
            cloudInfo[p] = fresh[p]
            changed.append(p)
        }
        guard !changed.isEmpty else { return }
        // Tải xong thì kích thước, ngày sửa có thể đổi: đọc lại danh sách rồi vẽ lại các dòng đổi trạng thái.
        reloadListingKeepingState()
        let set = Set(changed)
        let rows = IndexSet(items.indices.filter { set.contains(items[$0].path) })
        guard !rows.isEmpty, viewMode == .details else { return }
        table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integersIn: 0..<table.numberOfColumns))
    }

    // MARK: Ngôn ngữ

    @objc private func languageChanged() {
        reloadTexts()
        reloadContent()
        updateLocationUI()
        updateStatus()
    }

    private func reloadTexts() {
        for (b, key) in commandButtons { b.title = L10n.t(key); b.toolTip = L10n.t(key); b.invalidateIntrinsicContentSize() }
        backB.toolTip = L10n.t("back") + " (Cmd+[)"
        fwdB.toolTip = L10n.t("forward") + " (Cmd+])"
        upB.toolTip = L10n.t("up") + " (Cmd+↑)"
        refreshB.toolTip = L10n.t("refresh") + " (F5)"
        let headers = ["name": "colName", "status": "colStatus", "folder": "colFolder", "modified": "colModified", "type": "colType", "size": "colSize"]
        for c in table.tableColumns { c.title = L10n.t(headers[c.identifier.rawValue] ?? "") }
        if let m = address.menu {
            m.items[0].title = L10n.t("copyAddress")
            m.items[1].title = L10n.t("editAddress")
            m.items[2].title = L10n.t("pasteAndGo")
        }
        detailsToggle.toolTip = L10n.t("view_details") + " (Ctrl+Shift+6)"
        iconsToggle.toolTip = L10n.t("view_largeIcons") + " (Ctrl+Shift+2)"
        themeButton.toolTip = L10n.t(Theme.isDark ? "themeToLight" : "themeToDark") + " (Cmd+Shift+L)"
        langButton.title = L10n.current == .vi ? "VI" : "EN"
        langButton.toolTip = L10n.t("language")
    }

    @objc func toggleLanguage(_ sender: Any?) { L10n.current = L10n.current.toggled }

    /// Nút ☀/☾: đổi nhanh giao diện Sáng/Tối (Cmd+Shift+L).
    /// Tùy chọn vừa đổi: đọc lại mục ẩn, mật độ, chế độ xem theo thư mục, tiêu đề.
    @objc private func settingsChanged() {
        showHidden = UserDefaults.standard.bool(forKey: "MacMfile.showHidden")
        compact = UserDefaults.standard.bool(forKey: "MacMfile.compact")
        let sel = selectedItems.map(\.path)
        setViewMode(viewPrefs.mode(for: currentPath), remember: false)
        load(selecting: sel)
    }

    @objc func toggleTheme(_ sender: Any?) { Theme.toggleAppearance() }

    @objc private func appearanceChanged() {
        themeButton?.image = Theme.symbol(Theme.isDark ? "moon" : "sun.max")
        themeButton?.toolTip = L10n.t(Theme.isDark ? "themeToLight" : "themeToDark") + " (Cmd+Shift+L)"
        view.needsDisplay = true
        view.subviews.forEach { $0.needsDisplay = true }
        reloadContent()
    }

    // MARK: Điều hướng

    func navigate(to path: String) {
        if SpecialLocation.isSpecial(path) {
            history.visit(path)
            load()
            return
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            showError(L10n.f("pathNotFound", path)); return
        }
        if !isDir.boolValue {
            // Dán đường dẫn của tệp: mở thư mục chứa và chọn sẵn tệp đó.
            let parent = (path as NSString).deletingLastPathComponent
            history.visit(parent)
            load(selecting: [path])
            return
        }
        history.visit(path)
        load()
    }

    func load(selecting: [String] = []) {
        renameEditor?.cancel()
        search.stringValue = ""
        searchToken.next()
        searchResults = nil
        let special = isSpecialPage
        specialPage.scroll.isHidden = !special
        if special {
            tableScroll.isHidden = true
            collectionScroll.isHidden = true
            allItems = []
            items = []
            reloadContent()
            folderWatcher.watch(nil)
            cloudInfo = [:]
            updateCloudMonitoring()
            specialPage.show(currentPath)
            updateLocationUI()
            sidebar.select(path: currentPath)
            updateStatus()
            sidePane.update(selection: selectedItems, folder: currentPath)
            return
        }
        tableScroll.isHidden = viewMode != .details
        collectionScroll.isHidden = viewMode == .details
        let mode = viewPrefs.mode(for: currentPath)
        if mode != viewMode { setViewMode(mode, remember: false) }
        do {
            allItems = try DirectoryReader.list(currentPath, showHidden: showHidden)
        } catch {
            allItems = []
            showMessage(error.localizedDescription)
        }
        folderWatcher.watch(currentPath)
        cloudInfo = [:]
        cloudFastUntil = Date().addingTimeInterval(5)
        applySortAndFilter()
        updateCloudMonitoring()
        if !selecting.isEmpty {
            selectIndexes(IndexSet(items.indices.filter { selecting.contains(items[$0].path) }), scroll: true)
        }
        updateLocationUI()
        sidebar.select(path: currentPath)
        updateStatus()
        sidePane.update(selection: selectedItems, folder: currentPath)
    }

    /// Bộ đếm lượt tìm, đọc được an toàn từ luồng nền (thay cho việc chờ luồng chính).
    private let searchToken = SearchToken()
    private var searchResults: [FileItem]?
    /// Từ khóa của lượt tìm đã xong (bấm Enter lại với cùng từ khóa thì không tìm lại).
    private var completedQuery: String?
    private var isSearching: Bool { !search.stringValue.trimmingCharacters(in: .whitespaces).isEmpty }

    private func applySortAndFilter() {
        let q = search.stringValue.trimmingCharacters(in: .whitespaces)
        var list = allItems
        if !q.isEmpty {
            list = searchResults ?? list.filter { RecursiveSearch.matches($0.name, q) }
        }
        items = FileSorting.sort(list, by: sortKey, ascending: ascending)
        // Nạp lại dữ liệu trước rồi mới ẩn/hiện cột: bảng không được hỏi dòng đã không còn trong danh sách.
        reloadContent()
        let showFolder = !q.isEmpty && Settings.searchSubfolders
        // Cột Trạng thái đồng bộ chỉ hiện trong ổ đám mây (OneDrive, Google Drive, iCloud…), như Windows.
        let showStatus = CloudStatus.isCloudPath(currentPath + "/")
        for (id, show) in [("folder", showFolder), ("status", showStatus)] {
            if let c = table.tableColumn(withIdentifier: .init(id)), c.isHidden == show { c.isHidden = !show }
        }
    }

    /// Tìm cả thư mục con ở luồng nền (Mục 5.8, bản mẫu bảng 12, 14); gõ tiếp thì hủy lượt cũ.
    /// `immediately`: bấm Enter thì tìm ngay, không chờ người dùng gõ xong.
    private func startSearch(immediately: Bool = false) {
        let gen = searchToken.next()
        searchResults = nil
        completedQuery = nil
        let q = search.stringValue.trimmingCharacters(in: .whitespaces)
        applySortAndFilter()
        guard !q.isEmpty, Settings.searchSubfolders, !isSpecialPage else { updateStatus(); return }
        status.stringValue = L10n.t("searching")
        // Luồng nền chỉ giữ dữ liệu cần thiết (thư mục, từ khóa, bộ đếm lượt tìm), không giữ màn hình.
        let root = currentPath, hidden = showHidden, token = searchToken
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + (immediately ? 0 : 0.25)) { [weak self] in
            guard token.current == gen else { return }
            let found = RecursiveSearch.run(in: root, query: q, showHidden: hidden) { token.current != gen }
            DispatchQueue.main.async { [weak self] in
                guard let self, token.current == gen, root == self.currentPath else { return }
                self.searchResults = found
                self.completedQuery = q
                self.applySortAndFilter()
                self.updateStatus()
            }
        }
    }

    private func updateLocationUI() {
        let crumbs = Breadcrumb.crumbs(for: currentPath)
        address.realPath = SpecialLocation.title(currentPath) ?? currentPath
        address.displayText = crumbs.map(\.title).joined(separator: "  ›  ")
        breadcrumb.show(crumbs)
        if view.window?.firstResponder !== address.currentEditor() { breadcrumb.isHidden = false }
        BreadcrumbBar.remember(currentPath)
        let title = crumbs.last?.title ?? currentPath
        search.placeholderString = L10n.f("searchIn", title)
        backB.isEnabled = history.canGoBack
        fwdB.isEnabled = history.canGoForward
        upB.isEnabled = NavigationHistory.parent(of: currentPath) != nil
        self.title = Settings.fullPathInTitle && !isSpecialPage ? currentPath : title
        onLocationChange?(title, currentPath)
    }

    func reloadTitle() { updateLocationUI() }

    private func updateStatus() {
        if isSpecialPage {
            let n = specialPage.selectedPaths.count
            status.stringValue = n > 0 ? L10n.f("selected", n) : ""
            return
        }
        var s = isSearching ? (items.isEmpty ? L10n.t("noSearchResults") : L10n.f("searchResultCount", Formatting.group(Int64(items.count))))
                            : L10n.f("items", Formatting.group(Int64(items.count)))
        let sel = selectedItems
        if !sel.isEmpty {
            s += "    " + L10n.f("selected", sel.count)
            let files = sel.filter { !$0.isDirectory }
            if !files.isEmpty { s += " · " + Formatting.size(files.reduce(0) { $0 + $1.size }) }
        }
        status.stringValue = s
        if items.isEmpty && search.stringValue.isEmpty { status.stringValue += "    " + L10n.t("emptyFolder") }
    }

    private func showMessage(_ text: String) {
        message.stringValue = text
        messageTimer?.invalidate()
        messageTimer = Timer.scheduledTimer(withTimeInterval: 4, repeats: false) { [weak self] _ in
            self?.message.stringValue = ""
        }
    }

    private func showError(_ text: String, then: (() -> Void)? = nil) {
        let a = NSAlert()
        a.messageText = L10n.t("errorTitle")
        a.informativeText = text
        a.addButton(withTitle: L10n.t("ok"))
        if let w = view.window { a.beginSheetModal(for: w) { _ in then?() } } else { a.runModal(); then?() }
    }

    @objc func goBack(_ sender: Any?) { if history.back() != nil { load() } }
    @objc func goForward(_ sender: Any?) { if history.forward() != nil { load() } }
    @objc func goUp(_ sender: Any?) {
        let old = currentPath
        if let p = NavigationHistory.parent(of: currentPath) { history.visit(p); load(selecting: [old]) }
    }
    @objc func refresh(_ sender: Any?) {
        let sel = selectedItems.map(\.path)
        load(selecting: sel)
    }
    @objc func goHome(_ sender: Any?) { navigate(to: SpecialLocation.home) }
    @objc func goThisMac(_ sender: Any?) { navigate(to: SpecialLocation.thisMac) }

    // MARK: Thanh địa chỉ (Mục 5.13)

    @objc func focusAddress(_ sender: Any?) {
        breadcrumb.isHidden = true
        view.window?.makeFirstResponder(address)
    }
    @objc func editAddress(_ sender: Any?) { focusAddress(sender) }

    @objc func addressEntered(_ sender: Any?) {
        let text = address.stringValue
        view.window?.makeFirstResponder(table)
        if let sp = SpecialLocation.fromTyped(text) { navigate(to: sp); return }
        switch PathParser.parse(text) {
        case .empty: address.restoreDisplay()
        case .remote(let s):
            if let u = URL(string: s) { NSWorkspace.shared.open(u) }
            address.restoreDisplay()
        case .local(let p):
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: p, isDirectory: &isDir) {
                navigate(to: p)
            } else {
                showError(L10n.f("pathNotFound", p))
                address.restoreDisplay()
            }
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        if (obj.object as? AddressField) === address { address.restoreDisplay(); breadcrumb.isHidden = false }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        // Enter trong ô tìm kiếm: tìm ngay (như Windows), giữ con trỏ trong ô, không chuyển phím đi nơi khác.
        if control === search, commandSelector == #selector(NSResponder.insertNewline(_:)) {
            let q = search.stringValue.trimmingCharacters(in: .whitespaces)
            if completedQuery != q { startSearch(immediately: true) }
            return true
        }
        if control === address, commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            address.restoreDisplay()
            view.window?.makeFirstResponder(table)
            return true
        }
        return false
    }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSSearchField) === search { startSearch() }
    }

    @objc func copyAddress(_ sender: Any?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(address.realPath, forType: .string)
    }

    @objc func pasteAndGo(_ sender: Any?) {
        guard let s = NSPasteboard.general.string(forType: .string) else { return }
        address.stringValue = s
        addressEntered(nil)
    }

    @objc func focusSearch(_ sender: Any?) { view.window?.makeFirstResponder(search) }

    // MARK: Bảng Chi tiết

    var selectedItems: [FileItem] {
        if isSpecialPage { return specialPage.selectedPaths.compactMap { DirectoryReader.item(at: $0) } }
        return selectionIndexes.compactMap { items.indices.contains($0) ? items[$0] : nil }
    }

    private var targetItems: [FileItem] {
        let clicked = isSpecialPage ? -1 : clickedIndex
        if clicked >= 0 && items.indices.contains(clicked) && !selectionIndexes.contains(clicked) { return [items[clicked]] }
        return selectedItems
    }

    func numberOfRows(in tableView: NSTableView) -> Int { items.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let id = tableColumn?.identifier.rawValue, items.indices.contains(row) else { return nil }
        let it = items[row]
        let cell = NSTableCellView()
        let t: NSTextField
        switch id {
        case "name":
            t = label(Settings.displayName(it))
            let icon = NSImageView(image: FileIcons.icon(for: it.path))
            icon.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(icon)
            cell.imageView = icon
            NSLayoutConstraint.activate([
                icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                icon.widthAnchor.constraint(equalToConstant: 16), icon.heightAnchor.constraint(equalToConstant: 16),
            ])
            if Self.cutPaths.contains(it.path) { icon.alphaValue = 0.5 }
        case "status":
            t = label("")
            if let info = cloudStatusInfo(for: it.path) {
                let st = info.status
                let (sym, color): (String, NSColor) = {
                    switch st {
                    case .onlineOnly: return ("cloud.fill", Theme.accent)
                    case .local: return ("checkmark.circle", NSColor(srgbRed: 0.06, green: 0.49, blue: 0.06, alpha: 1))
                    case .downloading, .uploading, .syncing: return ("arrow.triangle.2.circlepath", Theme.accent)
                    case .error: return ("exclamationmark.circle", Theme.closeHover)
                    }
                }()
                let tip = info.detail.map { L10n.t(st.l10nKey) + "\n" + $0 } ?? L10n.t(st.l10nKey)
                let icon = NSImageView(image: Theme.symbol(sym, size: 14) ?? NSImage())
                icon.contentTintColor = color
                icon.toolTip = tip
                icon.translatesAutoresizingMaskIntoConstraints = false
                cell.addSubview(icon)
                NSLayoutConstraint.activate([
                    icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
                    icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
                ])
                cell.toolTip = tip
            }
        case "modified": t = label(Formatting.date(it.modified), color: Theme.secondaryText)
        case "type": t = label(it.typeDescription(), color: Theme.secondaryText)
        case "folder":
            let parent = (it.path as NSString).deletingLastPathComponent
            let rel = parent == currentPath ? "." : (parent.hasPrefix(currentPath + "/") ? String(parent.dropFirst(currentPath.count + 1)) : parent)
            t = label(rel, color: Theme.secondaryText)
            t.lineBreakMode = .byTruncatingMiddle
            t.toolTip = parent
        default:
            t = label(it.isDirectory ? "" : Formatting.size(it.size), color: Theme.secondaryText)
            t.alignment = .right
        }
        cell.addSubview(t)
        cell.textField = t
        NSLayoutConstraint.activate([
            t.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: id == "name" ? 34 : 8),
            t.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            t.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        return cell
    }

    func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
        guard let d = tableView.sortDescriptors.first, let key = d.key, let k = SortKey(rawValue: key) else { return }
        sortKey = k
        ascending = d.ascending
        let sel = selectedItems.map(\.path)
        applySortAndFilter()
        selectIndexes(IndexSet(items.indices.filter { sel.contains(items[$0].path) }))
    }

    func tableViewSelectionDidChange(_ notification: Notification) { selectionChanged() }

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        items.indices.contains(row) ? URL(fileURLWithPath: items[row].path) as NSURL : nil
    }

    func tableView(_ tableView: NSTableView, validateDrop info: NSDraggingInfo, proposedRow row: Int, proposedDropOperation op: NSTableView.DropOperation) -> NSDragOperation {
        if op == .on, items.indices.contains(row), !items[row].isDirectory { tableView.setDropRow(-1, dropOperation: .on) }
        if op == .above { tableView.setDropRow(-1, dropOperation: .on) }
        // Windows: cùng ổ thì di chuyển, khác ổ thì sao chép; giữ Option để sao chép.
        return NSEvent.modifierFlags.contains(.option) ? .copy : .move
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let dest = (row >= 0 && items.indices.contains(row) && items[row].isDirectory) ? items[row].path : currentPath
        transfer(urls.map(\.path), to: dest, move: dropMoves(urls.map(\.path), to: dest))
        return true
    }

    // MARK: Menu chuột phải (Mục 5.3)

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let row = clickedIndex
        // Windows chọn luôn mục vừa nhấp chuột phải nếu nó chưa nằm trong vùng chọn.
        if row >= 0 && !selectionIndexes.contains(row) {
            selectIndexes([row])
        }
        @discardableResult
        func add(_ key: String, _ sel: Selector?, _ shortcut: String = "", to m: NSMenu? = nil, title: String? = nil) -> NSMenuItem {
            let it = NSMenuItem(title: (title ?? L10n.t(key)) + (shortcut.isEmpty ? "" : "\t" + shortcut), action: sel, keyEquivalent: "")
            it.target = self
            (m ?? menu).addItem(it)
            return it
        }
        func sub(_ key: String, _ items: (NSMenu) -> Void) {
            let m = NSMenu()
            items(m)
            let it = NSMenuItem(title: L10n.t(key), action: nil, keyEquivalent: "")
            it.submenu = m
            menu.addItem(it)
        }

        if row < 0 {
            // Vùng trống (Mục 5.3): Xem, Sắp xếp theo, Làm mới, Dán, Mới, Thuộc tính, Mở trong Terminal
            sub("view") { m in
                let d = add("details", nil, to: m)
                d.state = .on
                add("hiddenItems", #selector(toggleHidden(_:)), to: m).state = showHidden ? .on : .off
            }
            sub("sortBy") { m in
                for (k, key) in [(SortKey.name, "colName"), (.modified, "colModified"), (.type, "colType"), (.size, "colSize")] {
                    let it = add(key, #selector(sortBy(_:)), to: m)
                    it.representedObject = k.rawValue
                    it.state = sortKey == k ? .on : .off
                }
            }
            add("refresh", #selector(refresh(_:)), "F5")
            menu.addItem(.separator())
            add("paste", #selector(paste(_:)), "Cmd+V")
            sub("new") { m in
                add("newFolder", #selector(newFolder(_:)), "Cmd+Shift+N", to: m)
                add("newTextFile", #selector(newTextFile(_:)), to: m)
            }
            menu.addItem(.separator())
            addCloudItems(to: menu, paths: [currentPath], add: add)
            add("openInTerminal", #selector(openInTerminal(_:)))
            add("copyAddress", #selector(copyAddress(_:)))
            add("properties", #selector(showInfo(_:)), "Option+Enter")
            return
        }

        let target = selectedItems
        let single = target.count == 1 ? target[0] : nil

        // Hàng biểu tượng trên cùng giống Windows 11: Cắt, Sao chép, Đổi tên, Chia sẻ, Xóa
        let iconRow = NSMenuItem()
        iconRow.view = ContextIconRow(owner: self, menu: menu, buttons: [
            ("scissors", L10n.t("cut") + " (Cmd+X)", #selector(cut(_:))),
            ("doc.on.doc", L10n.t("copy") + " (Cmd+C)", #selector(copy(_:))),
            ("character.cursor.ibeam", L10n.t("rename") + " (F2)", #selector(renameSelected(_:))),
            ("square.and.arrow.up", L10n.t("share"), #selector(shareSelected(_:))),
            ("trash", L10n.t("delete") + (DeleteKeys.backspaceGoesBack ? " (Delete)" : " (⌫)"), #selector(trashSelected(_:))),
        ])
        menu.addItem(iconRow)
        menu.addItem(.separator())

        let open = add("open", #selector(openSelected(_:)), "Enter")
        open.attributedTitle = NSAttributedString(string: open.title, attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)])

        if let f = single, !f.isDirectory {
            sub("openWith") { m in
                let url = URL(fileURLWithPath: f.path)
                let defaultApp = NSWorkspace.shared.urlForApplication(toOpen: url)
                var apps = NSWorkspace.shared.urlsForApplications(toOpen: url)
                if let d = defaultApp { apps.removeAll { $0 == d }; apps.insert(d, at: 0) }
                for app in apps.prefix(12) {
                    let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
                    let it = add("", #selector(openWithApp(_:)), to: m, title: name + (app == defaultApp ? " (" + L10n.t("defaultApp") + ")" : ""))
                    it.representedObject = app
                    let icon = NSWorkspace.shared.icon(forFile: app.path)
                    icon.size = NSSize(width: 16, height: 16)
                    it.image = icon
                }
                m.addItem(.separator())
                add("chooseOtherApp", #selector(openWithOtherApp(_:)), to: m)
            }
        }
        if let f = single, f.isDirectory {
            add("openNewTab", #selector(openInNewTab(_:)))
            add("openNewWindow", #selector(openInNewWindow(_:)))
        }
        // Ổ đám mây (OneDrive, Google Drive, iCloud, Dropbox): nhóm lệnh như Windows / Finder.
        menu.addItem(.separator())
        addCloudItems(to: menu, paths: target.map(\.path), add: add)
        // Chia sẻ với ›: AirDrop, Mail, Tin nhắn… của macOS
        sub("shareWith") { m in
            let urls = target.map { URL(fileURLWithPath: $0.path) }
            for svc in NSSharingService.sharingServices(forItems: urls) {
                let it = add("", #selector(shareVia(_:)), to: m, title: svc.title)
                it.image = svc.image
                it.representedObject = svc
            }
        }
        // Thêm vào Ưa thích / Ghim vào Truy nhập nhanh (tệp và thư mục đều ghim được)
        if let f = single, Pins.all.contains(f.path) {
            add("unpinQuick", #selector(unpinSelected(_:)))
        } else {
            add(single?.isDirectory == true ? "pinQuick" : "addFavorites", #selector(pinSelected(_:)), "Cmd+Shift+P")
        }
        // Nén thành ›
        sub("compressTo") { m in
            for (fmt, key) in [("zip", "fmtZip"), ("7z", "fmt7z"), ("tar", "fmtTar"), ("tar.gz", "fmtTarGz")] {
                let it = add(key, #selector(compressAs(_:)), to: m)
                it.representedObject = fmt
            }
            m.addItem(.separator())
            add("compressWithPassword", #selector(compressWithPassword(_:)), to: m)
            add("compressMoreOptions", #selector(compressWithOptions(_:)), to: m)
        }
        add("copyPath", #selector(copyPath(_:)), "Cmd+Shift+C")
        add("properties", #selector(showInfo(_:)), "Option+Enter")
        menu.addItem(.separator())

        // Nhóm lệnh theo loại tệp (như "Edit in Notepad", WinRAR trên Windows)
        if let f = single, !f.isDirectory, ["txt", "md", "csv", "log", "json", "xml", "ini", "html", "css", "js", "swift", "py"].contains(f.fileExtension.lowercased()) {
            add("editInTextEdit", #selector(editInTextEdit(_:)))
        }
        if let f = single, !f.isDirectory, ArchiveSupport.isArchive(f.name) {
            add("extractAll", #selector(extractAll(_:)))
            add("extractHere", #selector(extractHere(_:)))
            add("", #selector(extractToFolder(_:)), title: L10n.f("extractTo", ArchiveSupport.baseName(of: f.name)))
            add("testArchive", #selector(testArchive(_:)))
        }
        if let f = single, f.isDirectory {
            add("openInTerminal", #selector(openInTerminal(_:)))
        }
        if menu.items.last?.isSeparatorItem == false { menu.addItem(.separator()) }

        // Hiện thêm tùy chọn: menu đầy đủ kiểu cũ của Windows (thứ tự như Windows 11 › Show more options).
        sub("showMoreOptions") { m in
            add("open", #selector(openSelected(_:)), "Enter", to: m)
            if let f = single, f.isDirectory {
                add("openNewTab", #selector(openInNewTab(_:)), to: m)
                add("openNewWindow", #selector(openInNewWindow(_:)), to: m)
            }
            if let f = single, !f.isDirectory {
                add("editInTextEdit", #selector(editInTextEdit(_:)), to: m)
            }
            if let f = single, !f.isDirectory, ArchiveSupport.isArchive(f.name) {
                add("extractAll", #selector(extractAll(_:)), to: m)
                add("extractHere", #selector(extractHere(_:)), to: m)
            }
            if let f = single, Pins.all.contains(f.path) {
                add("unpinQuick", #selector(unpinSelected(_:)), to: m)
            } else {
                add(single?.isDirectory == true ? "pinQuick" : "addFavorites", #selector(pinSelected(_:)), "Cmd+Shift+P", to: m)
            }
            if let f = single, f.isDirectory {
                add("openInTerminal", #selector(openInTerminal(_:)), to: m)
            }
            m.addItem(.separator())
            add("copyPath", #selector(copyPath(_:)), "Cmd+Shift+C", to: m)
            add("share", #selector(shareSelected(_:)), to: m)
            add("showInFinder", #selector(showInFinder(_:)), to: m)
            m.addItem(.separator())
            let send = NSMenu()
            add("sendToDesktop", #selector(sendToDesktop(_:)), to: send)
            let zipIt = add("fmtZipFolder", #selector(compressAs(_:)), to: send)
            zipIt.representedObject = "zip"
            add("sendToDocuments", #selector(sendToFolder(_:)), to: send).representedObject = NSHomeDirectory() + "/Documents"
            for (t, p) in SidebarController.volumes() {
                let it = add("", #selector(sendToFolder(_:)), to: send, title: t)
                it.representedObject = p
            }
            let sendItem = NSMenuItem(title: L10n.t("sendTo"), action: nil, keyEquivalent: "")
            sendItem.submenu = send
            m.addItem(sendItem)
            m.addItem(.separator())
            add("cut", #selector(cut(_:)), "Cmd+X", to: m)
            add("copy", #selector(copy(_:)), "Cmd+C", to: m)
            m.addItem(.separator())
            add("createShortcut", #selector(createShortcut(_:)), to: m)
            add("duplicate", #selector(duplicateSelected(_:)), "Cmd+D", to: m)
            add("delete", #selector(trashSelected(_:)), DeleteKeys.backspaceGoesBack ? "Delete" : "⌫", to: m)
            add("deleteForever", #selector(deleteForever(_:)), "Shift+Delete", to: m)
            add("rename", #selector(renameSelected(_:)), "F2", to: m)
            m.addItem(.separator())
            add("properties", #selector(showInfo(_:)), "Option+Enter", to: m)
        }
    }

    // MARK: Lệnh tệp và thư mục

    /// Mở một đường dẫn: thư mục thì vào trong, tệp thì mở bằng ứng dụng mặc định.
    func openPath(_ p: String) {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: p, isDirectory: &isDir) else { showError(L10n.f("pathNotFound", p)); return }
        if isDir.boolValue && !NSWorkspace.shared.isFilePackage(atPath: p) { navigate(to: p) }
        else { NSWorkspace.shared.open(URL(fileURLWithPath: p)) }
    }

    @objc func openSelected(_ sender: Any?) {
        let sel = targetItems
        if sel.count == 1, sel[0].isDirectory, !Settings.openFoldersInNewWindow { navigate(to: sel[0].path); return }
        for it in sel {
            if it.isDirectory { (NSApp.delegate as? AppDelegate)?.openWindow(at: it.path) }
            else { NSWorkspace.shared.open(URL(fileURLWithPath: it.path)) }
        }
    }

    @objc func openInNewTab(_ sender: Any?) {
        guard let wc = view.window?.windowController as? MainWindowController else { return }
        let dirs = targetItems.filter(\.isDirectory)
        for (n, it) in dirs.enumerated() { wc.addTab(path: it.path, activate: n == dirs.count - 1) }
    }

    @objc func openInNewWindow(_ sender: Any?) {
        for it in targetItems where it.isDirectory { (NSApp.delegate as? AppDelegate)?.openWindow(at: it.path) }
    }

    @objc func pinSelected(_ sender: Any?) {
        let sel = targetItems
        // Windows: thư mục ghim vào Truy nhập nhanh, tệp thêm vào Ưa thích (hiện ở Trang chủ).
        if sel.isEmpty { if !isSpecialPage { Pins.pin(currentPath) } }
        else { sel.forEach { $0.isDirectory ? Pins.pin($0.path) : Favorites.add($0.path) } }
    }

    @objc func openPin(_ sender: NSMenuItem) {
        let pins = Pins.all
        guard pins.indices.contains(sender.tag) else { return }
        navigate(to: pins[sender.tag])
    }

    @objc func copyPath(_ sender: Any?) {
        let paths = targetItems.isEmpty ? (isSpecialPage ? [] : [currentPath]) : targetItems.map(\.path)
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(PathParser.copyText(for: paths, quoted: Settings.quotePaths), forType: .string)
        showMessage(L10n.f("copiedPaths", paths.count))
    }

    @objc func copy(_ sender: Any?) { writeToPasteboard(cut: false) }
    @objc func cut(_ sender: Any?) { writeToPasteboard(cut: true) }

    private func writeToPasteboard(cut: Bool) {
        let sel = targetItems
        guard !sel.isEmpty else { NSSound.beep(); return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects(sel.map { URL(fileURLWithPath: $0.path) as NSURL })
        Self.cutPaths = cut ? sel.map(\.path) : []
        table.reloadData()
    }

    @objc func paste(_ sender: Any?) {
        let urls = NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { NSSound.beep(); return }
        let paths = urls.map(\.path)
        let move = !Self.cutPaths.isEmpty && Set(Self.cutPaths) == Set(paths)
        transfer(paths, to: currentPath, move: move)
        if move { Self.cutPaths = [] }
    }

    /// Windows: kéo thả cùng ổ thì di chuyển, khác ổ thì sao chép; giữ Option để luôn sao chép, Cmd để luôn di chuyển.
    private func dropMoves(_ paths: [String], to dest: String) -> Bool {
        let flags = NSEvent.modifierFlags
        if flags.contains(.option) { return false }
        if flags.contains(.command) { return true }
        let key: Set<URLResourceKey> = [.volumeIdentifierKey]
        let d = (try? URL(fileURLWithPath: dest).resourceValues(forKeys: key).volumeIdentifier) as? NSObject
        return paths.allSatisfy { p in
            let v = (try? URL(fileURLWithPath: p).resourceValues(forKeys: key).volumeIdentifier) as? NSObject
            return v != nil && d != nil && v!.isEqual(d)
        }
    }

    /// Sao chép hoặc di chuyển chạy nền: hỏi khi trùng tên, hiện tiến trình khi lâu (Mục 5.10).
    private func transfer(_ paths: [String], to dest: String, move: Bool) {
        guard !SpecialLocation.isSpecial(dest) else { NSSound.beep(); return }
        let op = FileOperation(sources: paths, dest: dest, move: move)
        op.completion = { [weak self] done, error in
            guard let self = self else { return }
            if let e = error { self.showError(e) }
            if dest == self.currentPath { self.load(selecting: done) } else { self.refresh(nil) }
        }
        op.start()
    }

    private func uniquePath(in dir: String, name: String) -> String {
        let fm = FileManager.default
        var candidate = (dir as NSString).appendingPathComponent(name)
        guard fm.fileExists(atPath: candidate) else { return candidate }
        let ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        var n = 2
        repeat {
            let newName = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            candidate = (dir as NSString).appendingPathComponent(newName)
            n += 1
        } while fm.fileExists(atPath: candidate)
        return candidate
    }

    @objc func newFolder(_ sender: Any?) {
        guard !isSpecialPage else { NSSound.beep(); return }
        let path = uniquePath(in: currentPath, name: L10n.t("newFolderName"))
        do {
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: false)
            load(selecting: [path])
            renameSelected(nil)
        } catch { showError(error.localizedDescription) }
    }

    // MARK: Đổi tên ngay tại chỗ (F2, menu Đổi tên, bấm chậm lần hai lên tên), như File Explorer

    private var renameEditor: InlineRenameEditor?
    var isRenamingInline: Bool { renameEditor != nil }
    private var reloadAfterRename = false

    @objc func renameSelected(_ sender: Any?) {
        guard renameEditor == nil else { return }
        guard let it = targetItems.first else { NSSound.beep(); return }
        if !isSpecialPage, let i = items.firstIndex(where: { $0.path == it.path }) {
            beginInlineRename(at: i)
        } else {
            renameWithDialog(it)
        }
    }

    /// Mở ô sửa tên trên mục thứ `index`. `text`: chữ gõ dở (khi quay lại sau thông báo lỗi).
    func beginInlineRename(at index: Int, text: String? = nil) {
        guard renameEditor == nil, !isSpecialPage, items.indices.contains(index), view.window != nil else { return }
        let it = items[index]
        table.slowClick.cancel()
        collection.slowClick.cancel()
        selectIndexes(IndexSet(integer: index), scroll: true)

        let host: NSView
        let frame: NSRect
        let multiline: Bool
        if viewMode == .details {
            let col = table.column(withIdentifier: .init("name"))
            guard col >= 0 else { renameWithDialog(it); return }
            table.layoutSubtreeIfNeeded()
            let r = table.frameOfCell(atColumn: col, row: index)
            let h: CGFloat = 22
            frame = NSRect(x: r.minX + 30, y: r.midY - h / 2, width: max(80, r.width - 36), height: h)
            host = table
            multiline = false
        } else {
            let ip = IndexPath(item: index, section: 0)
            collection.layoutSubtreeIfNeeded()
            guard let cell = collection.item(at: ip) as? FileCellItem else { renameWithDialog(it); return }
            (frame, multiline) = cell.nameEditRect(in: collection)
            host = collection
        }

        // Ẩn đuôi tệp (Tùy chọn) thì chỉ sửa phần tên và giữ nguyên đuôi, như Windows.
        let hiddenExt = Settings.displayName(it) != it.name ? (it.name as NSString).pathExtension : ""
        let shown = text ?? Settings.displayName(it)
        let selectLength = text != nil ? (shown as NSString).length
            : (hiddenExt.isEmpty ? FileNaming.editableLength(it.name, isDirectory: it.isDirectory) : (shown as NSString).length)
        renameEditor = InlineRenameEditor(path: it.path, text: shown, selectLength: selectLength, frame: frame,
                                          in: host, multiline: multiline) { [weak self] outcome in
            guard let self else { return }
            self.renameEditor = nil
            var renamed = false
            if case .commit(let typed) = outcome {
                renamed = self.commitRename(it, typed: typed, hiddenExt: hiddenExt)
            }
            if !renamed, self.reloadAfterRename {
                self.reloadAfterRename = false
                self.reloadListingKeepingState()
            }
        }
    }

    /// Đổi tên thật trên đĩa. Trả về true nếu đã đổi (danh sách đã nạp lại).
    private func commitRename(_ it: FileItem, typed: String, hiddenExt: String) -> Bool {
        let base = typed.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
        // Xóa hết tên: giữ tên cũ, như Windows.
        guard !base.isEmpty else { return false }
        let newName = hiddenExt.isEmpty ? base : base + "." + hiddenExt
        guard newName != it.name else { return false }
        let retry: () -> Void = { [weak self] in
            guard let self, let i = self.items.firstIndex(where: { $0.path == it.path }) else { return }
            self.beginInlineRename(at: i, text: base)
        }
        switch FileNaming.renameProblem(newName) {
        case .invalidCharacters?: showError(L10n.t("renameBadChars"), then: retry); return false
        case .reserved?: showError(L10n.f("renameReserved", newName), then: retry); return false
        case .tooLong?: showError(L10n.t("renameTooLong"), then: retry); return false
        case nil: break
        }
        let dest = ((it.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(newName)
        var src = stat(), dst = stat()
        if lstat(dest, &dst) == 0 {
            // Chỉ đổi chữ hoa/thường trên ổ không phân biệt hoa thường: cùng một tệp, đổi trực tiếp.
            guard lstat(it.path, &src) == 0, src.st_ino == dst.st_ino, src.st_dev == dst.st_dev else {
                showError(L10n.f("renameExists", newName), then: retry)
                return false
            }
            if rename(it.path, dest) != 0 {
                showError(String(cString: strerror(errno)), then: retry)
                return false
            }
        } else {
            do { try FileManager.default.moveItem(atPath: it.path, toPath: dest) } catch {
                showError(error.localizedDescription, then: retry)
                return false
            }
        }
        reloadAfterRename = false
        // Giữ lựa chọn hiện tại (bấm sang mục khác thì chọn mục đó), đổi đường dẫn cũ thành mới.
        let sel = selectedItems.map { $0.path == it.path ? dest : $0.path }
        load(selecting: sel.isEmpty ? [dest] : sel)
        return true
    }

    /// Hộp thoại đổi tên cũ, chỉ dùng khi không sửa tại chỗ được (như mục trên trang Máy Mac này).
    private func renameWithDialog(_ it: FileItem) {
        guard let window = view.window else { NSSound.beep(); return }
        let a = NSAlert()
        a.messageText = L10n.f("renameTitle", it.name)
        let field = NSTextField(string: it.name)
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        a.accessoryView = field
        a.addButton(withTitle: L10n.t("ok"))
        a.addButton(withTitle: L10n.t("cancel"))
        a.window.initialFirstResponder = field
        a.beginSheetModal(for: window) { [weak self] resp in
            guard let self, resp == .alertFirstButtonReturn else { return }
            let newName = field.stringValue.trimmingCharacters(in: .whitespaces).precomposedStringWithCanonicalMapping
            guard !newName.isEmpty, newName != it.name else { return }
            let dest = ((it.path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(newName)
            do {
                try FileManager.default.moveItem(atPath: it.path, toPath: dest)
                self.load(selecting: [dest])
            } catch { self.showError(error.localizedDescription) }
        }
        DispatchQueue.main.async {
            field.currentEditor()?.selectedRange = NSRange(location: 0, length: FileNaming.editableLength(it.name, isDirectory: it.isDirectory))
        }
    }

    // MARK: Ổ đám mây: Tải về máy, Giải phóng dung lượng, Chia sẻ, Sao chép liên kết, Xem trực tuyến

    private var cloudTargets: [String] = []
    private var cloudProvider: CloudProvider?

    /// Thêm nhóm lệnh đám mây nếu mọi mục nằm cùng một ổ đám mây; thêm vạch ngăn ở cuối.
    private func addCloudItems(to menu: NSMenu, paths: [String], add: (String, Selector?, String, NSMenu?, String?) -> NSMenuItem) {
        guard let first = paths.first, let cloud = CloudProvider.of(first),
              paths.allSatisfy({ CloudProvider.of($0)?.root == cloud.root }) else { return }
        cloudTargets = paths
        cloudProvider = cloud
        let icon = Theme.symbol("cloud.fill", size: 14)
        add("cloudKeep", #selector(cloudKeepOnDevice(_:)), "", nil, nil).image = icon
        add("cloudFreeUp", #selector(cloudFreeUpSpace(_:)), "", nil, nil).image = icon
        add("cloudShare", #selector(cloudShare(_:)), "", nil, nil).image = icon
        if cloud.kind == .iCloud {
            if paths.count == 1, !(DirectoryReader.item(at: first)?.isDirectory ?? true) {
                add("cloudCopyLink", #selector(cloudCopyLink(_:)), "", nil, nil).image = icon
            }
        } else {
            add("", #selector(cloudMoreInFinder(_:)), "", nil, L10n.f("cloudMoreInFinder", cloud.name)).image = icon
        }
        if cloud.webURL(for: first) != nil {
            add("", #selector(cloudViewOnline(_:)), "", nil, L10n.f("cloudViewOnline", cloud.name)).image = icon
        }
        menu.addItem(.separator())
    }

    /// Các tệp bên trong (thư mục thì duyệt đệ quy, tối đa 20.000 tệp).
    private static func cloudFiles(_ paths: [String]) -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        for p in paths {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: p, isDirectory: &isDir) else { continue }
            if !isDir.boolValue { out.append(URL(fileURLWithPath: p)); continue }
            for rel in fm.subpaths(atPath: p) ?? [] {
                if out.count >= 20_000 { break }
                let full = p + "/" + rel
                var d: ObjCBool = false
                if fm.fileExists(atPath: full, isDirectory: &d), !d.boolValue, !(rel as NSString).lastPathComponent.hasPrefix(".") {
                    out.append(URL(fileURLWithPath: full))
                }
            }
        }
        return out
    }

    /// "Luôn giữ trên thiết bị này": tải toàn bộ về máy.
    @objc func cloudKeepOnDevice(_ sender: Any?) {
        let paths = cloudTargets
        showMessage(L10n.t("cloudDownloadingStart"))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let files = Self.cloudFiles(paths)
            var failed = 0
            for u in files where CloudStatus.of(u.path) == .onlineOnly {
                do { try FileManager.default.startDownloadingUbiquitousItem(at: u) } catch { failed += 1 }
            }
            DispatchQueue.main.async {
                self?.showMessage(failed == 0 ? L10n.t("cloudDownloading") : L10n.f("cloudSomeFailed", failed))
                // Theo dõi sát (mỗi giây) để cột Trạng thái chuyển đám mây → đang tải → dấu tích ngay khi xong.
                self?.cloudFastUntil = Date().addingTimeInterval(60)
                self?.rescanCloudStatus()
            }
        }
    }

    /// "Giải phóng dung lượng": xóa bản trên máy, chỉ giữ trên đám mây (tệp đang đồng bộ thì bỏ qua).
    @objc func cloudFreeUpSpace(_ sender: Any?) {
        let paths = cloudTargets
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let files = Self.cloudFiles(paths)
            var freed = 0, failed = 0
            for u in files {
                guard let st = CloudStatus.of(u.path), st == .local else { continue }
                do { try FileManager.default.evictUbiquitousItem(at: u); freed += 1 } catch { failed += 1 }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                if failed > 0 && freed == 0 {
                    let a = NSAlert()
                    a.messageText = L10n.t("cloudFreeUpFailed")
                    a.informativeText = L10n.f("cloudFreeUpFailedInfo", self.cloudProvider?.name ?? "")
                    a.runModal()
                } else {
                    self.showMessage(failed == 0 ? L10n.f("cloudFreed", freed) : L10n.f("cloudSomeFailed", failed))
                }
                self.refresh(nil)
            }
        }
    }

    @objc func cloudShare(_ sender: Any?) {
        let urls = cloudTargets.map { URL(fileURLWithPath: $0) }
        guard !urls.isEmpty else { return }
        let picker = NSSharingServicePicker(items: urls)
        picker.show(relativeTo: table.bounds, of: table, preferredEdge: .minY)
    }

    /// iCloud Drive: tạo liên kết tải xuống (FileManager.url(forPublishingUbiquitousItemAt:)) và chép vào bộ nhớ tạm.
    @objc func cloudCopyLink(_ sender: Any?) {
        guard let p = cloudTargets.first else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let link = try? FileManager.default.url(forPublishingUbiquitousItemAt: URL(fileURLWithPath: p), expiration: nil)
            DispatchQueue.main.async {
                if let link {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link.absoluteString, forType: .string)
                    self?.showMessage(L10n.t("cloudLinkCopied"))
                } else {
                    self?.showMessage(L10n.t("cloudLinkFailed"))
                }
            }
        }
    }

    @objc func cloudViewOnline(_ sender: Any?) {
        guard let p = cloudTargets.first, let u = cloudProvider?.webURL(for: p) else { return }
        NSWorkspace.shared.open(u)
    }

    /// Sao chép liên kết, Quản lý quyền truy cập, Luôn giữ trên thiết bị (đánh dấu ghim) là lệnh riêng của ứng dụng
    /// OneDrive / Google Drive; macOS chỉ hiện chúng trong Finder. Mở Finder và chọn sẵn mục để dùng menu đó.
    @objc func cloudMoreInFinder(_ sender: Any?) {
        let urls = cloudTargets.map { URL(fileURLWithPath: $0) }
        let key = "MacMfile.skipCloudFinderHint"
        let go = { NSWorkspace.shared.activateFileViewerSelecting(urls) }
        if UserDefaults.standard.bool(forKey: key) { go(); return }
        let a = NSAlert()
        a.messageText = L10n.f("cloudMoreInFinder", cloudProvider?.name ?? "")
        a.informativeText = L10n.f("cloudFinderHint", cloudProvider?.name ?? "")
        a.addButton(withTitle: L10n.t("openFinder"))
        a.addButton(withTitle: L10n.t("cancel"))
        a.showsSuppressionButton = true
        a.suppressionButton?.title = L10n.t("dontAskAgain")
        if a.runModal() == .alertFirstButtonReturn {
            if a.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: key) }
            go()
        }
    }

    @objc func shareSelected(_ sender: Any?) {
        let urls = targetItems.map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty else { NSSound.beep(); return }
        let picker = NSSharingServicePicker(items: urls)
        let anchor = (sender as? NSView) ?? table
        picker.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
    }

    /// Phím delete (⌫): chuyển vào Thùng rác.
    @objc func trashSelected(_ sender: Any?) {
        let sel = targetItems
        guard !sel.isEmpty else { NSSound.beep(); return }
        let defaultsKey = "MacMfile.skipTrashConfirm"
        let perform = { [weak self] in
            guard let self else { return }
            var moved = 0
            for it in sel {
                do { try FileManager.default.trashItem(at: URL(fileURLWithPath: it.path), resultingItemURL: nil); moved += 1 }
                catch { self.showError(error.localizedDescription); break }
            }
            self.load()
            self.showMessage(L10n.f("movedToTrash", moved))
        }
        if UserDefaults.standard.bool(forKey: defaultsKey) || sel.count == 1 { perform(); return }
        let a = NSAlert()
        a.messageText = L10n.f("confirmTrash", sel.count)
        a.addButton(withTitle: L10n.t("yes"))
        a.addButton(withTitle: L10n.t("no"))
        a.showsSuppressionButton = true
        guard let w = view.window else { return }
        a.beginSheetModal(for: w) { resp in
            if a.suppressionButton?.state == .on { UserDefaults.standard.set(true, forKey: defaultsKey) }
            if resp == .alertFirstButtonReturn { perform() }
        }
    }

    /// Shift+delete: xóa vĩnh viễn, luôn hỏi xác nhận.
    @objc func deleteForever(_ sender: Any?) {
        let sel = targetItems
        guard !sel.isEmpty, let w = view.window else { NSSound.beep(); return }
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L10n.f("confirmDeleteForever", sel.count)
        a.informativeText = L10n.t("deleteForeverNote")
        a.addButton(withTitle: L10n.t("cancel"))
        a.addButton(withTitle: L10n.t("deleteForever"))
        a.beginSheetModal(for: w) { [weak self] resp in
            guard let self, resp == .alertSecondButtonReturn else { return }
            for it in sel {
                do { try FileManager.default.removeItem(atPath: it.path) } catch { self.showError(error.localizedDescription); break }
            }
            self.load()
        }
    }

    // MARK: Lệnh của menu chuột phải

    @objc func unpinSelected(_ sender: Any?) {
        selectedItems.forEach { Pins.unpin($0.path) }
    }

    @objc func openWithApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        let urls = selectedItems.map { URL(fileURLWithPath: $0.path) }
        NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func openWithOtherApp(_ sender: Any?) {
        let urls = selectedItems.map { URL(fileURLWithPath: $0.path) }
        guard !urls.isEmpty, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.prompt = L10n.t("open")
        panel.beginSheetModal(for: window) { resp in
            guard resp == .OK, let app = panel.url else { return }
            NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    /// Mở Terminal tại thư mục (giống "Mở trong Terminal" của Windows 11).
    @objc func openInTerminal(_ sender: Any?) {
        let dir = selectedItems.first(where: \.isDirectory)?.path ?? currentPath
        let terminal = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: dir)], withApplicationAt: terminal, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func shareVia(_ sender: NSMenuItem) {
        guard let svc = sender.representedObject as? NSSharingService else { return }
        svc.perform(withItems: selectedItems.map { URL(fileURLWithPath: $0.path) })
    }

    @objc func editInTextEdit(_ sender: Any?) {
        let app = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        NSWorkspace.shared.open(selectedItems.map { URL(fileURLWithPath: $0.path) }, withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func showInFinder(_ sender: Any?) {
        NSWorkspace.shared.activateFileViewerSelecting(selectedItems.map { URL(fileURLWithPath: $0.path) })
    }

    /// Tạo lối tắt (alias của macOS) cạnh mục gốc: "Tên - Lối tắt".
    @objc func createShortcut(_ sender: Any?) {
        var made: [String] = []
        for it in selectedItems {
            let dir = (it.path as NSString).deletingLastPathComponent
            if let p = makeAlias(of: it, in: dir) { made.append(p) }
        }
        load(selecting: made)
    }

    @discardableResult
    private func makeAlias(of item: FileItem, in dir: String) -> String? {
        let dest = uniquePath(in: dir, name: item.name + L10n.t("shortcutSuffix"))
        do {
            let data = try URL(fileURLWithPath: item.path).bookmarkData(options: .suitableForBookmarkFile, includingResourceValuesForKeys: nil, relativeTo: nil)
            try URL.writeBookmarkData(data, to: URL(fileURLWithPath: dest))
            return dest
        } catch {
            showError(error.localizedDescription)
            return nil
        }
    }

    /// Gửi tới › Màn hình nền (tạo lối tắt), giống Windows.
    @objc func sendToDesktop(_ sender: Any?) {
        let desktop = NSHomeDirectory() + "/Desktop"
        for it in selectedItems { makeAlias(of: it, in: desktop) }
        showMessage(L10n.t("sentToDesktop"))
    }

    /// Gửi tới › ổ đĩa: sao chép vào gốc ổ.
    @objc func sendToFolder(_ sender: NSMenuItem) {
        guard let dest = sender.representedObject as? String else { return }
        transfer(selectedItems.map(\.path), to: dest, move: false)
    }

    @objc func duplicateSelected(_ sender: Any?) {
        let sel = selectedItems
        guard !sel.isEmpty else { NSSound.beep(); return }
        transfer(sel.map(\.path), to: currentPath, move: false)
    }

    @objc func newTextFile(_ sender: Any?) {
        guard !isSpecialPage else { NSSound.beep(); return }
        let path = uniquePath(in: currentPath, name: L10n.t("newTextName"))
        if FileManager.default.createFile(atPath: path, contents: Data()) {
            load(selecting: [path])
            renameSelected(nil)
        }
    }

    // MARK: Nén và giải nén (dùng bsdtar/zip có sẵn trong macOS)

    /// Chạy công cụ dòng lệnh ở nền, xong thì gọi lại trên luồng chính.
    private func runTool(_ path: String, _ args: [String], cwd: String? = nil, done: @escaping (Bool, String) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            if let cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
            let err = Pipe()
            p.standardError = err
            p.standardOutput = FileHandle.nullDevice
            var ok = false
            var message = ""
            do {
                try p.run()
                p.waitUntilExit()
                ok = p.terminationStatus == 0
                message = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            } catch { message = error.localizedDescription }
            DispatchQueue.main.async { done(ok, message.trimmingCharacters(in: .whitespacesAndNewlines)) }
        }
    }

    private var archiveTarget: FileItem? {
        let t = targetItems
        guard t.count == 1, !t[0].isDirectory, ArchiveSupport.isArchive(t[0].name) else { NSSound.beep(); return nil }
        return t[0]
    }

    /// Giải nén vào thư mục đích; không ghi đè tệp đã có. Tệp có mật khẩu thì hỏi (hoặc lấy từ Chuỗi khóa).
    private func extract(_ item: FileItem, into dest: String, createFolder: Bool, password: String? = nil, triedKeychain: Bool = false) {
        if createFolder && !FileManager.default.fileExists(atPath: dest) {
            do { try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true) }
            catch { showError(error.localizedDescription); return }
        }
        var pw = password
        var fromKeychain = false
        if pw == nil && !triedKeychain, let k = ArchiveKeychain.password(for: item.path) { pw = k; fromKeychain = true }
        showMessage(L10n.f("extracting", item.name))
        DispatchQueue.global(qos: .userInitiated).async {
            let r = ArchiveTool.extract(item.path, to: dest, password: pw)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if r.0 {
                    self.showMessage(L10n.f("extracted", (dest as NSString).lastPathComponent))
                    if dest == self.currentPath { self.refresh(nil) } else if (dest as NSString).deletingLastPathComponent == self.currentPath { self.load(selecting: [dest]) }
                } else if ArchiveTool.needsPassword(r.1) || pw != nil {
                    PasswordPrompt.ask(for: item.path, wrong: pw != nil && !fromKeychain, on: self.view.window) { [weak self] entered, remember in
                        guard let self else { return }
                        guard let entered, !entered.isEmpty else {
                            if createFolder { try? FileManager.default.removeItem(atPath: dest) }
                            self.refresh(nil)
                            return
                        }
                        if remember { ArchiveKeychain.save(entered, for: item.path) }
                        self.extract(item, into: dest, createFolder: createFolder, password: entered, triedKeychain: true)
                    }
                } else {
                    self.showError(L10n.f("archiveBad", item.name) + (r.1.isEmpty ? "" : "\n\n" + r.1))
                    self.refresh(nil)
                }
            }
        }
    }

    /// Giải nén tất cả…: chọn đích, mặc định là thư mục cùng tên tệp nén ở cạnh nó (giống Windows).
    @objc func extractAll(_ sender: Any?) {
        guard let item = archiveTarget, let window = view.window else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: currentPath)
        panel.message = L10n.t("chooseDestination")
        panel.prompt = L10n.t("extract")
        panel.beginSheetModal(for: window) { [weak self] resp in
            guard let self, resp == .OK, let url = panel.url else { return }
            let dest = self.uniquePath(in: url.path, name: ArchiveSupport.baseName(of: item.name))
            self.extract(item, into: dest, createFolder: true)
        }
    }

    @objc func extractHere(_ sender: Any?) {
        guard let item = archiveTarget else { return }
        extract(item, into: (item.path as NSString).deletingLastPathComponent, createFolder: false)
    }

    @objc func extractToFolder(_ sender: Any?) {
        guard let item = archiveTarget else { return }
        let parent = (item.path as NSString).deletingLastPathComponent
        extract(item, into: uniquePath(in: parent, name: ArchiveSupport.baseName(of: item.name)), createFolder: true)
    }

    @objc func testArchive(_ sender: Any?) {
        guard let item = archiveTarget else { return }
        let isZip = item.name.lowercased().hasSuffix(".zip")
        let tool = isZip ? "/usr/bin/unzip" : "/usr/bin/tar"
        let args = isZip ? ["-tq", item.path] : ["-tf", item.path]
        runTool(tool, args) { [weak self] ok, msg in
            guard let self else { return }
            if ok {
                let a = NSAlert()
                a.messageText = L10n.f("archiveOK", item.name)
                a.addButton(withTitle: L10n.t("ok"))
                if let w = self.view.window { a.beginSheetModal(for: w) } else { a.runModal() }
            } else {
                self.showError(L10n.f("archiveBad", item.name) + (msg.isEmpty ? "" : "\n\n" + msg))
            }
        }
    }

    /// Nén thành tệp ZIP / 7z / TAR / TAR.GZ: tên tệp theo mục đầu tiên, đặt cạnh các mục đã chọn (giống Windows).
    @objc func compressAs(_ sender: NSMenuItem) {
        compress(format: sender.representedObject as? String ?? "zip")
    }

    @objc func compressToZip(_ sender: Any?) { compress(format: "zip") }

    private func compress(format: String) {
        let sel = targetItems
        guard let first = sel.first else { NSSound.beep(); return }
        let dir = (first.path as NSString).deletingLastPathComponent
        let base = first.isDirectory ? first.name : (first.name as NSString).deletingPathExtension
        runCompress(sel, name: (uniquePath(in: dir, name: base + "." + format) as NSString).lastPathComponent,
                    format: format, password: nil, encryption: .aes256)
    }

    /// Nén có đặt mật khẩu / Tùy chọn khác…: mở hộp Nén (bản mẫu bảng 25).
    @objc func compressWithPassword(_ sender: Any?) { showCompressDialog(password: true) }
    @objc func compressWithOptions(_ sender: Any?) { showCompressDialog(password: false) }

    private func showCompressDialog(password: Bool) {
        let sel = targetItems
        guard let first = sel.first, let w = view.window else { NSSound.beep(); return }
        let base = first.isDirectory ? first.name : (first.name as NSString).deletingPathExtension
        CompressDialog.run(count: sel.count, defaultName: base, password: password, on: w) { [weak self] c in
            self?.runCompress(sel, name: c.name, format: c.format, password: c.password, encryption: c.encryption)
        }
    }

    private func runCompress(_ sel: [FileItem], name: String, format: String, password: String?, encryption: ZipEncryption) {
        guard let first = sel.first else { return }
        let dir = (first.path as NSString).deletingLastPathComponent
        let dest = uniquePath(in: dir, name: name)
        let names = sel.map(\.name)
        showMessage(L10n.f("compressing", sel.count))
        DispatchQueue.global(qos: .userInitiated).async {
            var ok: Bool, msg: String, used: ZipEncryption? = nil
            switch format {
            case "7z": (ok, msg) = ArchiveTool.run("/usr/bin/tar", ["--format", "7zip", "-cf", dest] + names, cwd: dir)
            case "tar": (ok, msg) = ArchiveTool.run("/usr/bin/tar", ["-cf", dest] + names, cwd: dir)
            case "tar.gz": (ok, msg) = ArchiveTool.run("/usr/bin/tar", ["-czf", dest] + names, cwd: dir)
            default:
                let o = ArchiveTool.createZip(names: names, in: dir, dest: dest, password: password, encryption: encryption)
                ok = o.ok; msg = o.message; used = o.encryption
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if ok {
                    var text = L10n.f("compressed", (dest as NSString).lastPathComponent)
                    if password != nil && encryption == .aes256 && used == .zipCrypto { text += " · " + L10n.t("aesFallback") }
                    self.showMessage(text)
                    self.load(selecting: [dest])
                } else {
                    try? FileManager.default.removeItem(atPath: dest)
                    self.showError(msg)
                }
            }
        }
    }

    @objc func showInfo(_ sender: Any?) {
        let sel = targetItems.map(\.path)
        let paths = sel.isEmpty ? (isSpecialPage ? [] : [currentPath]) : sel
        PropertiesWindowController.show(paths: paths) { [weak self] in self?.refresh(nil) }
    }

    @objc func selectAllItems(_ sender: Any?) { selectIndexes(IndexSet(items.indices)) }

    // MARK: Menu thả của thanh lệnh

    private func popUp(_ menu: NSMenu, from sender: Any?) {
        // Gọi từ menu "Xem thêm" (nút đã bị gom do cửa sổ hẹp): mở menu ngay dưới nút "…".
        guard let v = (sender as? NSView) ?? commandButtons.first(where: { $0.1 == "seeMore" })?.0 else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: v.bounds.height + 4), in: v)
    }

    @objc func showNewMenu(_ sender: Any?) {
        let m = NSMenu()
        let it = NSMenuItem(title: L10n.t("newFolder") + "\tCmd+Shift+N", action: #selector(newFolder(_:)), keyEquivalent: "")
        it.target = self
        m.addItem(it)
        popUp(m, from: sender)
    }

    @objc func showSortMenu(_ sender: Any?) {
        let m = NSMenu()
        for (k, key) in [(SortKey.name, "colName"), (.modified, "colModified"), (.type, "colType"), (.size, "colSize")] {
            let it = NSMenuItem(title: L10n.t(key), action: #selector(sortBy(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = k.rawValue
            it.state = sortKey == k ? .on : .off
            m.addItem(it)
        }
        popUp(m, from: sender)
    }

    @objc func sortBy(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let k = SortKey(rawValue: raw) else { return }
        if sortKey == k { ascending.toggle() } else { sortKey = k; ascending = true }
        table.sortDescriptors = [NSSortDescriptor(key: k.rawValue, ascending: ascending)]
    }

    @objc func showViewMenu(_ sender: Any?) {
        let m = NSMenu()
        for (i, mode) in ViewMode.allCases.enumerated() {
            let it = NSMenuItem(title: L10n.t(mode.titleKey) + "\tCtrl+Shift+\(i + 1)", action: #selector(setViewModeFromMenu(_:)), keyEquivalent: "")
            it.target = self
            it.tag = i
            it.state = viewMode == mode ? .on : .off
            m.addItem(it)
        }
        m.addItem(.separator())
        let c = NSMenuItem(title: L10n.t("compactView"), action: #selector(toggleCompact(_:)), keyEquivalent: "")
        c.target = self
        c.state = compact ? .on : .off
        m.addItem(c)
        let paneItem = NSMenuItem(title: L10n.t("pane"), action: nil, keyEquivalent: "")
        let pm = NSMenu()
        for (key, sel, k, sc) in [("detailsPane", #selector(toggleDetailsPane(_:)), SidePaneKind.details, "Option+Shift+P"),
                                  ("previewPane", #selector(togglePreviewPane(_:)), SidePaneKind.preview, "Option+P")] {
            let it = NSMenuItem(title: L10n.t(key) + "\t" + sc, action: sel, keyEquivalent: "")
            it.target = self
            it.state = sidePane.kind == k ? .on : .off
            pm.addItem(it)
        }
        paneItem.submenu = pm
        m.addItem(paneItem)
        let showItem = NSMenuItem(title: L10n.t("show"), action: nil, keyEquivalent: "")
        let sm = NSMenu()
        let hidden = NSMenuItem(title: L10n.t("hiddenItems"), action: #selector(toggleHidden(_:)), keyEquivalent: "")
        hidden.target = self
        hidden.state = showHidden ? .on : .off
        sm.addItem(hidden)
        showItem.submenu = sm
        m.addItem(showItem)
        popUp(m, from: sender)
    }

    @objc func toggleHidden(_ sender: Any?) {
        showHidden.toggle()
        UserDefaults.standard.set(showHidden, forKey: "MacMfile.showHidden")
        refresh(nil)
    }

    @objc func showMoreMenu(_ sender: Any?) {
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector) {
            let it = NSMenuItem(title: title, action: sel, keyEquivalent: "")
            it.target = self
            m.addItem(it)
        }
        // Các nút thanh lệnh đang bị gom vì cửa sổ hẹp (như Windows 11).
        let hidden = commandBar?.hiddenButtons ?? []
        for b in hidden {
            let it = NSMenuItem(title: b.title, action: b.action, keyEquivalent: "")
            it.target = self
            it.image = b.image
            m.addItem(it)
        }
        if !hidden.isEmpty { m.addItem(.separator()) }
        add(L10n.t("pinQuick") + "\tCmd+Shift+P", #selector(pinSelected(_:)))
        add(L10n.t("selectAll") + "\tCmd+A", #selector(selectAllItems(_:)))
        add(L10n.t("copyPath") + "\tCmd+Shift+C", #selector(copyPath(_:)))
        add(L10n.t("properties") + "\tOption+Enter", #selector(showInfo(_:)))
        m.addItem(.separator())
        add(L10n.t("language"), #selector(toggleLanguage(_:)))
        let opt = NSMenuItem(title: L10n.t("optionsMenu") + "\tCmd+,", action: #selector(AppDelegate.showOptions(_:)), keyEquivalent: "")
        opt.target = NSApp.delegate
        m.addItem(opt)
        popUp(m, from: sender)
    }

    // MARK: Xem nhanh bằng phím cách (Quick Look)

    @objc func quickLook(_ sender: Any?) {
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible { panel.orderOut(nil) } else { panel.makeKeyAndOrderFront(nil) }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = self }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { panel.dataSource = nil }

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { selectedItems.count }
    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! {
        URL(fileURLWithPath: selectedItems[index].path) as NSURL
    }
}

/// Số thứ tự lượt tìm kiếm, khóa bằng NSLock nên luồng nền đọc được mà không phải chờ luồng chính.
final class SearchToken: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var current: Int {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    @discardableResult
    func next() -> Int {
        lock.lock(); defer { lock.unlock() }
        value += 1
        return value
    }
}

/// Đang sửa tên tại chỗ: tắt các lệnh của tab (Thùng rác, Mở, Sao chép tệp…) để phím tắt như Cmd+⌫
/// đi vào ô chữ chứ không tác động lên tệp. Lệnh chữ (cắt, chép, dán, chọn hết) do ô chữ xử lý trước.
extension BrowserViewController: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { !isRenamingInline }
}
