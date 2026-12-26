// Who is asking? The kernel supplies the connected process and its signature proves the app.
// Nothing in a request can change either, so a request never says who it's from. — Claude Opus 5.6
import CryptoKit
import Darwin
import Foundation
import Security

struct PlaybackPeer: Equatable {
    /// The exact signing requirement this app met. A saved choice applies only to this.
    let rule: String
    let name: String
    /// Apple-issued Team ID. Empty if Apple can't vouch for the developer.
    let team: String

    static func key(_ rule: String) -> String {
        SHA256.hash(data: Data(rule.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func connected(_ fd: Int32) -> Self? {
        var uid: uid_t = 0, gid: gid_t = 0
        var token = audit_token_t(), size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
              getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == MemoryLayout<audit_token_t>.size else { return nil }
        let attributes = [kSecGuestAttributeAudit: withUnsafeBytes(of: token) { Data($0) }] as CFDictionary
        var guest: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess, let guest else { return nil }
        return running(guest)
    }

    /// The Team ID of this app, or empty for a local build that Apple can't vouch for.
    static func ownTeam() -> String {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return "" }
        return running(code)?.team ?? ""
    }

    private static func running(_ code: SecCode) -> Self? {
        var disk: SecStaticCode?
        // Also fails if the file was replaced after the process started.
        guard SecCodeCheckValidity(code, [], nil) == errSecSuccess,
              SecCodeCopyStaticCode(code, [], &disk) == errSecSuccess, let disk else { return nil }
        return identity(disk) { SecCodeCheckValidity(code, [], $0) == errSecSuccess }
    }

    static func identity(_ code: SecStaticCode, meets: (SecRequirement) -> Bool) -> Self? {
        func passes(_ rule: String) -> Bool {
            var requirement: SecRequirement?
            guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
                  let requirement else { return false }
            return meets(requirement)
        }
        // A shell or Apple's Python can run any script. Allowing one would allow them all.
        guard !passes("anchor apple") else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
              let fields = information as? [String: Any],
              let hash = fields[kSecCodeInfoUnique as String] as? Data else { return nil }
        let identifier = fields[kSecCodeInfoIdentifier as String] as? String ?? ""
        // Xcode also ships locally signed tools that host arbitrary code.
        // Never let one blanket approval cover every project it runs.
        guard !identifier.lowercased().hasPrefix("com.apple.") else { return nil }
        let name = title(code) ?? identifier
        // A Team ID in the signature is only a claim until Apple's certificate matches it.
        if let team = fields[kSecCodeInfoTeamIdentifier as String] as? String,
           team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
           identifier.range(of: "^[A-Za-z0-9.-]{1,160}$", options: .regularExpression) != nil {
            let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
            if passes(rule) { return Self(rule: rule, name: name, team: team) }
        }
        // Without that proof, a choice covers just this one build.
        let rule = "cdhash H\"" + hash.map { String(format: "%02x", $0) }.joined() + "\""
        return passes(rule) ? Self(rule: rule, name: name, team: "") : nil
    }

    // Name the app a helper belongs to. This is only for people to read.
    private static func title(_ code: SecStaticCode) -> String? {
        var location: CFURL?
        guard SecCodeCopyPath(code, [], &location) == errSecSuccess, let url = location as URL? else { return nil }
        var app = URL(fileURLWithPath: "/")
        for part in url.pathComponents.dropFirst() {
            app.appendPathComponent(part)
            if part.hasSuffix(".app") {
                let info = Bundle(url: app)?.infoDictionary
                return clean(info?["CFBundleDisplayName"] as? String ?? info?["CFBundleName"] as? String ??
                             app.deletingPathExtension().lastPathComponent)
            }
        }
        return clean(url.lastPathComponent)
    }
    static func clean(_ name: String) -> String? {
        let hidden = CharacterSet.controlCharacters.union(.newlines).union(.illegalCharacters)
        let text = String(String.UnicodeScalarView(name.unicodeScalars.filter { !hidden.contains($0) }))
            .trimmingCharacters(in: .whitespaces)
        return text.isEmpty ? nil : String(text.prefix(60))
    }
}
