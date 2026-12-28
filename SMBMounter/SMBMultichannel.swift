import Foundation
import Security

enum SMBMultichannel {
    enum ChangeResult: Sendable {
        case success
        case cancelled
        case failure(String)
    }

    static var isEnabled: Bool {
        guard let contents = try? String(contentsOfFile: "/etc/nsmb.conf", encoding: .utf8) else {
            return true
        }
        var inDefault = false
        var enabled = true
        for line in contents.components(separatedBy: .newlines) {
            let value = line.trimmingCharacters(in: .whitespaces)
            if value.hasPrefix("[") {
                inDefault = value == "[default]"
            } else if inDefault {
                let parts = value.split(separator: "=", maxSplits: 1)
                if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "mc_on" {
                    enabled = parts[1].trimmingCharacters(in: .whitespaces).lowercased() != "no"
                }
            }
        }
        return enabled
    }

    nonisolated static func setEnabled(_ enabled: Bool) -> ChangeResult {
        let command = """
        set -eu
        path=/etc/nsmb.conf
        tmp=$(/usr/bin/mktemp /etc/nsmb.conf.XXXXXXXX)
        trap '/bin/rm -f "$tmp"' EXIT
        if [ -e "$path" ]; then
            /bin/cp -p "$path" "$tmp"
            input="$path"
        else
            /bin/chmod 644 "$tmp"
            input=/dev/null
        fi
        /usr/bin/awk -v setting=\(enabled ? "yes" : "no") '
        /^[[:space:]]*\\[/ {
            active = ($0 ~ /^[[:space:]]*\\[default\\][[:space:]]*$/)
            print
            if (active && !found) {
                print "mc_on=" setting
                found = 1
            }
            next
        }
        active && /^[[:space:]]*mc_on[[:space:]]*=/ { next }
        { print }
        END {
            if (!found) {
                print ""
                print "[default]"
                print "mc_on=" setting
            }
        }' "$input" > "$tmp"
        /bin/mv -f "$tmp" "$path"
        """
        var authorization: AuthorizationRef?
        let creation = AuthorizationCreate(nil, nil, [], &authorization)
        guard creation == errAuthorizationSuccess, let authorization else {
            return .failure("Could not request administrator authorization (error \(creation)).")
        }
        defer { AuthorizationFree(authorization, .destroyRights) }

        guard let flag = strdup("-c") else {
            return .failure("Could not prepare the configuration update.")
        }
        defer { free(flag) }
        guard let script = strdup(command + "\nprintf 'SMBMounterUpdated\\n'") else {
            return .failure("Could not prepare the configuration update.")
        }
        defer { free(script) }
        typealias Execute = @convention(c) (
            AuthorizationRef, UnsafePointer<CChar>, UInt32,
            UnsafePointer<UnsafeMutablePointer<CChar>?>, UnsafeMutablePointer<UnsafeMutablePointer<FILE>?>
        ) -> OSStatus
        guard let framework = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY) else {
            return .failure("Administrator authorization is unavailable.")
        }
        defer { dlclose(framework) }
        guard let symbol = dlsym(framework, "AuthorizationExecuteWithPrivileges") else {
            return .failure("Administrator authorization is unavailable.")
        }
        let execute = unsafeBitCast(symbol, to: Execute.self)
        var arguments: [UnsafeMutablePointer<CChar>?] = [flag, script, nil]
        var output: UnsafeMutablePointer<FILE>?
        let status = "/bin/sh".withCString { shell in
            execute(authorization, shell, 0, &arguments, &output)
        }
        if status == errAuthorizationCanceled { return .cancelled }
        guard status == errAuthorizationSuccess, let output else {
            return .failure("Could not update the SMB configuration (authorization error \(status)).")
        }
        defer { fclose(output) }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let count = fread(&buffer, 1, buffer.count, output)
            if count == 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard String(decoding: data, as: UTF8.self) == "SMBMounterUpdated\n" else {
            return .failure("Could not write /etc/nsmb.conf.")
        }
        return .success
    }
}
