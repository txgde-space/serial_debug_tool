import SwiftUI
import AppKit
import UniformTypeIdentifiers

@MainActor
struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @State private var session = SerialSession()
    @State private var dockWindowID = UUID()
    @State private var exporting = false
    @State private var exportDocument = TerminalDocument(text: "")
    @State private var savingPreset = false
    @State private var presetName = ""
    @State private var editingReceiveScript = false
    @State private var editingSendScript = false
    @State private var editingBaudRate = false
    @State private var customBaudRate = ""
    @State private var sendMode: SendMode = .command
    @State private var editingPresetID: UUID?
    @State private var showingSidebar = true
    @State private var isWindowNarrow = false
    @State private var showingCompactConnections = false
    @State private var windowTitle = AppText.appName
    @State private var editingWindowTitle = false
    @State private var windowTitleDraft = ""

    private let minimumWindowWidth = (NSScreen.main?.visibleFrame.width ?? 1440) / 3

    private enum SendMode: CaseIterable {
        case command
        case presets

        var title: String {
            switch self {
            case .command: AppText.commandPanel
            case .presets: AppText.presetPanel
            }
        }
    }

    private let baudRates = [300, 1200, 2400, 4800, 9600, 19200, 38400, 57600, 115200, 230400, 460800, 921600, 1_000_000, 1_500_000, 2_000_000]

    var body: some View {
        NavigationStack {
            HStack(spacing: 0) {
                if !isWindowNarrow && showingSidebar {
                    sidebar
                        .frame(width: 260)
                    Divider()
                }
                monitorContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(minWidth: minimumWindowWidth, minHeight: 640)
        .onGeometryChange(for: Bool.self) { geometry in
            geometry.size.width < 960
        } action: { isNarrow in
            updateSidebarForWidth(isNarrow: isNarrow)
        }
        .navigationTitle(windowTitle)
        .toolbar(removing: .sidebarToggle)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    if isWindowNarrow {
                        showingCompactConnections.toggle()
                    } else {
                        showingSidebar.toggle()
                    }
                } label: {
                    Label(AppText.connectionSettings, systemImage: "sidebar.left")
                }
                .help(AppText.connectionSettings)
                .accessibilityIdentifier("connectionPanelToggle")
                .popover(isPresented: $showingCompactConnections, arrowEdge: .top) {
                    sidebar
                        .frame(width: 300, height: 560)
                }
            }
            ToolbarItem(placement: .navigation) {
                Button {
                    windowTitleDraft = windowTitle
                    editingWindowTitle = true
                } label: {
                    Label(AppText.renameWindow, systemImage: "pencil")
                }
                .help(AppText.renameWindow)
                .accessibilityIdentifier("renameWindow")
            }
            ToolbarItemGroup {
                Button {
                    exportDocument = TerminalDocument(text: session.exportText())
                    exporting = true
                } label: {
                    Label(AppText.exportLog, systemImage: "square.and.arrow.up")
                }
                .help(AppText.exportLogHelp)
                Button {
                    session.clearLog()
                } label: {
                    Label(AppText.clear, systemImage: "trash")
                }
                .keyboardShortcut("k", modifiers: .command)
                .help(AppText.clearLogHelp)
                SettingsLink {
                    Label(AppText.settings, systemImage: "gearshape")
                }
                .help(AppText.settingsHelp)
            }
        }
        .task {
            if await AppUpdateChecker.shared.checkAutomatically() {
                openWindow(id: "updates")
            }
        }
        .task {
            await session.monitor()
        }
        .onChange(of: session.presets.map(\.id)) { _, ids in
            if let repeatingID = session.repeatingPresetID, !ids.contains(repeatingID) {
                session.stopRepeating()
            }
            if let editingPresetID, !ids.contains(editingPresetID) {
                self.editingPresetID = nil
            }
        }
        .onChange(of: AppLocalization.shared.language) { _, _ in
            session.refreshLocalization()
        }
        .onChange(of: session.isConnected, initial: true) { _, connected in
            DockConnectionIndicator.shared.setConnected(connected, for: dockWindowID)
        }
        .onDisappear {
            DockConnectionIndicator.shared.setConnected(false, for: dockWindowID)
        }
        .sheet(isPresented: $editingReceiveScript) {
            ReceiveScriptEditor(source: session.scriptSource, enabled: session.preprocessingEnabled,
                                scriptID: session.activeScriptID) { source, enabled, scriptID in
                session.configurePreprocessing(source: source, enabled: enabled, scriptID: scriptID)
            }
            .environment(\.locale, AppLocalization.shared.locale)
        }
        .sheet(isPresented: $editingSendScript) {
            ReceiveScriptEditor(source: session.sendScriptSource, enabled: session.sendScriptEnabled,
                                scriptID: session.activeSendScriptID, purpose: .send) { source, enabled, scriptID in
                session.configureSendScript(source: source, enabled: enabled, scriptID: scriptID)
            }
            .environment(\.locale, AppLocalization.shared.locale)
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: .plainText, defaultFilename: "Serial-\(Date().formatted(.iso8601.year().month().day()))") { result in
            if case .failure(let error) = result { session.errorMessage = error.localizedDescription }
        }
        .alert(AppText.operationIncomplete, isPresented: Binding(get: { session.errorMessage != nil }, set: { if !$0 { session.errorMessage = nil } })) {
            Button(AppText.ok) { session.errorMessage = nil }
        } message: {
            Text(session.errorMessage ?? "")
        }
        .alert(AppText.renameWindow, isPresented: $editingWindowTitle) {
            TextField(AppText.windowName, text: $windowTitleDraft)
            Button(AppText.cancel, role: .cancel) {}
            Button(AppText.save) {
                let name = windowTitleDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                windowTitle = name.isEmpty ? AppText.appName : name
            }
        }
        .alert(AppText.customBaudRate, isPresented: $editingBaudRate) {
            TextField(AppText.baudExample, text: $customBaudRate)
            Button(AppText.cancel, role: .cancel) {}
            Button(AppText.confirm) {
                let value = customBaudRate.trimmingCharacters(in: .whitespacesAndNewlines)
                if let rate = Int(value), (1...4_000_000).contains(rate) {
                    session.baudRate = String(rate)
                } else {
                    session.errorMessage = AppText.invalidIntegerBaud
                }
            }
        } message: {
            Text(AppText.baudSupportHelp)
        }
        .alert(AppText.savePreset, isPresented: $savingPreset) {
            TextField(AppText.presetName, text: $presetName)
            Button(AppText.cancel, role: .cancel) {}
            Button(AppText.save) { session.savePreset(name: presetName) }
        } message: {
            Text(AppText.savePresetHelp)
        }
    }

    private var monitorContent: some View {
        VStack(spacing: 0) {
            VSplitView {
                VStack(spacing: 0) {
                    receiveControls
                    terminal
                        .frame(minHeight: 80)
                }
                .frame(minHeight: 180, maxHeight: .infinity)
                .layoutPriority(1)

                ZStack(alignment: .topLeading) {
                    switch sendMode {
                    case .command:
                        sendPanel
                            .transition(sendPanelTransition)
                            .zIndex(1)
                    case .presets:
                        presetsPanel
                            .transition(sendPanelTransition)
                            .zIndex(2)
                    }
                }
                .frame(
                    minHeight: editingPresetID == nil ? 224 : 272,
                    idealHeight: editingPresetID == nil ? 224 : 272,
                    maxHeight: .infinity
                )
                .clipped()
                .animation(sendPanelAnimation, value: sendMode)
                .animation(interfaceAnimation, value: editingPresetID)
            }
            Divider()
            footer
        }
        .frame(minWidth: min(450, minimumWindowWidth))
    }

    private func updateSidebarForWidth(isNarrow: Bool) {
        // The monitor keeps the same view identity while resizing. Only the
        // connection panel changes presentation, without native split-view restoration.
        if isWindowNarrow && !isNarrow {
            showingSidebar = true
        }
        isWindowNarrow = isNarrow
        if !isNarrow {
            showingCompactConnections = false
        }
    }

    private var interfaceAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.18)
    }

    private var sendPanelAnimation: Animation {
        .easeInOut(duration: reduceMotion ? 0.12 : 0.28)
    }

    private var sendPanelTransition: AnyTransition {
        reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8))
    }

    private func selectSendMode(_ mode: SendMode) {
        guard mode != sendMode else { return }
        withAnimation(sendPanelAnimation) {
            if mode != .presets { editingPresetID = nil }
            sendMode = mode
        }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 10) {
                        Image(systemName: "cable.connector")
                            .font(.system(size: 22, weight: .medium))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        Text(AppText.appName)
                            .font(.headline)
                            .lineLimit(1)
                            .minimumScaleFactor(0.9)
                    }
                    .padding(.top, 6)

                    VStack(alignment: .leading, spacing: 12) {
                        sectionTitle(AppText.connectionSettings, icon: "slider.horizontal.3")
                        Picker(AppText.sshConnectionMode, selection: $session.connectionMode) {
                            ForEach(SerialConnectionMode.allCases, id: \.self) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        if session.connectionMode == .ssh {
                            SSHConnectionControls(session: session)
                        }
                        HStack {
                            Text(session.connectionMode == .ssh ? AppText.sshRemoteDevice : AppText.device).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button {
                                Task { await session.refreshPorts() }
                            } label: { Image(systemName: "arrow.clockwise") }
                                .buttonStyle(.borderless)
                                .accessibilityLabel(session.connectionMode == .ssh ? AppText.sshScan : AppText.rescanPorts)
                                .help(session.connectionMode == .ssh ? AppText.sshScan : AppText.rescanPorts)
                        }
                        SerialDevicePicker(ports: session.connectionMode == .ssh ? session.remotePorts : session.ports, path: devicePathBinding)
                            .frame(maxWidth: .infinity)
                        TextField(session.connectionMode == .ssh ? AppText.sshRemotePath : AppText.devicePathPlaceholder, text: devicePathBinding)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(.caption, design: .monospaced))
                            .accessibilityLabel(AppText.devicePath)
                            .help(AppText.devicePathHelp)
                        if (session.connectionMode == .ssh ? session.remotePorts : session.ports).isEmpty {
                            Label(session.connectionMode == .ssh ? AppText.sshNoPorts : AppText.noDevices, systemImage: "info.circle")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        Divider().padding(.vertical, 2)
                        connectionParameters
                    }
                    .disabled(session.isConnected || session.isConnecting || session.isScanning)
                }
                .padding(16)
            }
            Divider()
            connectionButton
                .padding(14)
        }
        .background(.background.secondary)
    }

    @ViewBuilder
    private var connectionParameters: some View {
        if #available(macOS 26.0, *) {
            connectionParameterGrid.buttonSizing(.flexible)
        } else {
            connectionParameterGrid
        }
    }

    private var connectionParameterGrid: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 10, verticalSpacing: 12) {
            GridRow {
                Text(AppText.baudRate).gridColumnAlignment(.trailing)
                baudRatePicker
            }
            GridRow {
                Text(AppText.dataBits)
                Picker(AppText.dataBits, selection: $session.dataBits) {
                    ForEach(5...8, id: \.self) { Text(String($0)).tag($0) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                Text(AppText.stopBits)
                Picker(AppText.stopBits, selection: $session.stopBits) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                }
                .frame(maxWidth: .infinity)
            }
            GridRow {
                Text(AppText.parity)
                Picker(AppText.parity, selection: $session.parity) {
                    ForEach(SerialParity.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .frame(maxWidth: .infinity)
            }
            GridRow {
                Text(AppText.flowControl)
                Picker(AppText.flowControl, selection: $session.flowControl) {
                    ForEach(SerialFlowControl.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .frame(maxWidth: .infinity)
            }
        }
        .frame(maxWidth: .infinity)
        .font(.callout)
        .labelsHidden()
        .pickerStyle(.menu)
    }

    private var baudRatePicker: some View {
        Picker(AppText.baudRate, selection: Binding(
            get: { baudRates.contains(Int(session.baudRate) ?? 0) ? session.baudRate : "custom" },
            set: { value in
                if value == "custom" {
                    customBaudRate = session.baudRate
                    editingBaudRate = true
                } else {
                    session.baudRate = value
                }
            }
        )) {
            ForEach(baudRates, id: \.self) { rate in
                Text(String(rate)).tag(String(rate))
            }
            Divider()
            Text(baudRates.contains(Int(session.baudRate) ?? 0) ? AppText.custom : AppText.customBaudLabel(session.baudRate))
                .tag("custom")
        }
        .frame(maxWidth: .infinity)
    }

    private var devicePathBinding: Binding<String> {
        Binding(get: { session.connectionMode == .ssh ? session.remotePath : session.selectedPath },
                set: { if session.connectionMode == .ssh { session.remotePath = $0 } else { session.selectedPath = $0 } })
    }

    private var connectionButton: some View {
        Button {
            Task {
                if session.isConnected || session.isConnecting || session.isScanning { await session.disconnect() }
                else { await session.connect() }
            }
        } label: {
            HStack {
                if session.isConnecting || session.isScanning {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: session.isConnected ? "stop.fill" : "bolt.fill")
                }
                Text(session.isConnected ? AppText.disconnect : (session.isConnecting || session.isScanning) ? AppText.cancel : AppText.connect)
                    .contentTransition(.opacity)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .animation(interfaceAnimation, value: session.isConnected)
            .animation(interfaceAnimation, value: session.isConnecting)
        }
        .buttonStyle(.borderedProminent)
        .tint(session.isConnected ? .red : .accentColor)
        .disabled(!session.isConnected && !session.isConnecting && !session.isScanning && devicePathBinding.wrappedValue.isEmpty)
        .keyboardShortcut("o", modifiers: .command)
    }

    private var receiveControls: some View {
        VStack(spacing: 10) {
            receiveHeader
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    logSearchField.frame(minWidth: 140)
                    logPlaybackControls
                }
                VStack(spacing: 8) {
                    logSearchField
                    HStack {
                        Spacer(minLength: 0)
                        logPlaybackControls
                    }
                }
            }
        }
        .font(.caption)
        .toggleStyle(.checkbox)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private var receiveHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                receiveDisplaySelector
                preprocessingControls(compact: false)
                Spacer(minLength: 8)
                adaptiveLogVisibilityControls
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    receiveModePicker
                    preprocessingControls(compact: true)
                    Spacer(minLength: 0)
                }
                HStack {
                    Spacer(minLength: 0)
                    adaptiveLogVisibilityControls
                }
            }
        }
    }

    private var adaptiveLogVisibilityControls: some View {
        ViewThatFits(in: .horizontal) {
            logVisibilityControls
            Menu {
                logVisibilityOptions
            } label: {
                Label(AppText.displayOptions, systemImage: "line.3.horizontal.decrease")
            }
            .fixedSize()
            .help(AppText.displayOptions)
        }
    }

    private var currentSavedScript: SavedReceiveScript? {
        ReceiveScriptStore.shared.script(id: session.activeScriptID)
            .flatMap { $0.source == session.scriptSource ? $0 : nil }
    }

    private func preprocessingControls(compact: Bool) -> some View {
        HStack(spacing: 8) {
            Toggle(AppText.scriptEnable, isOn: Binding(
                get: { session.preprocessingEnabled },
                set: {
                    session.configurePreprocessing(source: session.scriptSource, enabled: $0,
                                                   scriptID: session.activeScriptID)
                }
            ))
            .help(AppText.scriptScope)
            Menu {
                ForEach(ReceiveScriptStore.shared.scripts) { script in
                    Button {
                        session.configurePreprocessing(source: script.source, enabled: session.preprocessingEnabled,
                                                       scriptID: script.id)
                    } label: {
                        if currentSavedScript?.id == script.id {
                            Label(script.name, systemImage: "checkmark")
                        } else {
                            Text(script.name)
                        }
                    }
                }
                if !ReceiveScriptStore.shared.scripts.isEmpty { Divider() }
                Button(AppText.scriptManage) { editingReceiveScript = true }
            } label: {
                Text(currentSavedScript?.name ?? AppText.scriptCustom)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: compact ? 88 : 118, alignment: .leading)
            }
            .help(AppText.scriptLibrary)
            .accessibilityLabel(AppText.scriptLibrary)
            Button {
                editingReceiveScript = true
            } label: {
                let symbol = session.scriptError == nil ? "curlybraces" : "exclamationmark.triangle.fill"
                if compact {
                    Image(systemName: symbol)
                } else {
                    Label(AppText.scriptManage, systemImage: symbol)
                }
            }
            .foregroundStyle(session.scriptError == nil ? Color.primary : .red)
            .accessibilityLabel(AppText.scriptManage)
            .help(session.scriptError ?? AppText.scriptEdit)
        }
        .fixedSize()
    }

    private var logSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField(AppText.filterBuffer, text: $session.search)
                .textFieldStyle(.plain)
                .accessibilityLabel(AppText.filterBuffer)
            if !session.search.isEmpty {
                Button { session.search = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(AppText.clearFilter)
                    .help(AppText.clearFilter)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(.quaternary.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        .animation(interfaceAnimation, value: session.search.isEmpty)
    }

    private var logPlaybackControls: some View {
        HStack(spacing: 12) {
            Toggle(AppText.autoWrap, isOn: $session.autoWrap)
                .help(AppText.autoWrapHelp)
            Toggle(AppText.autoScroll, isOn: $session.autoScroll)
            Button {
                session.paused.toggle()
            } label: {
                Label(session.paused ? AppText.resumeDisplay : AppText.pauseDisplay, systemImage: session.paused ? "play.fill" : "pause.fill")
            }
            .help(AppText.pauseHelp)
        }
        .fixedSize()
    }

    private var receiveDisplaySelector: some View {
        HStack(spacing: 12) {
            Text(AppText.receiveMonitor).font(.headline)
            receiveModePicker
        }
        .fixedSize()
    }

    private var receiveModePicker: some View {
        Picker(AppText.receiveDisplay, selection: $session.receiveHex) {
            Text(AppText.textMode).tag(false)
            Text("HEX").tag(true)
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .frame(width: 112)
    }

    private var logVisibilityControls: some View {
        HStack(spacing: 12) {
            logVisibilityOptions
        }
        .fixedSize()
    }

    private var logVisibilityOptions: some View {
        Group {
            Toggle(AppText.timestamps, isOn: $session.timestamps)
            Toggle(AppText.showRX, isOn: $session.showReceived)
                .help(AppText.showRXHelp)
            Toggle(AppText.showTX, isOn: $session.showSent)
                .help(AppText.showTXHelp)
            Toggle(AppText.showSYS, isOn: $session.showSystem)
                .help(AppText.showSYSHelp)
        }
    }

    private var terminal: some View {
        TerminalOutputView(session: session)
    }

    private var sendPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    sendInputMode
                    sendScriptControls(compact: false)
                    Spacer(minLength: 8)
                    sendFormatControls(compact: false)
                }
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        sendInputMode
                        Spacer(minLength: 8)
                        sendScriptControls(compact: true)
                    }
                    HStack {
                        Spacer(minLength: 0)
                        sendFormatControls(compact: true)
                    }
                }
            }
            .font(.caption)
            SendTextEditor(
                text: $session.input,
                placeholder: session.sendScriptEnabled ? AppText.sendScriptPlaceholder : session.sendHex ? AppText.hexPlaceholder : AppText.sendPlaceholder,
                onSend: {
                    guard session.isConnected, !session.isSending, !session.isRepeating,
                          session.sendScriptEnabled || !session.input.isEmpty else { return }
                    Task { await session.sendCommand() }
                }
            )
            .frame(minHeight: 65, maxHeight: .infinity)
            .background(.background, in: RoundedRectangle(cornerRadius: 7))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).stroke(.quaternary))
            ViewThatFits(in: .horizontal) {
                sendActions(compact: false)
                sendActions(compact: true)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.background.secondary)
    }

    private func sendActions(compact: Bool) -> some View {
        HStack(spacing: 10) {
            if compact {
                savePresetButton.labelStyle(.iconOnly)
            } else {
                savePresetButton
            }
            Spacer(minLength: 8)
            sendIntervalControls
            repeatSendButton
            sendCommandButton
        }
    }

    private var sendInputMode: some View {
        HStack {
            Text(AppText.send).font(.headline)
            Toggle(AppText.hexInput, isOn: $session.sendHex).toggleStyle(.checkbox)
                .disabled(session.sendScriptEnabled)
        }
    }

    private var currentSavedSendScript: SavedReceiveScript? {
        ReceiveScriptStore.sendShared.script(id: session.activeSendScriptID)
            .flatMap { $0.source == session.sendScriptSource ? $0 : nil }
    }

    private func sendScriptControls(compact: Bool) -> some View {
        HStack(spacing: 8) {
            Toggle(AppText.sendScriptEnable, isOn: Binding(
                get: { session.sendScriptEnabled },
                set: { session.configureSendScript(source: session.sendScriptSource, enabled: $0,
                                                   scriptID: session.activeSendScriptID) }
            ))
            .help(AppText.sendScriptHelp)
            Menu {
                ForEach(ReceiveScriptStore.sendShared.scripts) { script in
                    Button {
                        session.configureSendScript(source: script.source, enabled: session.sendScriptEnabled,
                                                    scriptID: script.id)
                    } label: {
                        if currentSavedSendScript?.id == script.id {
                            Label(script.name, systemImage: "checkmark")
                        } else {
                            Text(script.name)
                        }
                    }
                }
                Divider()
                Button(AppText.scriptManage) { editingSendScript = true }
            } label: {
                Text(currentSavedSendScript?.name ?? AppText.scriptCustom)
                    .lineLimit(1)
                    .frame(width: compact ? 88 : 118, alignment: .leading)
            }
            .accessibilityLabel(AppText.sendScriptTitle)
            Button {
                editingSendScript = true
            } label: {
                let symbol = session.sendScriptError == nil ? "curlybraces" : "exclamationmark.triangle.fill"
                if compact {
                    Image(systemName: symbol)
                } else {
                    Label(AppText.scriptManage, systemImage: symbol)
                }
            }
            .foregroundStyle(session.sendScriptError == nil ? Color.primary : .red)
            .accessibilityLabel(AppText.sendScriptTitle)
            .help(session.sendScriptError ?? AppText.sendScriptHelp)
        }
        .fixedSize()
        .disabled(session.isRepeating || session.isSending)
    }

    private func sendFormatControls(compact: Bool) -> some View {
        HStack(spacing: 10) {
            Group {
                if compact {
                    encodingPicker.labelsHidden().frame(width: 106)
                    lineEndingPicker.labelsHidden().frame(width: 88)
                } else {
                    encodingPicker.frame(width: 166)
                    lineEndingPicker.frame(width: 132)
                }
            }
        }
        .fixedSize()
    }

    private var encodingPicker: some View {
        Picker(AppText.encoding, selection: $session.encoding) {
            ForEach(TextEncoding.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
        .help(AppText.encoding)
    }

    private var lineEndingPicker: some View {
        Picker(AppText.lineEnding, selection: $session.ending) {
            ForEach(LineEnding.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .help(AppText.lineEnding)
    }

    private var savePresetButton: some View {
        Button {
            presetName = ""
            savingPreset = true
        } label: {
            Label(AppText.saveAsPreset, systemImage: "bookmark")
        }
        .disabled(session.input.isEmpty || session.sendScriptEnabled)
        .help(AppText.saveAsPreset)
    }

    private var sendIntervalControls: some View {
        HStack(spacing: 6) {
            TextField("1000", text: $session.interval)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(AppText.intervalAccessibility)
                .help(AppText.intervalHelp)
                .frame(width: 65).multilineTextAlignment(.trailing)
                .disabled(session.isRepeating)
            Text(AppText.milliseconds).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var repeatSendButton: some View {
        Button(session.isRepeating ? AppText.stopRepeating : AppText.repeatSend) { session.toggleRepeating() }
            .disabled(!session.isRepeating && (!session.isConnected || (!session.sendScriptEnabled && session.input.isEmpty) || session.isSending))
    }

    private var sendCommandButton: some View {
        Button {
            Task { await session.sendCommand() }
        } label: {
            Label(AppText.send, systemImage: "paperplane.fill")
                .padding(.horizontal, 10)
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.return, modifiers: .command)
        .disabled(!session.isConnected || session.isRepeating || (!session.sendScriptEnabled && session.input.isEmpty) || session.isSending)
    }

    private var presetsPanel: some View {
        let currentEditingID = editingPresetID

        return VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                presetHeader(compact: false)
                presetHeader(compact: true)
            }
            if session.presets.isEmpty {
                VStack(spacing: 8) {
                    Label(AppText.noPresets, systemImage: "bookmark")
                        .font(.subheadline)
                    Text(AppText.noPresetsHelp)
                        .font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                PresetCommandScrollView(presets: session.presets, onMove: { source, target in
                    _ = session.movePreset(id: source, toPositionOf: target)
                }) { preset, gesture in
                    presetRow(preset, reorderGesture: gesture)
                        .presetScrollAnchor(active: currentEditingID == preset.id)
                }
            }
        }
        .animation(interfaceAnimation, value: session.presets.map(\.id))
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(.background.secondary)
    }

    private var presetPanelTitle: some View {
        HStack(spacing: 8) {
            Text(AppText.presetPanel).font(.headline)
            Text(AppText.presetCount(session.presets.count))
                .font(.caption).foregroundStyle(.secondary)
        }
        .fixedSize()
    }

    private func presetHeader(compact: Bool) -> some View {
        HStack(spacing: 12) {
            presetPanelTitle
            Spacer(minLength: 8)
            HStack(spacing: 6) {
                if compact {
                    Image(systemName: "timer")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                } else {
                    Label(AppText.repeatSend, systemImage: "timer")
                        .font(.caption).foregroundStyle(.secondary)
                }
                sendIntervalControls
            }
            .fixedSize()
            if session.isRepeating {
                Button(AppText.stopRepeating) { session.stopRepeating() }
                    .fixedSize()
            } else {
                Button { selectSendMode(.command) } label: {
                    if compact {
                        Label(AppText.composeCommand, systemImage: "square.and.pencil").labelStyle(.iconOnly)
                    } else {
                        Text(AppText.composeCommand)
                    }
                }
                .fixedSize()
                .help(AppText.composeCommand)
            }
        }
    }

    private func presetRow(_ preset: CommandPreset, reorderGesture: AnyGesture<DragGesture.Value>) -> some View {
        PresetCommandRow(
            preset: preset,
            canSend: session.isConnected && !session.isRepeating && !session.isSending,
            onSave: { session.updatePreset($0) },
            onSend: { Task { await session.sendPreset(preset) } },
            onDelete: {
                if editingPresetID == preset.id { editingPresetID = nil }
                session.deletePreset(id: preset.id)
            },
            reorderGesture: reorderGesture,
            isRepeating: session.repeatingPresetID == preset.id,
            canRepeat: session.isConnected && !session.isRepeating && !session.isSending,
            onToggleRepeating: { session.togglePresetRepeating(preset) },
            onEditingChanged: { editing in
                if editing {
                    editingPresetID = preset.id
                } else if editingPresetID == preset.id {
                    editingPresetID = nil
                }
            }
        )
    }

    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                sendPanelSelector
                Spacer(minLength: 0)
                connectionStatus
                trafficCounters
            }
            VStack(spacing: 5) {
                HStack(spacing: 12) {
                    sendPanelSelector
                    Spacer(minLength: 0)
                    connectionStatus
                }
                HStack {
                    Spacer(minLength: 0)
                    trafficCounters
                }
            }
        }
        .font(.caption)
        .controlSize(.small)
        .padding(.leading, 8)
        .padding(.trailing, 16)
        .padding(.vertical, 7)
    }

    private var sendPanelSelector: some View {
        sendModePicker
            .labelsHidden()
            .fixedSize(horizontal: true, vertical: false)
            .disabled(session.isRepeating)
            .help(session.isRepeating ? AppText.stopRepeatToSwitch : AppText.switchPanelHelp)
    }

    private var connectionStatus: some View {
        ConnectionStatusView(
            title: session.isRepeating ? AppText.repeating : session.status,
            connected: session.isConnected,
            repeating: session.isRepeating
        )
        .help(session.isConnected ? "\(session.selectedPath) · \(session.configurationSummary)" : session.status)
    }

    private var trafficCounters: some View {
        TrafficCountersView(session: session)
    }

    @ViewBuilder
    private var sendModePicker: some View {
        // Use tab semantics for switching panels, with the native segmented control on older macOS versions.
        if #available(macOS 27.0, *) {
            sendModeOptions.pickerStyle(.tabs)
        } else {
            sendModeOptions.pickerStyle(.segmented)
        }
    }

    private var sendModeOptions: some View {
        Picker(AppText.sendPanel, selection: Binding(
            get: { sendMode },
            set: { selectSendMode($0) }
        )) {
            ForEach(SendMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
    }

    private func sectionTitle(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
    }

}

/// Keep the status slot stable so changing a device name never moves nearby controls.
struct ConnectionStatusView: View {
    let title: String
    let connected: Bool
    let repeating: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(repeating ? Color.orange : connected ? Color.green : Color.secondary)
                .frame(width: 6, height: 6)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: connected)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: repeating)
            ZStack(alignment: .leading) {
                Text(title)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .id(title)
                    .transition(.opacity)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: title)
        }
        .frame(width: 152, alignment: .trailing)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
    }
}

