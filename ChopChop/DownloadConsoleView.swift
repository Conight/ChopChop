import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DownloadConsoleView: View {
    var supportNavigation: AppSupportNavigation?
    var updates: AppUpdateCoordinator?
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @StateObject private var commandSearch = CommandSearchPresentation()
    @ObservedObject var inputCoordinator: DownloadInputCoordinator
    @ObservedObject var inputPresentation: DownloadInputPresentation
    @Environment(DownloadStore.self) private var store
    @Environment(\.controlActiveState) private var controlActiveState
    @State private var presentedAlert: UserFacingAlert?
    @State private var sidebarSelection: SidebarDestination?
    @State private var isAddPanelPresented = false
    @State private var windowID = UUID()
    @State private var isDropTargeted = false
    @State private var suppressRemovalConfirmationAfterChoice = false
    @StateObject private var detailsPresentation = TaskDetailsPresentation()
    @FocusState private var downloadSearchFocused: Bool

    init(inputCoordinator: DownloadInputCoordinator, presentation: TaskDetailsPresentation = TaskDetailsPresentation(), updates: AppUpdateCoordinator? = nil, supportNavigation: AppSupportNavigation? = nil, inputPresentation: DownloadInputPresentation = DownloadInputPresentation()) {
        self.supportNavigation = supportNavigation
        self.updates = updates
        self.inputPresentation = inputPresentation
        _inputCoordinator = ObservedObject(wrappedValue: inputCoordinator)
        _detailsPresentation = StateObject(wrappedValue: presentation)
    }

    private var removalDialogBinding: Binding<Bool> {
        Binding(
            get: { store.removalRequest != nil },
            set: { isPresented in
                if !isPresented {
                    store.cancelRemoval()
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            DownloadSidebar(selection: $sidebarSelection, updates: updates)
                .desktopControls()
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: 240, ideal: 264, max: 320)
        } detail: {
            // Selection and the separate details panel never resize the task list.
            GeometryReader { available in
                VStack(spacing: 0) {
                    DownloadCanvas(destination: currentDestination, onPaste: pasteClipboardIntoDraft,
                                   onOpenFile: openDownloadFile, showDetails: presentDetails, toggleDetails: toggleDetails)
                        .environmentObject(detailsPresentation)
                    if showsStatusBar { DownloadStatusBar() }
                }
                .desktopControls()
                .frame(width: available.size.width, height: available.size.height)
            }
            .navigationTitle(currentDestination.localizedTitle)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        scheduleAddDownloadPanelPresentation()
                    } label: {
                        Label(String(localized: "Add"), systemImage: "plus")
                    }
                    .labelStyle(.iconOnly)
                    .help(String(localized: "Add Download"))
                    .accessibilityIdentifier("toolbar-add-button")
                    .disabled(!inputPresentation.canPresent(in: store))

                    Button {
                        pasteClipboardIntoDraft()
                    } label: {
                        Label(String(localized: "Paste"), systemImage: "doc.on.clipboard")
                    }
                    .labelStyle(.iconOnly)
                    .help(String(localized: "Paste Download Link"))
                    .accessibilityIdentifier("toolbar-paste-button")
                    .disabled(!inputPresentation.canPresent(in: store))

                }

                ToolbarSpacer(.fixed, placement: .primaryAction)

                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(String(localized: "Search Commands…"), systemImage: "magnifyingglass") { presentCommandSearch() }
                        Divider()
                        ForEach([DownloadAction.refresh, .pauseAll, .forcePauseAll, .resumeAll, .clearFinished]) { action in
                            DownloadActionButton(action: action, context: commandContext)
                        }
                        Divider()
                        DownloadActionButton(action: .engineSettings, context: commandContext)
                    } label: {
                        Label(String(localized: "More"), systemImage: "ellipsis")
                    }
                    .labelStyle(.iconOnly)
                    .menuIndicator(.hidden)
                    .help(String(localized: "More Actions"))
                }
                ToolbarItem(placement: .primaryAction) {
                    Toggle(isOn: Binding(get: { detailsPresentation.isPresented }, set: { _ in toggleDetails() })) {
                        Label(String(localized: "Details"), systemImage: "info.circle")
                    }
                    .toggleStyle(.button)
                    .disabled(store.selectedTaskRow == nil)
                    .help(detailsPresentation.isPresented ? String(localized: "Hide Details") : String(localized: "Show Details"))
                    .accessibilityIdentifier("toolbar-inspector-button")
                }
            }
            .searchable(text: Bindable(store).searchQuery, placement: .toolbar, prompt: String(localized: "Search downloads"))
            .searchFocused($downloadSearchFocused)
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(isPresented: $isAddPanelPresented, onDismiss: finishAddDownloadPanel) {
            AddDownloadPanel(mediaCoordinator: store.mediaDownloads, onDismiss: dismissAddDownloadPanel)
                .environment(store)
        }
        .onDrop(of: [.fileURL, .url, .plainText], isTargeted: $isDropTargeted) { providers in
            store.importDroppedItems(providers)
            return !providers.isEmpty
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(6).allowsHitTesting(false).accessibilityHidden(true)
            }
        }
        .background(DownloadWindowIdentity())
        .background(TaskDetailsWindowAnchor(presentation: detailsPresentation))
        .frame(minWidth: 900, minHeight: 600)
        .focusedSceneValue(\.downloadWindowActions, windowActions)
        .onChange(of: store.selectedTaskRow?.id, initial: true) { _, id in
            detailsPresentation.selectionChanged(to: id)
        }
        .onAppear {
            if sidebarSelection == nil {
                sidebarSelection = store.selectedDestination
            }
            store.publishStartupAlerts()
            schedulePendingImport()
        }
        .onChange(of: sidebarSelection) { _, destination in
            guard let destination else { return }
            Task { @MainActor in
                guard store.selectedDestination != destination else { return }
                store.selectedDestination = destination
            }
        }
        .onReceive(store.userAlerts) { alert in
            guard controlActiveState == .key || detailsPresentation.panel?.isKeyWindow == true,
                  !isAddPanelPresented else { return }
            guard store.claimAlert(alert) else { return }
            commandSearch.dismiss(returnFocus: false)
            detailsPresentation.dismiss()
            presentedAlert = alert
        }
        .onReceive(inputCoordinator.$revision) { _ in
            commandSearch.dismiss(returnFocus: false)
            detailsPresentation.dismiss()
            schedulePendingImport()
        }
        .onChange(of: store.engineSetupState) { _, _ in schedulePendingImport() }
        .onChange(of: controlActiveState) { _, _ in schedulePendingImport() }
        .onChange(of: store.selectedDestination) { _, destination in sidebarSelection = destination }
        .onDisappear {
            commandSearch.dismiss(returnFocus: false)
            detailsPresentation.dismiss(returnFocus: false)
            guard inputCoordinator.owner == windowID else { return }
            Task { @MainActor in
                await store.cancelBitTorrentFileSelection()
                await store.cancelMediaSelection()
                store.finishDownloadPanel(owner: windowID)
            }
        }
        .onChange(of: store.removalRequest?.id) { _, requestID in
            if requestID != nil {
                detailsPresentation.dismiss()
                suppressRemovalConfirmationAfterChoice = false
            }
            else { schedulePendingImport() }
        }
        .onChange(of: presentedAlert?.id) { _, id in
            if id == nil { schedulePendingImport() }
        }
        .confirmationDialog(
            String(localized: "Remove Download?"),
            isPresented: removalDialogBinding,
            titleVisibility: .visible,
            presenting: store.removalRequest
        ) { request in
            Button(String(localized: "Remove from List"), role: .destructive) {
                runStoreTask {
                    await store.confirmRemoval(
                        request,
                        includingFiles: false,
                        suppressFutureConfirmation: suppressRemovalConfirmationAfterChoice
                    )
                }
            }
            Button(String(localized: "Move Files to Trash and Remove"), role: .destructive) {
                runStoreTask {
                    await store.confirmRemoval(
                        request,
                        includingFiles: true,
                        suppressFutureConfirmation: suppressRemovalConfirmationAfterChoice
                    )
                }
            }
            .disabled(!request.canTrashFiles)
            Button(String(localized: "Cancel"), role: .cancel) {
                suppressRemovalConfirmationAfterChoice = false
                store.cancelRemoval(request)
            }
        } message: { request in
            Text(request.message)
        }
        .dialogIcon(Image(systemName: "trash"))
        .dialogSeverity(.standard)
        .dialogSuppressionToggle(String(localized: "Do not ask again"), isSuppressed: $suppressRemovalConfirmationAfterChoice)
        .alert(item: $presentedAlert) { alert in
            Alert(
                title: Text(alert.title),
                message: Text(alert.message),
                dismissButton: .default(Text("OK"))
            )
        }
    }

    private var commandContext: DownloadActionContext {
        DownloadActionContext(store: store, taskID: store.selectedTaskID, window: windowActions, taskIDs: store.selectedTaskIDs)
    }

    private var windowActions: DownloadWindowActions {
        DownloadWindowActions(newDownload: scheduleAddDownloadPanelPresentation,
            pasteDownload: pasteClipboardIntoDraft, openDownloadFile: openDownloadFile,
            toggleDetails: toggleDetails, detailsPresented: detailsPresentation.isPresented,
            hasSelection: store.selectedTaskRow != nil && canUseWindowCommands,
            canPresentDownload: inputPresentation.canPresent(in: store) && canUseWindowCommands,
            showDetails: { section in
                detailsPresentation.selectionChanged(to: store.selectedTaskID)
                if let section {
                    detailsPresentation.selectedTab = .overview
                    detailsPresentation.sectionRequest = TaskDetailRequest(section: section)
                }
                presentDetails()
            }, searchCommands: presentCommandSearch,
            searchDownloads: searchDownloadsAction,
            openEngineSettings: { store.requestEngineSettings(); openSettings() },
            checkUpdates: updates.map { updates in { @MainActor in
                store.requestUpdateSettings()
                openSettings()
                Task { await updates.checkAll(using: store) }
            } },
            openDiagnostics: supportNavigation.map { navigation in { @MainActor in
                navigation.diagnosticPreviewRequested = true
                openWindow(id: AppWindowID.help)
            } },
            openHelp: { openWindow(id: AppWindowID.help) })
    }

    private var searchDownloadsAction: (@MainActor () -> Void)? {
        guard currentDestination != .browserCapture, !isAddPanelPresented, presentedAlert == nil,
              store.removalRequest == nil, !store.engineSetupState.requiresInstallation else { return nil }
        return { downloadSearchFocused = true }
    }

    private var canUseWindowCommands: Bool {
        !isAddPanelPresented && presentedAlert == nil && store.removalRequest == nil && !store.engineSetupState.requiresInstallation
    }

    private func presentCommandSearch() {
        guard !isAddPanelPresented, presentedAlert == nil, store.removalRequest == nil else { return }
        detailsPresentation.dismiss()
        commandSearch.present(owner: detailsPresentation.owner, store: store) { commandContext }
    }

    private func toggleDetails() {
        if detailsPresentation.isPresented { detailsPresentation.dismiss() }
        else { presentDetails() }
    }

    private func presentDetails() {
        detailsPresentation.present(store: store) { direction in
            let ids = store.visibleTasks(for: currentDestination).map(\.id)
            if let id = TaskDetailsKeyboard.nextSelection(store.selectedTaskID, direction: direction, ids: ids) {
                store.selectedTaskID = id
            }
        }
    }

    private func runStoreTask(_ operation: @escaping @MainActor () async -> Void) {
        DispatchQueue.main.async {
            Task { @MainActor in
                await operation()
            }
        }
    }

    private func scheduleAddDownloadPanelPresentation() {
        inputPresentation.newDownload(in: store)
    }

    private func presentAddDownloadPanel() {
        guard !store.engineSetupState.requiresInstallation,
              inputCoordinator.claimManualSheet(owner: windowID) else { return }
        store.prepareAddDraftForPresentation()
        isAddPanelPresented = true
    }

    private func schedulePendingImport() {
        DispatchQueue.main.async {
            guard controlActiveState == .key, !isAddPanelPresented,
                  presentedAlert == nil, store.removalRequest == nil else { return }
            if inputCoordinator.hasManualRequest {
                guard store.engineSetupState == .ready else { return }
                presentAddDownloadPanel()
            } else if store.beginImportedDownload(owner: windowID) {
                isAddPanelPresented = true
            }
        }
    }

    private func finishAddDownloadPanel() {
        Task { @MainActor in
            await store.cancelBitTorrentFileSelection()
            await store.cancelMediaSelection()
            store.finishDownloadPanel(owner: windowID)
            schedulePendingImport()
        }
    }

    private func openDownloadFile() {
        inputPresentation.openDownloadFile(in: store)
    }

    private func dismissAddDownloadPanel() {
        isAddPanelPresented = false
    }

    private var showsStatusBar: Bool { currentDestination != .browserCapture }

    private var currentDestination: SidebarDestination {
        sidebarSelection ?? store.selectedDestination
    }

    private func pasteClipboardIntoDraft() {
        inputPresentation.pasteDownload(in: store)
    }
}

