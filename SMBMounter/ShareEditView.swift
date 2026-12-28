import SwiftUI

enum EditMode {
    case add
    case edit(SMBShare)
}

struct ShareEditView: View {
    let mode: EditMode
    let onSave: (SMBShare, String) throws -> Void
    
    @Environment(\.dismiss) var dismiss
    
    @State private var name: String = ""
    @State private var connectionProtocol: ShareProtocol = .smb
    @State private var webDAVScheme: WebDAVScheme = .https
    @State private var host: String = ""
    @State private var port: String = ""
    @State private var shareName: String = ""
    @State private var username: String = ""
    @State private var password: String = ""
    @State private var mountPoint: String = ""
    @State private var autoMount: Bool = true
    @State private var restrictAutoMountNetworks = false
    @State private var allowedIPv4Networks: [String] = []
    @State private var showPassword: Bool = false
    @State private var mountedAddress: String?
    @State private var showSaveError = false
    @State private var saveError = ""
    @State private var passwordReadError: String?
    
    var title: String {
        switch mode {
        case .add: return "Add Share"
        case .edit: return "Edit Share"
        }
    }
    
    var saveEnabled: Bool {
        !host.trimmingCharacters(in: .whitespaces).isEmpty &&
        !shareName.trimmingCharacters(in: .whitespaces).isEmpty &&
        portIsValid && (!restrictAutoMountNetworks || (!allowedIPv4Networks.isEmpty && allowedIPv4Networks.allSatisfy { IPv4Network($0) != nil }))
    }

    var portIsValid: Bool {
        guard connectionProtocol == .webdav else { return true }
        let trimmed = port.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let value = Int(trimmed) else { return false }
        return (1...65535).contains(value)
    }
    