#Preview("默认窗口") {
    ContentView()
}

#if DEBUG
#Preview("Serial Debug Tool") {
    ContentView()
        .frame(width: 1440, height: 840)
        .preferredColorScheme(.dark)
        .onAppear { AppLocalization.shared.setPreviewLanguage(.english) }
}

#Preview("Serial Debug Tool") {
    ContentView()
        .frame(width: 1440, height: 840)
        .preferredColorScheme(.dark)
        .onAppear { AppLocalization.shared.setPreviewLanguage(.simplifiedChinese) }
}
#endif

#Preview("紧凑窗口 · 浅色") {
    ContentView()
        .frame(width: 920, height: 640)
        .preferredColorScheme(.light)
}

#Preview("紧凑窗口 · 深色") {
    ContentView()
        .frame(width: 920, height: 640)
        .preferredColorScheme(.dark)
}

#Preview("左右平铺 · 窄窗口") {
    ContentView()
        .frame(width: 700, height: 640)
}

#Preview("三分屏 · 窄窗口") {
    ContentView()
        .frame(width: 480, height: 640)
}

#if DEBUG
extension ContentView {
    fileprivate static func sshPreview() -> ContentView {
        let session = SerialSession()
        session.connectionMode = .ssh
        session.sshHost = "192.168.1.100"
        session.sshUsername = "pi"
        session.remotePath = "/dev/ttyUSB0"
        var view = ContentView()
        view._session = State(initialValue: session)
        return view
    }

    fileprivate static func compactConnectionsPreview(remote: Bool) -> some View {
        let view = remote ? sshPreview() : ContentView()
        return view.sidebar.frame(width: 300, height: 560)
    }

    fileprivate static func presetCommandsPreview() -> ContentView {
        var view = ContentView()
        view._sendMode = State(initialValue: .presets)
        return view
    }
}

#Preview("预设面板 · 窄窗口") {
    ContentView.presetCommandsPreview()
        .frame(width: 700, height: 640)
}

#Preview("SSH 远程串口") {
    ContentView.sshPreview()
        .frame(width: 1120, height: 780)
}

#Preview("三分屏 · 本地连接面板") {
    ContentView.compactConnectionsPreview(remote: false)
}

#Preview("三分屏 · SSH 连接面板") {
    ContentView.compactConnectionsPreview(remote: true)
}

#Preview("常规窗口 · 预设面板") {
    ContentView.presetCommandsPreview()
        .frame(width: 1120, height: 780)
}
#endif
