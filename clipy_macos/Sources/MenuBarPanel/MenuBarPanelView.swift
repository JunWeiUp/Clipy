import AppKit
import SwiftUI

struct MenuBarPanelView: View {
    @ObservedObject var model: MenuBarPanelModel
    @ObservedObject var overflow: MenuBarOverflowManager
    @ObservedObject var keepAwake: KeepAwakeManager = .shared
    @EnvironmentObject private var language: AppLanguageObserver
    @State private var showingLastIcon = false
    @State private var refreshingDevices = false
    var activateIcon: (MenuBarOverflowItem) -> Void

    var body: some View {
        let _ = language.revision
        VStack(spacing: 0) {
            if model.page == .home {
                topBar.padding(.bottom, 8)
                overflowStrip.padding(.bottom, 8)
                tabs.padding(.bottom, 8)
            } else {
                detailHeader.padding(.bottom, 8)
            }
            // The builder emits a detail header AND its body. Frame the stack,
            // not each emitted child, or the header consumes half the free height.
            VStack(spacing: 0) {
                content
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if model.page == .home {
                Divider()
                footer.padding(.vertical, 9)
            }
        }
        .padding(.horizontal, 14).padding(.top, 14)
        .padding(.bottom, model.page == .home ? 0 : 10)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: AppCornerRadius.large))
        .overlay(RoundedRectangle(cornerRadius: AppCornerRadius.large).strokeBorder(Color.primary.opacity(0.10)))
        .overlay(alignment: .bottom) {
            if let notice = model.notice {
                Text(notice).font(AppFont.secondary).padding(10)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    .padding(.horizontal, 20).padding(.bottom, 65)
                    .allowsHitTesting(false)
            }
        }
        .font(AppFont.body).tint(AppColor.accent)
    }
    private var topBar: some View {
        HStack(spacing: 10) {
            search.frame(maxWidth: .infinity)
            iconButton(model.pinned ? .panelUnpin : .panelPin, symbol: model.pinned ? "pin.fill" : "pin") { model.pinned.toggle() }
                .foregroundStyle(model.pinned ? AppColor.accent : Color.primary)
            iconButton(.preferences, symbol: "gearshape") { model.onAction?(.preferences) }
        }
    }
    private var detailHeader: some View {
        HStack(spacing: 10) {
            Button { model.navigate(.home) } label: {
                Label(L10n.t(.panelBack), systemImage: "chevron.left")
                    .font(AppFont.secondary).frame(height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).foregroundStyle(AppColor.accent)
            Text(pageTitle).font(AppFont.section).lineLimit(1)
            Spacer(minLength: 0)
            iconButton(model.pinned ? .panelUnpin : .panelPin, symbol: model.pinned ? "pin.fill" : "pin") { model.pinned.toggle() }
            iconButton(.preferences, symbol: "gearshape") { model.onAction?(.preferences) }
        }.frame(height: 34)
    }
    private var search: some View {
        HStack(spacing: 9) {
            Image(systemName: "magnifyingglass").font(.system(size: 15))
            MenuBarPanelSearchField(model: model)
            if model.isSearching { iconButton(.clear, symbol: "xmark.circle.fill") { model.query = "" } }
            else { Text("⌘ F").font(AppFont.secondary).foregroundStyle(.secondary).padding(4).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4)) }
        }.padding(.horizontal, 11).frame(height: 38)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.10)))
    }
    private var overflowStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(L10n.t(.overflowTitle)).font(AppFont.caption).foregroundStyle(.secondary)
                Spacer()
                if overflow.status == .loading || overflow.status == .activating { ProgressView().controlSize(.small) }
            }
            if !overflow.items.isEmpty && overflow.enabled {
                ScrollViewReader { proxy in
                    HStack(spacing: 5) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 11) {
                                ForEach(overflow.items, id: \.id) { item in
                                    Button { activateIcon(item) } label: {
                                        HStack(spacing: 6) {
                                            if let image = item.image { Image(nsImage: image).resizable().scaledToFit().frame(width: 25, height: 25) }
                                            else { Image(systemName: "app.dashed").font(.system(size: 22)).frame(width: 25, height: 25) }
                                            Text(item.title).lineLimit(1).frame(maxWidth: 108, alignment: .leading)
                                        }.padding(.vertical, 2).contentShape(Rectangle())
                                    }.buttonStyle(.plain).disabled(!item.canPress || overflow.status == .activating)
                                        .help(item.title + "\n" + L10n.t(item.canPress ? .overflowClickHint : .overflowUnavailable))
                                        .id(item.id)
                                }
                            }
                        }
                        .overlay(alignment: .trailing) {
                            if overflow.items.count > 3 && !showingLastIcon {
                                LinearGradient(colors: [.clear, Color(nsColor: .windowBackgroundColor)],
                                               startPoint: .leading, endPoint: .trailing)
                                    .frame(width: 16).allowsHitTesting(false)
                            }
                        }
                        if overflow.items.count > 3 {
                            Button {
                                let target = showingLastIcon ? overflow.items.first?.id : overflow.items.last?.id
                                if let target {
                                    withAnimation(.easeOut(duration: 0.18)) {
                                        proxy.scrollTo(target, anchor: showingLastIcon ? .leading : .trailing)
                                    }
                                    showingLastIcon.toggle()
                                }
                            } label: {
                                Image(systemName: showingLastIcon ? "chevron.left" : "chevron.right")
                                    .font(AppFont.caption).frame(width: 24, height: 30)
                                    .contentShape(Rectangle())
                                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                            }.buttonStyle(.plain)
                                .help(L10n.t(showingLastIcon ? .overflowEarlierIcons : .overflowMoreIcons))
                                .accessibilityLabel(L10n.t(showingLastIcon ? .overflowEarlierIcons : .overflowMoreIcons))
                        }
                    }
                }.onChange(of: overflow.items.count) { _ in showingLastIcon = false }
                if overflow.status == .failed || overflow.status == .unconfirmed {
                    Text(L10n.t(overflow.status.messageKey)).font(AppFont.caption).foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 6) {
                    Text(L10n.t(overflow.status == .ready ? .overflowEmpty : overflow.status.messageKey))
                        .font(AppFont.secondary).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 4)
                    if !overflow.enabled { Button(L10n.t(.panelEnable)) { overflow.setEnabled(true) }.buttonStyle(.link) }
                    else if overflow.status == .needsPermission { Button(L10n.t(.overflowGrant)) { model.onAction?(.permission) }.buttonStyle(.link) }
                }.frame(minHeight: 21)
            }
        }.padding(10)
            .background(Color.primary.opacity(0.015), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.primary.opacity(0.08)))
    }
    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(MenuBarPanelModel.Tab.allCases, id: \.self) { tab in
                Button { model.selectTab(tab) } label: {
                    Text(tab == .devices ? L10n.format(.panelDeviceCount, model.devices.count) : tab.title).frame(maxWidth: .infinity).frame(height: 32)
                        .contentShape(Rectangle())
                        .background(model.page == .home && model.tab == tab ? Color(nsColor: .controlBackgroundColor) : .clear, in: RoundedRectangle(cornerRadius: 7))
                        .foregroundStyle(model.page == .home && model.tab == tab ? AppColor.accent : .primary)
                }.buttonStyle(.plain).accessibilityAddTraits(model.page == .home && model.tab == tab ? [.isSelected] : [])
            }
        }.padding(3).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }
    @ViewBuilder private var content: some View {
        switch model.page {
        case .home:
            if model.isSearching { searchResults }
            else {
                switch model.tab {
                case .clipboard: historyContent
                case .snippets: snippetsContent
                case .devices: devicesContent
                case .tools: toolsContent
                }
            }
        case .capture: captureContent
        case .notifications: notificationsContent
        }
    }
    private var pageTitle: String {
        switch model.page {
        case .capture: return L10n.t(.panelCapture)
        case .notifications: return L10n.t(.notificationSync)
        case .home: return model.tab.title
        }
    }
    private var historyContent: some View {
        VStack(spacing: 4) {
            HStack(spacing: 8) {
                ForEach(HistoryTypeFilter.allCases) { filter in
                    pill(L10n.t(filter.labelKey), selected: model.filter == filter) { model.filter = filter }
                }
                Spacer(minLength: 0)
            }.padding(.bottom, 4)
            historyList
            actionLink(.panelAllHistory) { model.onAction?(.search(model.query)) }
        }
    }
    private var historyList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.loading { ProgressView().padding(30).frame(maxWidth: .infinity) }
                else if model.history.isEmpty { empty(.noHistory, hint: .panelNoHistoryHint, symbol: "clipboard") }
                else {
                    LazyVStack(spacing: 0) {
                        ForEach(model.history) { entry in historyRow(entry) }
                    }
                }
            }.onChange(of: model.selectedID) { id in if let id { proxy.scrollTo(id) } }
        }
    }
    private func historyRow(_ entry: HistoryEntry) -> some View {
        MenuBarPanelHistoryRow(entry: entry, selected: model.selectedID == "h:" + entry.id,
                              use: { model.onHistory?(entry, .use) }, copy: { model.onHistory?(entry, .copy) })
            .id("h:" + entry.id)
            .onHover { if $0 { model.selectedID = "h:" + entry.id } }
            .contextMenu {
                Button(L10n.t(.panelUse)) { model.onHistory?(entry, .use) }
                Button(L10n.t(.copyContent)) { model.onHistory?(entry, .copy) }
                if entry.item.isFile {
                    Button(L10n.t(.pasteFileName)) { model.onHistory?(entry, .fileNames) }
                    Button(L10n.t(.showInFinder)) { model.onHistory?(entry, .reveal) }
                } else {
                    switch entry.item {
                    case .html, .rtf: Button(L10n.t(.pastePlainText)) { model.onHistory?(entry, .plainText) }
                    default: EmptyView()
                    }
                }
            }
    }
    private var snippetsContent: some View {
        VStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    pill(L10n.t(.historyFilterAll), selected: model.folderID == nil) { model.folderID = nil }
                    ForEach(model.folders) { folder in
                        pill(folder.title, selected: model.folderID == folder.id) { model.folderID = folder.id }
                    }
                }
            }.fixedSize(horizontal: false, vertical: true)
            quickPasswordRow
            if let lastDevice = model.lastSentDevice {
                quickSendToLastDeviceRow(lastDevice)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    if model.visibleSnippets.isEmpty { empty(.noSnippets, hint: .panelManageSnippets, symbol: "square.on.square") }
                    else { LazyVStack(spacing: 0) { ForEach(model.visibleSnippets) { snippetRow($0) } } }
                }.onChange(of: model.selectedID) { id in if let id { proxy.scrollTo(id) } }
            }
            actionLink(.panelManageSnippets) { model.onAction?(.snippets) }
        }
    }
    private var quickPasswordRow: some View {
        let summary = model.passwordOptions.summary(chinese: PreferencesManager.shared.appLanguage == .zh)
        return HStack(spacing: 8) {
            Button { model.onQuickPassword?(.use) } label: {
                HStack(spacing: 10) {
                    Image(systemName: "key.horizontal")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AppColor.accent)
                        .frame(width: 26, height: 26)
                        .background(AppColor.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L10n.t(.quickRandomPassword))
                            .font(.system(size: 13, weight: .semibold))
                            .lineLimit(1)
                        Text(summary)
                            .font(AppFont.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 8)
                .padding(.leading, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.format(.quickRandomPasswordHint, summary))
            .accessibilityLabel(L10n.t(.quickRandomPassword))
            .accessibilityValue(summary)

            Button { model.onQuickPassword?(.copy) } label: {
                Text(L10n.t(.panelCopy))
                    .font(AppFont.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .background(Color(nsColor: .textBackgroundColor), in: Capsule())
            }
            .buttonStyle(.plain)
            .foregroundStyle(AppColor.accent)
            .help(L10n.t(.copyContent))

            Button { model.onAction?(.password) } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L10n.t(.quickRandomPasswordSettings))
            .accessibilityLabel(L10n.t(.quickRandomPasswordSettings))
            .padding(.trailing, 8)
        }
        .background(AppColor.accent.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(AppColor.accent.opacity(0.20), lineWidth: 0.5))
        .contextMenu {
            Button(L10n.t(.panelUse)) { model.onQuickPassword?(.use) }
            Button(L10n.t(.copyContent)) { model.onQuickPassword?(.copy) }
            Divider()
            Button(L10n.t(.quickRandomPasswordSettings)) { model.onAction?(.password) }
        }
    }
    private func quickSendToLastDeviceRow(_ device: LastSentDevice) -> some View {
        let subtitle = model.quickSendSummary ?? L10n.t(.quickSendDefaultHint)
        let title = L10n.format(.quickSendToLastDevice, device.displayName)
        let green = Color(red: 0.06, green: 0.73, blue: 0.51)
        return Button { model.onQuickSendToLastDevice?() } label: {
            HStack(spacing: 10) {
                Image(systemName: "paperplane.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(green)
                    .frame(width: 26, height: 26)
                    .background(green.opacity(0.14), in: RoundedRectangle(cornerRadius: 7))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(AppFont.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text(L10n.t(.quickSendDirectBadge))
                    .font(AppFont.caption)
                    .foregroundStyle(green)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color(nsColor: .textBackgroundColor), in: Capsule())
            }
            .padding(.vertical, 8)
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(green.opacity(0.08), in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(green.opacity(0.24), lineWidth: 0.5))
        .help(subtitle)
        .accessibilityLabel(title)
        .accessibilityValue(subtitle)
    }
    private func snippetRow(_ snippet: Snippet) -> some View {
        Button { model.onSnippet?(snippet.id) } label: {
            HStack(spacing: 11) {
                Image(systemName: "text.alignleft").font(.system(size: 16, weight: .light)).foregroundStyle(.tertiary)
                VStack(alignment: .leading, spacing: 5) {
                    Text(snippet.title).lineLimit(1)
                    Text(snippet.content).font(AppFont.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 3)
                if let shortcut = snippet.shortcut { Text(shortcut.displayString).font(AppFont.caption).foregroundStyle(.secondary) }
            }.padding(11).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                .background(model.selectedID == "s:" + snippet.id.uuidString ? AppColor.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
        }.buttonStyle(.plain).id("s:" + snippet.id.uuidString)
            .onHover { if $0 { model.selectedID = "s:" + snippet.id.uuidString } }
    }
    private var searchResults: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if model.loading { ProgressView().padding().frame(maxWidth: .infinity) }
                        ForEach(model.history) { historyRow($0) }
                        ForEach(model.visibleSnippets) { snippetRow($0) }
                        toolList
                        if !model.loading && model.history.isEmpty && model.visibleSnippets.isEmpty && model.matchingTools.isEmpty {
                            empty(.panelEmptySearch, hint: .panelEmptyHint, symbol: "magnifyingglass")
                        }
                    }
                }.onChange(of: model.selectedID) { id in if let id { proxy.scrollTo(id) } }
            }
            actionLink(.panelAllHistory) { model.onAction?(.search(model.query)) }
        }
    }
    private var toolsContent: some View {
        MenuBarPanelToolsView(model: model)
    }
    private var toolList: some View {
        VStack(spacing: 0) {
            ForEach(model.visibleTools, id: \.rawValue) { tool in
                toolRow(tool.title, detail: tool.hint,
                        symbol: tool == .keepAwake ? KeepAwakeFormat.symbol(keepAwake) : tool.symbol,
                        status: tool == .keepAwake ? KeepAwakeFormat.panelStatus(keepAwake) : nil,
                        active: tool == .keepAwake && keepAwake.isEnabled) { model.useTool(tool) }
                    .id("t:" + tool.rawValue)
                    .background(model.selectedID == "t:" + tool.rawValue ? AppColor.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .onHover { if $0 { model.selectedID = "t:" + tool.rawValue } }
            }
        }
    }
    private var captureContent: some View {
        ScrollView {
            VStack(spacing: 0) {
                toolRow(.screenshotRegion, detail: nil, symbol: "viewfinder") { model.onAction?(.region) }
                toolRow(.screenshotWindow, detail: nil, symbol: "macwindow") { model.onAction?(.window) }
                toolRow(.screenshotFullscreen, detail: nil, symbol: "rectangle.inset.filled") { model.onAction?(.fullscreen) }
                Text(L10n.t(.panelCaptureHint)).font(AppFont.secondary).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                actionLink(.screenshotPreferences) { model.onAction?(.screenshotSettings) }
            }
        }
    }
    private var devicesContent: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Text(L10n.t(.panelDevices)).font(AppFont.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button(action: refreshDevices) {
                    HStack(spacing: 5) {
                        if refreshingDevices { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(L10n.t(refreshingDevices ? .refreshingDevices : .refreshDevices))
                    }.font(AppFont.secondary)
                }.buttonStyle(.bordered).controlSize(.small).disabled(refreshingDevices)
            }.padding(.bottom, 4)
            ScrollView {
                VStack(spacing: 0) {
                    if model.devices.isEmpty { empty(.noDevicesFound, hint: .panelSyncHint, symbol: "network") }
                    else {
                        LazyVStack(spacing: 0) {
                            ForEach(model.devices, id: \.peerId) { device in
                                HStack(spacing: 10) {
                                    Image(systemName: "display").font(.system(size: 18, weight: .light)).foregroundStyle(.tertiary).frame(width: 24)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(device.displayName).lineLimit(2)
                                        Text(device.connectionDescription)
                                            .font(AppFont.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .help(device.connectionDescription)
                                    }
                                    Spacer()
                                    Button(L10n.t(.panelSendText)) { model.onAction?(.sendText(device.peerId)) }
                                        .buttonStyle(.bordered).controlSize(.small).fixedSize()
                                    Button(L10n.t(.panelSendFile)) { model.onAction?(.sendFile(device.peerId)) }
                                        .buttonStyle(.bordered).controlSize(.small).fixedSize()
                                }.padding(.vertical, 10)
                                Divider()
                            }
                        }
                    }
                    actionLink(.panelSyncSettings) { model.onAction?(.syncSettings) }
                }
            }
        }
    }
    /// Same user refresh as the menu and settings: prune ghosts + full /24 scan.
    private func refreshDevices() {
        guard !refreshingDevices else { return }
        refreshingDevices = true
        SyncManager.shared.refreshDiscovery(pruneCache: true, scanFullSubnet: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { refreshingDevices = false }
    }
    private var notificationsContent: some View {
        VStack(spacing: 0) {
            ScrollView {
                if model.notifications.isEmpty { empty(.noNotifications, hint: nil, symbol: "bell") }
                else {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(model.notifications) { notification in
                            VStack(alignment: .leading, spacing: 6) {
                                Text(notification.appName).font(AppFont.caption).foregroundStyle(.secondary)
                                Text(notification.title).font(.system(size: 13, weight: .medium))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(notification.body).font(AppFont.secondary).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }.padding(.vertical, 9).frame(maxWidth: .infinity, alignment: .leading)
                            Divider()
                        }
                    }
                }
            }
            actionLink(.panelAllNotifications) { model.onAction?(.notifications) }
        }
    }
    /// 保持唤醒胶囊：点按=按上次时长开关；⌄=时长/模式快捷菜单。剩余时间 15s 刷新，仅面板可见时存在。
    private var keepAwakeControl: some View {
        let on = keepAwake.isEnabled
        return TimelineView(.periodic(from: .now, by: 15)) { _ in
            let statusText = KeepAwakeFormat.panelStatus(keepAwake)
            let helpText = KeepAwakeFormat.help(keepAwake)
            HStack(spacing: 0) {
                Button { model.useTool(.keepAwake) } label: {
                    HStack(spacing: 6) {
                        Image(systemName: KeepAwakeFormat.symbol(keepAwake))
                        Text(L10n.t(.keepAwakeTitle))
                        Text(statusText)
                            .font(AppFont.caption.monospacedDigit()).foregroundStyle(on ? AppColor.accent : .secondary)
                    }.font(AppFont.secondary).lineLimit(1).padding(.leading, 8).padding(.trailing, 4)
                        .frame(height: 32).contentShape(Rectangle())
                }.buttonStyle(.plain).help(helpText)
                    .accessibilityLabel(L10n.t(.keepAwakeTitle))
                    .accessibilityValue(statusText)
                    .accessibilityAddTraits(on ? [.isSelected] : [])
                Menu {
                    keepAwakeMenuItems
                } label: {
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .tint(on ? AppColor.accent : Color.secondary)
                .frame(width: 20, height: 32)
                .accessibilityLabel(KeepAwakeFormat.t("保持唤醒时长与模式", "Keep Awake duration and mode"))
            }
            .foregroundStyle(on ? AppColor.accent : Color.primary)
            .background(on ? AppColor.accent.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    @ViewBuilder private var keepAwakeMenuItems: some View {
        let t = KeepAwakeFormat.t
        Button(keepAwake.isEnabled ? t("关闭保持唤醒", "Turn Off Keep Awake") : t("开启保持唤醒", "Turn On Keep Awake")) {
            model.useTool(.keepAwake)
        }
        Divider()
        Section(t("时长", "Duration")) {
            ForEach(KeepAwakeSettings.durationPresets, id: \.self) { minutes in
                Button {
                    if !keepAwake.start(minutes: minutes) { model.notice = L10n.t(.keepAwakeFailed) }
                } label: {
                    if keepAwake.activePresetMinutes == minutes {
                        Label(KeepAwakeFormat.duration(minutes: minutes), systemImage: "checkmark")
                    } else {
                        Text(KeepAwakeFormat.duration(minutes: minutes))
                    }
                }
            }
            if keepAwake.endDate != nil {
                Button(t("延长 1 小时", "Extend 1 Hour")) { keepAwake.extend(by: 3600) }
            }
        }
        Divider()
        Section(t("模式", "Mode")) {
            Picker(t("模式", "Mode"), selection: Binding(get: { keepAwake.settings.mode }, set: { keepAwake.setMode($0) })) {
                Text(t("保持系统唤醒（可灭屏锁屏）", "Keep System Awake (display can sleep)")).tag(KeepAwakeMode.system)
                Text(t("屏幕保持常亮", "Keep Display On")).tag(KeepAwakeMode.display)
            }.pickerStyle(.inline).labelsHidden()
        }
        Divider()
        Button(t("更多设置…", "More Settings…")) { model.onAction?(.keepAwakeSettings) }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            keepAwakeControl
            Divider().frame(height: 17)
            Button { model.navigate(.notifications) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "bell")
                    Text(L10n.t(.panelNotificationsShort))
                    if model.notificationCount > 0 {
                        Text(model.notificationCount > 99 ? "99+" : "\(model.notificationCount)")
                            .font(AppFont.caption).foregroundStyle(AppColor.accent)
                    }
                }.font(AppFont.secondary).lineLimit(1).frame(height: 32).contentShape(Rectangle())
            }.buttonStyle(.plain).help(L10n.t(.notificationSync))
            Spacer(minLength: 0)
            Text("v" + AppVersion.displayString).font(.system(size: 10)).foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.8)
                .accessibilityLabel(L10n.t(.settingsVersion) + " " + AppVersion.displayString)
        }
    }
    private func iconButton(_ key: L10nKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 17)).frame(width: 28, height: 28).contentShape(Rectangle()) }.buttonStyle(.plain).help(L10n.t(key)).accessibilityLabel(L10n.t(key))
    }
    private func pill(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).font(AppFont.secondary).lineLimit(1).padding(.horizontal, 11).padding(.vertical, 5).contentShape(Rectangle()).background(selected ? AppColor.accent.opacity(0.13) : Color.primary.opacity(0.045), in: Capsule()).foregroundStyle(selected ? AppColor.accent : .secondary) }.buttonStyle(.plain).accessibilityAddTraits(selected ? [.isSelected] : [])
    }
    private func toolRow(_ title: L10nKey, detail: L10nKey?, symbol: String,
                         status: String? = nil, active: Bool = false,
                         action: @escaping () -> Void) -> some View {
        VStack(spacing: 0) {
            Button(action: action) {
                HStack(spacing: 12) {
                    Image(systemName: symbol).font(.system(size: 20)).frame(width: 25)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L10n.t(title))
                        if let detail { Text(L10n.t(detail)).font(AppFont.caption).foregroundStyle(.secondary).lineLimit(2) }
                    }
                    Spacer()
                    if let status {
                        Text(status).font(AppFont.caption.monospacedDigit())
                            .foregroundStyle(active ? AppColor.accent : Color.secondary)
                            .lineLimit(1)
                    } else {
                        Image(systemName: "chevron.right").font(AppFont.caption).foregroundStyle(.secondary)
                    }
                }.padding(.horizontal, 8).padding(.vertical, 10).frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.buttonStyle(.plain).accessibilityValue(status ?? "")
            Divider()
        }
    }
    private func actionLink(_ key: L10nKey, action: @escaping () -> Void) -> some View {
        Button(action: action) { HStack(spacing: 5) { Text(L10n.t(key)); Image(systemName: "chevron.right").font(.system(size: 10)) }.font(AppFont.secondary).frame(maxWidth: .infinity).frame(height: 33).contentShape(Rectangle()) }.buttonStyle(.plain).foregroundStyle(AppColor.accent)
    }
    private func empty(_ title: L10nKey, hint: L10nKey?, symbol: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 26, weight: .light)).foregroundStyle(.secondary)
            Text(L10n.t(title))
            if let hint { Text(L10n.t(hint)).font(AppFont.secondary).foregroundStyle(.secondary).multilineTextAlignment(.center) }
        }.padding(18).frame(maxWidth: .infinity, minHeight: 125)
    }
}