private struct DownloadSidebar: View {
    @Environment(DownloadStore.self) private var store
    @Binding var selection: SidebarDestination?
    var updates: AppUpdateCoordinator?

    private let library: [SidebarDestination] = [.all, .active, .waiting, .completed, .failed]
    private let smartCollections: [SidebarDestination] = [.torrents, .ed2k, .browserCapture]

    var body: some View {
        VStack(spacing: 0) {
            List(selection: $selection) {
                Section(String(localized: "Downloads")) {
                    ForEach(library) { destination in
                        SidebarRow(destination: destination, count: store.count(for: destination))
                            .tag(destination)
                    }
                }
                Section(String(localized: "Smart Collections")) {
                    ForEach(smartCollections.filter { destination in
                        switch destination {
                        case .ed2k: store.engineCapabilities?.supports(.ed2k) != false
                        case .torrents: store.engineCapabilities?.supports(.bitTorrent) != false
                        default: true
                        }
                    }) { destination in
                        SidebarRow(destination: destination, count: store.count(for: destination))
                            .tag(destination)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)

            GroupBox {
                Group {
                    if let updates {
                        UpdateActivityFooter(updates: updates)
                    } else {
                        SidebarActivityFooter()
                    }
                }
                .padding(6)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
        .background(DownloadWorkspaceBackdrop(sidebar: true))
    }
}

private struct SidebarRow: View {
    var destination: SidebarDestination
    var count: Int

    var body: some View {
        Label(destination.localizedTitle, systemImage: destination.symbolName)
            .badge(count)
            .accessibilityLabel(destination.localizedTitle)
            .accessibilityValue(count > 0 ? "\(count)" : "")
            .accessibilityIdentifier(destination.accessibilityIdentifier)
    }
}

struct UpdateActivityFooter: View {
    let updates: AppUpdateCoordinator

    var body: some View {
        SidebarActivityFooter(isCheckingAppUpdate: updates.state == .checking,
                              appUpdateAvailable: updates.updateAvailable || updates.installationNeedsAttention)
    }
}

struct SidebarActivityFooter: View {
    var isCheckingAppUpdate = false
    var appUpdateAvailable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SidebarTransferActivity()
            Divider()
            SidebarEngineButton(isCheckingAppUpdate: isCheckingAppUpdate, appUpdateAvailable: appUpdateAvailable)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar-quick-stats-card")
    }
}

private struct SidebarTransferActivity: View {
    @Environment(DownloadStore.self) private var store
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TransferSpeedLabel(speed: store.activeSpeed, uploading: false)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "Download speed"))
                    .accessibilityValue(ByteFormat.speed(store.activeSpeed))
                    .accessibilityIdentifier("sidebar-quick-stats-network-row")
                Spacer(minLength: 8)
                TransferSpeedLabel(speed: store.uploadSpeed, uploading: true)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(localized: "Upload speed"))
                    .accessibilityValue(ByteFormat.speed(store.uploadSpeed))
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            .accessibilityElement(children: .contain)
            SpeedSparkline(samples: store.recentSpeedSamples, height: 22)
                .help(String(localized: "10 min"))
                .accessibilityIdentifier("sidebar-speed-curve")
        }
    }
}

