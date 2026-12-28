import SwiftUI
import ServiceManagement

struct ContentView: View {
    @EnvironmentObject var manager: ShareManager
    @State private var showAddSheet = false
    @State private var loginItemStatus = SMAppService.mainApp.status
    @State private var multichannelEnabled = SMBMultichannel.isEnabled
    @State private var changingMultichannel = false
    @State private var editingShare: SMBShare? = nil
    @ObservedObject private var updates = AppUpdateController.shared
    
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Image(systemName: "externaldrive.fill.badge.wifi")
                    .font(.title2)
                    .foregroundColor(.accentColor)
                Text("SMBMounter")
                    .font(.headline)
                Spacer()
                Button {
                    manager.mountAllAutoShares()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.plain)
                .help("Connect all Auto-Shares")
                
                Button {
                    showAddSheet = true
                } label: {
                    Image(systemName: "plus.circle.fill")
                        .font(.title2)
                }
                .buttonStyle(.plain)
                .help("Add Share")
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            if manager.shares.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "externaldrive.badge.wifi")
                        .font(.system(size: 48))
                        .foregroundColor(.secondary)
                    Text("No shares configured")
                        .font(.headline)
                        .foregroundColor(.secondary)
                    Text("Click + to add an SMB/WebDAV share")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Add Share") {
                        showAddSheet = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                List {
                    ForEach($manager.shares) { $share in
                        ShareRowView(share: $share)
                            .contextMenu {
                                Button("Edit") { editingShare = share }
                                Divider()
                                Button("Connect now") { manager.mount(share) }
                                Button("Disconnect") { manager.unmount(share) }
                                Divider()
                                Button("Open in Finder") { manager.openInFinder(share) }
                                Divider()
                                Button("Delete", role: .destructive) { removeShares([share]) }
                            }
                    }
                    .onDelete { indices in
                        removeShares(indices.map { manager.shares[$0] })
                    }
                    .onMove { source, destination in
                        manager.moveShares(from: source, to: destination)
                    }
                }
                .listStyle(.plain)
            }
            
            Divider()
            
            HStack {
                Circle()
                    .fill(overallStatusColor)
                    .frame(width: 8, height: 8)
                Text(overallStatusText)
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Text("Version \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown")")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .fixedSize()
                Menu {
                    Button("Check for Updates...") {
                        AppDelegate.shared?.popover?.close()
                        updates.check()
                    }
                        .disabled(updates.checking)
                    Toggle("Automatically Check for Updates", isOn: $updates.automaticChecks)
                    if let update = updates.available {
                        Button("Download Version \(update.version)") {
                            NSWorkspace.shared.open(update.downloadURL)
                        }
                    }
                    Divider()
                    Toggle("Open at Login", isOn: Binding(
                        get: { loginItemStatus == .enabled || loginItemStatus == .requiresApproval },
                        set: setOpenAtLogin
                    ))
                    if loginItemStatus == .requiresApproval {
                        Button("Approve in System Settings...") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                    }
                    Divider()
                    Toggle("Enable SMB Multichannel", isOn: Binding(
                        get: { multichannelEnabled },
                        set: setMultichannel
                    ))
                    .disabled(changingMultichannel)
                } label: {
                    Image(systemName: "gearshape")
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Settings")
                Button("Quit") {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.bordered)
                .font(.caption)
                .foregroundColor(.secondary)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
        .frame(width: 400, height: 480)
        .sheet(isPresented: $showAddSheet) {
            ShareEditView(mode: .add) { share, password in
                try manager.addShare(share, password: password)
            }
        }
        .sheet(item: $editingShare) { share in
            ShareEditView(mode: .edit(share)) { updatedShare, password in
                try manager.updateShare(updatedShare, password: password)
            }
        }
        .onAppear {
            loginItemStatus = SMAppService.mainApp.status
            multichannelEnabled = SMBMultichannel.isEnabled
            manager.updateMountStatuses()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginItemStatus = SMAppService.mainApp.status
            multichannelEnabled = SMBMultichannel.isEnabled
        }
    }

    private func setMultichannel(_ enabled: Bool) {
        guard !changingMultichannel else { return }
        changingMultichannel = true
        AppDelegate.shared?.popover?.close()
        Task {
            let result = await Task.detached {
                SMBMultichannel.setEnabled(enabled)
            }.value
            multichannelEnabled = SMBMultichannel.isEnabled
            changingMultichannel = false
            let alert = NSAlert()
            switch result {
            case .success:
                alert.messageText = "SMB Multichannel Updated"
                alert.informativeText = "This setting applies to all SMB connections on this Mac. Disconnect and reconnect existing SMB shares to apply the change."
            case .cancelled:
                return
            case .failure(let message):
                alert.messageText = "Could not change SMB Multichannel"
                alert.informativeText = message
            }
            alert.addButton(withTitle: "OK")
            updates.present(alert) { _ in }
        }
    }

    private func removeShares(_ shares: [SMBShare]) {
        do {
            for share in shares { try manager.removeShare(share) }
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could Not Delete Share"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            updates.present(alert) { _ in }
        }
    }

    private func setOpenAtLogin(_ enabled: Bool) {
        let service = SMAppService.mainApp
        defer { loginItemStatus = service.status }
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            if enabled && service.status == .requiresApproval {
                SMAppService.openSystemSettingsLoginItems()
                return
            }
            let alert = NSAlert()
            alert.messageText = "Could not change Open at Login"
            alert.informativeText = error.localizedDescription
            alert.addButton(withTitle: "OK")
            updates.present(alert) { _ in }
        }
    }
    
    var overallStatusColor: Color {
        if manager.shares.allSatisfy({ $0.status == .mounted || !$0.autoMount }) { return .green }
        if manager.shares.contains(where: { $0.status == .error }) { return .red }
        if manager.shares.contains(where: { $0.status == .connecting }) { return .yellow }
        return .orange
    }
    
    var overallStatusText: String {
        let mounted = manager.shares.filter { $0.status == .mounted }.count
        let total = manager.shares.count
        return "\(mounted)/\(total) connected"
    }
    
}
