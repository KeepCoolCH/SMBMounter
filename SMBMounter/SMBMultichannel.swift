import Foundation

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
        let script = """
        on run argv
            try
                do shell script (item 1 of argv) with administrator privileges
            on error errorMessage number errorNumber
                if errorNumber is -128 then return "cancelled"
                error errorMessage number errorNumber
            end try
        end run
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script, command]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        do {
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let message = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if process.terminationStatus != 0 {
                return .failure(message)
            }
            return message == "cancelled" ? .cancelled : .success
        } catch {
            return .failure(error.localizedDescription)
        }
    }
}