private struct SidebarEngineButton: View {
    var isCheckingAppUpdate: Bool
    var appUpdateAvailable: Bool
    @Environment(DownloadStore.self) private var store
    @Environment(\.openSettings) private var openSettings
    var body: some View { engineSettingsButton }

    private var isCheckingUpdates: Bool { isCheckingAppUpdate || store.isCheckingEngineUpdate }
    private var hasUpdate: Bool { appUpdateAvailable || store.availableEngineUpdate != nil }

    private var engineSettingsButton: some View {
        Button {
            if isCheckingUpdates || hasUpdate || store.isUpdatingEngine { store.requestUpdateSettings() }
            else { store.requestEngineSettings() }
            openSettings()
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "cpu").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(String(localized: "Engine \(store.engineSidebarVersionDescription)"))
                            .font(.callout.weight(.medium)).lineLimit(1)
                            .minimumScaleFactor(0.85)
                            .frame(height: 18, alignment: .leading)
                            .accessibilityIdentifier("sidebar-quick-stats-engine-version-row")
                        Label {
                            Text(runtimeStatusLabel).foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        } icon: {
                            Image(systemName: runtimeStatusSymbol).foregroundStyle(runtimeStatusTint)
                                .frame(width: 14, height: 14)
                                .opacity(isCheckingUpdates ? 0 : 1)
                                .overlay {
                                    if isCheckingUpdates {
                                        ProgressView().controlSize(.mini)
                                            .accessibilityHidden(true)
                                    }
                                }
                        }
                        .stateChangeMotion(isCheckingUpdates)
                        .stateChangeMotion(runtimeStatusSymbol)
                        .font(.caption).lineLimit(1).minimumScaleFactor(0.8)
                        .frame(height: 16, alignment: .leading)
                        .accessibilityIdentifier("sidebar-quick-stats-engine-status-row")
                    }
                    Spacer(minLength: 4)
                    if hasUpdate && !store.isUpdatingEngine && !isCheckingUpdates {
                        EngineUpdateBadge().accessibilityHidden(true)
                    } else {
                        Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                if let progress = store.engineUpgradeProgress {
                    ProgressView(value: progress.fractionCompleted)
                        .progressViewStyle(.linear).controlSize(.small)
                        .accessibilityLabel(progress.title)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(engineSettingsHelp)
        .accessibilityLabel(String(localized: "Engine \(store.engineSidebarVersionDescription). \(runtimeStatusLabel)"))
        .accessibilityHint(engineSettingsHelp)
        .accessibilityIdentifier("sidebar-engine-settings-button")
    }

    private var engineSettingsHelp: String {
        if isCheckingUpdates { return String(localized: "Checking for updates…") }
        if hasUpdate || store.isUpdatingEngine { return String(localized: "Open Updates settings") }
        return String(localized: "Open Engine settings in ChopChop")
    }

    private var runtimeStatusLabel: String {
        if isCheckingUpdates { return String(localized: "Checking for updates…") }
        if let progress = store.engineUpgradeProgress {
            return progress.sidebarDescription
        }
        if let status = store.engineSetupState.statusLabel { return status }
        return switch store.runtime.phase {
        case .stopped:
            String(localized: "Stopped")
        case .starting:
            String(localized: "Starting")
        case .running:
            String(localized: "Running")
        case .stopping:
            String(localized: "Stopping")
        case .failed:
            String(localized: "Failed")
        }
    }

    private var runtimeStatusSymbol: String {
        if store.isUpdatingEngine { return "arrow.down.circle" }
        if case .failed = store.engineSetupState { return "exclamationmark.triangle.fill" }
        if store.engineSetupState.requiresInstallation { return "arrow.down.circle" }
        if store.engineSetupState == .checking { return "magnifyingglass.circle" }
        return switch store.runtime.phase {
        case .stopped:
            "stop.circle"
        case .starting:
            "arrow.clockwise.circle"
        case .running:
            "checkmark.circle.fill"
        case .stopping:
            "pause.circle"
        case .failed:
            "exclamationmark.triangle.fill"
        }
    }

    private var runtimeStatusTint: Color {
        if store.isUpdatingEngine { return .accentColor }
        if case .failed = store.engineSetupState { return .red }
        if store.engineSetupState.requiresInstallation || store.engineSetupState == .checking { return .orange }
        return switch store.runtime.phase {
        case .stopped:
            .secondary
        case .starting, .stopping:
            .orange
        case .running:
            .green
        case .failed:
            .red
        }
    }

}

struct DownloadCanvas: View {
    @Environment(DownloadStore.self) private var store
    @EnvironmentObject private var detailsPresentation: TaskDetailsPresentation
    @Environment(\.controlActiveState) private var controlActiveState
    @FocusState private var taskListFocused: Bool
    var destination: SidebarDestination
    var onPaste: () -> Void
    var onOpenFile: () -> Void
    var showDetails: () -> Void
    var toggleDetails: () -> Void