private struct MenuBarPanelHistoryRow: View {
    let entry: HistoryEntry
    let selected: Bool
    let use: () -> Void
    let copy: () -> Void
    @StateObject private var thumbnail = MenuBarPanelThumbnail()
    private var symbol: String {
        switch entry.item {
        case .image: return "photo"
        case .files: return "doc"
        case .html: return "chevron.left.forwardslash.chevron.right"
        case .rtf: return "doc.text"
        case .pdf: return "doc.text"
        case .text: return entry.isPinned ? "pin" : "text.alignleft"
        }
    }
    var body: some View {
        HStack(spacing: 6) {
            Button(action: use) {
                HStack(spacing: 10) {
                    if let image = thumbnail.image { Image(nsImage: image).resizable().scaledToFit().frame(width: 42, height: 30) }
                    else { Image(systemName: symbol).font(.system(size: 16, weight: .light)).foregroundStyle(.tertiary).frame(width: 24) }
                    Text(entry.listDisplayTitle).lineLimit(1).truncationMode(.tail).frame(maxWidth: .infinity, alignment: .leading)
                    VStack(alignment: .trailing, spacing: 3) {
                        if let source = entry.sourceApp { Text(source).lineLimit(1) }
                        Text(RelativeTimeFormatter.string(from: entry.date)).lineLimit(1)
                    }.font(AppFont.caption).foregroundStyle(.secondary).frame(maxWidth: 76, alignment: .trailing)
                }.frame(maxWidth: .infinity, minHeight: 43).contentShape(Rectangle())
            }.buttonStyle(.plain).help(entry.item.fileURLs?.map(\.path).joined(separator: "\n") ?? entry.listDisplayTitle)
            if selected {
                Button(action: copy) { Text(L10n.t(.panelCopy)).font(AppFont.secondary).padding(.horizontal, 10).padding(.vertical, 4).contentShape(Rectangle()).background(Color(nsColor: .textBackgroundColor), in: Capsule()) }.buttonStyle(.plain).foregroundStyle(AppColor.accent)
            }
        }.padding(.horizontal, 8)
            .background(selected ? AppColor.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .bottom) { if !selected { Divider() } }
            .onAppear {
                if case .image(let path) = entry.item { thumbnail.load(path) }
            }
            .onDisappear { thumbnail.cancel() }
    }
}