    var body: some View {
        VStack(spacing: 0) {

            HStack {
                Text(title)
                    .font(.headline)
                Spacer()
            }
            .padding()
            
            Divider()
            
            Form {
                Section("General") {
                    HStack {
                        Text("Name")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        TextField("My Network Drive", text: $name)
                    }
                    
                    HStack {
                        Text("Protocol")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        Picker("", selection: $connectionProtocol) {
                            ForEach(ShareProtocol.allCases) { shareProtocol in
                                Text(shareProtocol.displayName).tag(shareProtocol)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.segmented)
                    }

                    HStack {
                        Text("Host / IP")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        TextField("192.168.1.100 or server.local", text: $host)
                    }

                    if connectionProtocol == .webdav {
                        HStack {
                            Text("WebDAV")
                                .frame(width: 100, alignment: .trailing)
                                .foregroundColor(.secondary)
                            Picker("", selection: $webDAVScheme) {
                                ForEach(WebDAVScheme.allCases) { scheme in
                                    Text(scheme.rawValue).tag(scheme)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                            .frame(width: 160)
                        }

                        HStack {
                            Text("Port")
                                .frame(width: 100, alignment: .trailing)
                                .foregroundColor(.secondary)
                            TextField("443", text: $port)
                                .multilineTextAlignment(.trailing)
                        }
                        if webDAVScheme == .http {
                            Label("HTTP is unencrypted. Use HTTPS on untrusted networks.", systemImage: "exclamationmark.triangle")
                                .font(.caption)
                                .foregroundColor(.orange)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    
                    HStack {
                        Text("Share Name")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        TextField("SharedFolder", text: $shareName)
                    }
                    
                    HStack {
                        Text("Mount Point")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        Text(mountPoint.isEmpty ? "/Volumes/\(shareName.isEmpty ? "ShareName" : shareName)" : mountPoint)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .foregroundColor(.secondary)
                            .textSelection(.enabled)
                    }
                    
                    HStack {
                        Text("Auto-Mount")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        Toggle("", isOn: $autoMount)
                            .labelsHidden()
                        Text("Automatically connect and reconnect on disconnect")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                
                Section("Credentials (optional)") {
                    HStack {
                        Text("Username")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        TextField("domain\\user or user", text: $username)
                            .autocorrectionDisabled()
                    }
                    
                    HStack {
                        Text("Password")
                            .frame(width: 100, alignment: .trailing)
                            .foregroundColor(.secondary)
                        if showPassword {
                            TextField("Password", text: $password)
                                .autocorrectionDisabled()
                        } else {
                            SecureField("Password", text: $password)
                        }
                        Button {
                            showPassword.toggle()
                        } label: {
                            Image(systemName: showPassword ? "eye.slash" : "eye")
                        }
                        .buttonStyle(.plain)
                        .foregroundColor(.secondary)
                    }
                    
                    Text("The password is securely stored in the macOS Keychain.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    if let passwordReadError {
                        Text(passwordReadError)
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                }
                
                Section("Auto-Mount Networks") {
                    Toggle("Restrict Auto-Mount to IPv4 networks", isOn: $restrictAutoMountNetworks)
                    if restrictAutoMountNetworks {
                        ForEach(allowedIPv4Networks.indices, id: \.self) { index in
                            HStack {
                                TextField("192.168.1.0/24", text: $allowedIPv4Networks[index])
                                if IPv4Network(allowedIPv4Networks[index]) == nil {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .foregroundColor(.orange)
                                        .help("Enter a valid IPv4 CIDR network")
                                }
                                Button { allowedIPv4Networks.remove(at: index) } label: {
                                    Image(systemName: "minus.circle")
                                }
                                .buttonStyle(.plain)
                                .help("Remove Network")
                            }
                        }
                        Button { allowedIPv4Networks.append("") } label: {
                            Label("Add Network", systemImage: "plus.circle")
                        }
                        Text("IP ranges do not verify server identity. Other networks can use the same range.")
                            .font(.caption)
                            .foregroundColor(.secondary)
                    }
                }
                if let address = visibleMountedAddress {
                    Section("Mounted Address") {
                        Text(address)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            
            Divider()
            
            HStack {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.escape)
                Spacer()
                Button("Save") {
                    do {
                        try save()
                        dismiss()
                    } catch {
                        saveError = error.localizedDescription
                        showSaveError = true
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!saveEnabled)
                .keyboardShortcut(.return)
            }
            .padding()
        }
        .frame(width: 500, height: 540)
        .alert("Could Not Save Share", isPresented: $showSaveError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError)
        }
        .onAppear(perform: loadExisting)
        .task {
            guard case .edit(let share) = mode else { return }
            mountedAddress = await ShareManager.shared.mountedAddress(for: share)
        }
        .onChange(of: connectionProtocol) { _, newValue in
            if newValue == .webdav && port.trimmingCharacters(in: .whitespaces).isEmpty {
                port = defaultWebDAVPort
            }
        }
        .onChange(of: webDAVScheme) { oldValue, newValue in
            let trimmed = port.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed == "\(oldValue.defaultPort)" {
                port = "\(newValue.defaultPort)"
            }
        }
    }
    
    func loadExisting() {
        if case .edit(let share) = mode {
            name = share.name
            connectionProtocol = share.connectionProtocol
            webDAVScheme = share.webDAVScheme
            host = share.host
            port = share.port > 0 ? "\(share.port)" : (share.connectionProtocol == .webdav ? defaultWebDAVPort : "")
            shareName = share.shareName
            username = share.username
            mountPoint = share.mountPoint
            autoMount = share.autoMount
            restrictAutoMountNetworks = share.restrictAutoMountNetworks
            allowedIPv4Networks = share.allowedIPv4Networks
            do {
                password = try KeychainHelper.shared.readPassword(for: share.id) ?? ""
                passwordReadError = nil
            } catch {
                passwordReadError = error.localizedDescription
            }
        }
    }

    private var visibleMountedAddress: String? {
        guard case .edit(let share) = mode,
              host == share.host, shareName == share.shareName, username == share.username,
              connectionProtocol == share.connectionProtocol,
              connectionProtocol != .webdav ||
                (webDAVScheme == share.webDAVScheme &&
                 effectiveWebDAVPort == (share.port > 0 ? share.port : share.webDAVScheme.defaultPort))
        else { return nil }
        return mountedAddress
    }

    var effectiveWebDAVPort: Int {
        Int(port.trimmingCharacters(in: .whitespaces)) ?? Int(defaultWebDAVPort) ?? 443
    }

    var defaultWebDAVPort: String {
        "\(webDAVScheme.defaultPort)"
    }

    func save() throws {
        let displayName = name.isEmpty ? "\(host)/\(shareName)" : name
        
        switch mode {
        case .add:
            var share = SMBShare(
                name: displayName,
                connectionProtocol: connectionProtocol,
                webDAVScheme: webDAVScheme,
                host: host,
                port: connectionProtocol == .webdav ? effectiveWebDAVPort : 0,
                shareName: shareName,
                username: username,
                mountPoint: mountPoint,
                autoMount: autoMount
            )
            share.restrictAutoMountNetworks = restrictAutoMountNetworks
            share.allowedIPv4Networks = allowedIPv4Networks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            try onSave(share, password)
            
        case .edit(var share):
            share.name = displayName
            share.connectionProtocol = connectionProtocol
            share.webDAVScheme = webDAVScheme
            share.host = host
            share.port = connectionProtocol == .webdav ? effectiveWebDAVPort : 0
            share.shareName = shareName
            share.username = username
            share.mountPoint = mountPoint
            share.autoMount = autoMount
            share.restrictAutoMountNetworks = restrictAutoMountNetworks
            share.allowedIPv4Networks = allowedIPv4Networks.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            try onSave(share, password)
        }
    }
}

#Preview {
    ShareEditView(mode: .add) { _, _ in }
}