    private var visibleRows: [DownloadRowState] {
        store.listPresentation.visibleRows(for: destination, query: store.searchQuery)
    }

    var body: some View {
        Group {
            if destination == .browserCapture {
                BrowserCaptureView()
            } else {
                VStack(spacing: 0) {
                    if let issue = connectionIssue {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle")
                            Text(issue).lineLimit(3).textSelection(.enabled)
                            Spacer(minLength: 0)
                        }
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(.horizontal, AppLayout.pageInset).padding(.vertical, AppLayout.groupInset)
                        .accessibilityIdentifier("download-connection-status")
                        Divider()
                    }
                    if store.selectedTaskIDs.count > 1 {
                        HStack(spacing: 12) {
                            Text(String(localized: "\(store.selectedTaskIDs.count) selected")).foregroundStyle(.secondary)
                            Spacer()
                            let context = DownloadActionContext(store: store, taskIDs: store.selectedTaskIDs)
                            DownloadActionButton(action: .pause, context: context).labelStyle(.iconOnly)
                            DownloadActionButton(action: .resume, context: context).labelStyle(.iconOnly)
                            DownloadActionButton(action: .remove, context: context).labelStyle(.iconOnly)
                        }.padding(.horizontal, AppLayout.pageInset).padding(.vertical, 8)
                    }
                    GeometryReader { geometry in
                        List(selection: Bindable(store).selectedTaskIDs) {
                            if #available(macOS 27.0, *), destination == .waiting {
                                ForEach(visibleRows.filter { $0.presentation.canReorderInQueue }) { row in
                                    taskRow(row, compact: geometry.size.width < 720)
                                }.reorderable()
                                ForEach(visibleRows.filter { !$0.presentation.canReorderInQueue }) { row in
                                    taskRow(row, compact: geometry.size.width < 720)
                                }
                            } else {
                                // Stable references keep polling changes inside each row;
                                // List only reconciles membership, order and selection.
                                ForEach(visibleRows) { row in
                                    taskRow(row, compact: geometry.size.width < 720)
                                }
                            }
                        }
                        .listStyle(.inset)
                        .focused($taskListFocused)
                        .focusedValue(\.downloadListContext, listCommandContext)
                        .onCommand(#selector(NSTableView.selectAll(_:)), perform: selectAllAction)
                        .onPasteCommand(of: [.fileURL, .url, .plainText], validator: { providers in
                            guard store.inputCoordinator.owner == nil, store.removalRequest == nil,
                                  !store.engineSetupState.requiresInstallation else { return nil }
                            return providers
                        }) { providers in
                            store.importDroppedItems(providers)
                        }
                        .scrollContentBackground(.hidden)
                        .modifier(NativeQueueContainer(store: store, enabled: usesNativeReordering &&
                            !store.isReorderingQueue && !store.isUpdatingEngine && !store.isPerformingBatchOperation && store.engineController.isRunning))
                        .stateChangeMotion(visibleRows.map(\.id), enabled: store.searchQuery.isEmpty)
                        .contextMenu(forSelectionType: String.self) { ids in
                            if let task = store.tasks.first(where: { ids.contains($0.id) }) {
                                DownloadTaskContextMenu(task: task, context: context(for: task, ids: ids))
                            }
                        } primaryAction: { ids in
                            if let action = DownloadListPresentation.primaryAction(for: ids, tasks: store.tasks),
                               let task = store.tasks.first(where: { ids.contains($0.id) }) {
                                action.perform(in: context(for: task, ids: ids))
                            }
                        }
                        .onKeyPress(.space, phases: .down) { key in
                            guard key.modifiers.intersection([.command, .control, .option, .shift]).isEmpty, store.selectedTaskRow != nil,
                                  TaskDetailsKeyboard.permitsPreviewShortcut(in: detailsPresentation.owner) else { return .ignored }
                            toggleDetails()
                            return .handled
                        }
                        .onKeyPress(.escape, phases: .down) { _ in
                            guard detailsPresentation.isPresented,
                                  TaskDetailsKeyboard.permitsPreviewShortcut(in: detailsPresentation.owner) else { return .ignored }
                            detailsPresentation.dismiss()
                            return .handled
                        }
                        .accessibilityIdentifier("download-task-list")
                        .overlay {
                            if visibleRows.isEmpty { emptyState.frame(maxWidth: .infinity, maxHeight: .infinity).background(DownloadWorkspaceBackdrop()).transition(.opacity) }
                        }
                        .stateChangeMotion(visibleRows.isEmpty)
                    }
                    if store.historyPage.pageCount > 1 {
                        Divider()
                        HStack {
                            Text(String(localized: "Saved history · Page \(store.historyPage.index + 1) of \(store.historyPage.pageCount)"))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(String(localized: "Previous Page"), systemImage: "chevron.left") { store.changeHistoryPage(by: -1) }
                                .disabled(store.historyPage.index == 0)
                            Button(String(localized: "Next Page"), systemImage: "chevron.right") { store.changeHistoryPage(by: 1) }
                                .disabled(!store.historyPage.hasNext)
                        }
                        .font(.callout).padding(.horizontal, AppLayout.pageInset).padding(.vertical, 8)
                        .accessibilityIdentifier("download-history-pagination")
                    }
                }
            }
        }
        .stateChangeMotion(store.selectedTaskIDs.count > 1)
        .stateChangeMotion(connectionIssue != nil)
        .onChange(of: destination) { _, _ in clearHiddenSelection() }
        .onChange(of: store.searchQuery) { _, _ in clearHiddenSelection() }
        .background(DownloadWorkspaceBackdrop())
        .transaction(value: destination) { transaction in
            // Navigation replaces the filter in place. Row insertion/removal
            // animations are only useful while staying in the same destination.
            transaction.animation = nil
            transaction.disablesAnimations = true
        }
    }