private final class MenuBarPanelThumbnail: ObservableObject {
    @Published var image: NSImage?
    private var revision = 0
    func load(_ path: String) {
        revision += 1
        let ticket = revision
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let image = HistoryThumbnailCache.thumbnail(for: path, size: NSSize(width: 92, height: 68))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.revision == ticket else { return }
                self.image = image
            }
        }
    }
    func cancel() { revision += 1; image = nil }
}

/// AppKit field delegates navigation only after the input method has finished composition.
private struct MenuBarPanelSearchField: NSViewRepresentable {
    @ObservedObject var model: MenuBarPanelModel
    func makeCoordinator() -> Coordinator { Coordinator(model) }
    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.isBordered = false; field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 14)
        field.cell?.usesSingleLineMode = true
        (field.cell as? NSSearchFieldCell)?.searchButtonCell = nil
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell = nil
        field.setAccessibilityLabel(L10n.t(.panelSearch))
        return field
    }
    func updateNSView(_ field: NSSearchField, context: Context) {
        field.placeholderAttributedString = NSAttributedString(string: L10n.t(.panelSearch), attributes: AppFont.textAttributes(size: 14, color: .secondaryLabelColor))
        field.setAccessibilityLabel(L10n.t(.panelSearch))
        let composing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if !composing && field.stringValue != model.query { field.stringValue = model.query }
        if context.coordinator.focusRequest != model.focusRequest {
            context.coordinator.focusRequest = model.focusRequest
            DispatchQueue.main.async { [weak field] in
                guard let field, field.window?.isVisible == true else { return }
                field.window?.makeFirstResponder(field)
            }
        }
    }
    final class Coordinator: NSObject, NSSearchFieldDelegate {
        let model: MenuBarPanelModel
        var focusRequest = 0
        init(_ model: MenuBarPanelModel) { self.model = model }
        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField,
                  (field.currentEditor() as? NSTextView)?.hasMarkedText() != true else { return }
            if model.page != .home { model.page = .home }
            model.query = field.stringValue
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveDown(_:)): model.moveSelection(1); return true
            case #selector(NSResponder.moveUp(_:)): model.moveSelection(-1); return true
            case #selector(NSResponder.insertNewline(_:)): model.useSelection(); return true
            default: return false
            }
        }
    }
}