    private var connectionIssue: String? {
        store.connectionIssue ?? store.historyIssue ?? store.downloadPlanIssue ?? store.bandwidthPlanIssue ?? store.batchOperationIssue
    }

    private var usesNativeReordering: Bool {
        if #available(macOS 27.0, *) { return destination == .waiting }
        return false
    }

    private var listCommandContext: DownloadActionContext? {
        // A SwiftUI sheet can retain its owner's focused values. Never leave
        // task removal registered while a download/confirmation sheet is open.
        guard store.inputCoordinator.owner == nil, store.removalRequest == nil,
              !store.engineSetupState.requiresInstallation else { return nil }
        return DownloadActionContext(store: store,
            taskIDs: store.selectedTaskIDs.intersection(visibleRows.map(\.id)))
    }

    private func selectAllVisibleTasks() {
        guard listCommandContext != nil else { return }
        store.selectedTaskIDs = Set(visibleRows.map(\.id))
    }

    private var selectAllAction: (() -> Void)? {
        guard listCommandContext != nil else { return nil }
        return selectAllVisibleTasks
    }

    private func taskRow(_ row: DownloadRowState, compact: Bool) -> some View {
        DownloadTaskRow(context: .listTask(store: store, taskID: row.id, selection: nil,
            detailsPresentation: detailsPresentation, showDetails: showDetails), row: row,
            isSelected: store.selectedTaskIDs.contains(row.id),
            isEmphasized: taskListFocused && controlActiveState == .key,
            actionsEnabled: DownloadAction.engineReady(in: store) && !store.isPerformingBatchOperation,
            removalEnabled: !store.isUpdatingEngine && !store.isPerformingBatchOperation,
            scheduleArmed: store.armedScheduledTaskIDs.contains(row.id), compact: compact,
            usesNativeReordering: usesNativeReordering)
            .equatable().tag(row.id)
    }

    private func context(for task: DownloadTask, ids: Set<String>? = nil) -> DownloadActionContext {
        .listTask(store: store, taskID: task.id, selection: ids,
                  detailsPresentation: detailsPresentation, showDetails: showDetails)
    }

    @ViewBuilder
    private var emptyState: some View {
        if !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView {
                Label(String(localized: "No Matching Downloads"), systemImage: "magnifyingglass")
            } description: {
                Text(String(localized: "Try a different name or save location."))
            } actions: {
                Button(String(localized: "Clear Search")) { store.searchQuery = "" }
            }
        } else {
            ContentUnavailableView {
                Label {
                    Text(emptyTitle)
                } icon: {
                    Image(systemName: destination.symbolName)
                        .foregroundStyle(.tint)
                        // SF Symbols have different natural heights. Keep the
                        // empty-state title and actions anchored when filtering.
                        .frame(width: 48, height: 48)
                }
            } description: {
                Text(emptyDescription).frame(maxWidth: 360)
            } actions: {
                VStack(spacing: 12) {
                    if !store.tasks.isEmpty {
                        Button(String(localized: "Show All Downloads")) { store.selectedDestination = .all }
                            .buttonStyle(.borderedProminent)
                    } else {
                        Button(String(localized: "Add Download…")) { store.requestAddPanel() }
                            .buttonStyle(.borderedProminent)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { importActions }
                        VStack(spacing: 8) { importActions }
                    }
                }
            }
        }
    }

    private var emptyTitle: String {
        if store.tasks.isEmpty { return String(localized: "No Downloads") }
        return String(localized: "No Downloads in This View")
    }

    private var emptyDescription: String {
        if store.tasks.isEmpty {
            return String(localized: "Add a link or open a download file. Restored downloads stay paused until you resume them.")
        }
        return String(localized: "Your other downloads are available in All Downloads.")
    }

    @ViewBuilder private var importActions: some View {
        Button(String(localized: "Paste Link"), action: onPaste).fixedSize()
        Button(String(localized: "Open Torrent or Metalink…"), action: onOpenFile).fixedSize()
    }

    private func clearHiddenSelection() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            store.selectedTaskIDs.formIntersection(visibleRows.map(\.id))
        }
    }
}

/// Secondary, read-only status below the task list. Its row spans the
/// entire detail area, while the navigation sidebar keeps its full height.
struct DownloadStatusBar: View {
    @Environment(DownloadStore.self) private var store

    private var totalSize: Int64 {
        store.listPresentation.orderedRows.reduce(0) { total, row in
            let sum = total.addingReportingOverflow(max(0, row.presentation.totalLength))
            return sum.overflow ? .max : sum.partialValue
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    Text(String(localized: "Active: \(store.count(for: .active).formatted())"))
                        .accessibilityIdentifier("download-status-active")
                    Text("·").accessibilityHidden(true)
                    Text(String(localized: "Completed: \(store.count(for: .completed).formatted())"))
                        .accessibilityIdentifier("download-status-completed")
                    Text("·").accessibilityHidden(true)
                    Text(String(localized: "Total Size: \(ByteFormat.size(totalSize))"))
                        .help(String(localized: "\(store.listPresentation.orderedRows.count) items"))
                        .accessibilityIdentifier("download-status-size")
                }.fixedSize()
                HStack(spacing: 16) {
                    statusValue(String(localized: "Active"), value: store.count(for: .active).formatted(), symbol: "play.circle")
                    statusValue(String(localized: "Completed"), value: store.count(for: .completed).formatted(), symbol: "checkmark.circle")
                    statusValue(String(localized: "Total Size"), value: ByteFormat.size(totalSize), symbol: "externaldrive")
                }.fixedSize()
            }
            .font(.caption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, minHeight: 28)
        }
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(String(localized: "All Downloads"))
        .accessibilityIdentifier("download-status-bar")
        .help(String(localized: "Summary of all downloads, including tasks outside the current filter."))
    }

    private func statusValue(_ title: String, value: String, symbol: String) -> some View {
        Label(value, systemImage: symbol)
            .accessibilityLabel(title).accessibilityValue(value)
            .help(title + ": " + value)
    }
}

private struct BrowserCaptureView: View {
    @Environment(DownloadStore.self) private var store

    var body: some View {
        Form {
            Section(String(localized: "Browser Integration")) {
                BrowserIntegrationView(server: store.browserCapture)
            }
        }.formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .frame(maxWidth: AppLayout.settingsWidth)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}


private struct DownloadWindowIdentity: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { WindowIdentityView() }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class WindowIdentityView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.identifier = NSUserInterfaceItemIdentifier(AppWindowID.downloadsWindow)
            window?.tabbingMode = .disallowed
        }
    }
}
