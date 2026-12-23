import Foundation
import Security

public enum CodeCheckError: Error, CustomStringConvertible, Equatable {
    case unsigned(String)
    case adHoc
    case invalid(String)
    case bundle(String)

    public var description: String {
        switch self {
        case .unsigned(let why): return "this copy of Matrix is not signed (\(why)), so an update could not be checked: updating is off"
        case .adHoc: return "this copy of Matrix has an ad-hoc signature, which no other build can match: updating is off"
        case .invalid(let why): return "the update's code signature is not acceptable: \(why)"
        case .bundle(let why): return "the update is not the promised app: \(why)"
        }
    }
}

/// The code-signature side of installing: what the running app requires of its successor, and
/// whether a downloaded bundle meets it.
public enum CodeCheck {
    /// The running app's designated requirement. An ad-hoc signature has none worth the name
    /// (it is its own hash), so updating is off for such builds.
    public static func runningRequirement() throws -> SecRequirement {
        var me: SecCode?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me else { throw CodeCheckError.unsigned("no code object") }
        var staticMe: SecStaticCode?
        guard SecCodeCopyStaticCode(me, [], &staticMe) == errSecSuccess, let staticMe else { throw CodeCheckError.unsigned("no static code") }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticMe, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { throw CodeCheckError.unsigned("no signing information") }
        let flags = (dict[kSecCodeInfoFlags as String] as? NSNumber)?.uint32Value ?? 0
        if flags & SecCodeSignatureFlags.adhoc.rawValue != 0 { throw CodeCheckError.adHoc }
        guard dict[kSecCodeInfoIdentifier as String] != nil else { throw CodeCheckError.unsigned("no identifier") }
        var req: SecRequirement?
        guard SecCodeCopyDesignatedRequirement(staticMe, [], &req) == errSecSuccess, let req else { throw CodeCheckError.unsigned("no designated requirement") }
        return req
    }

    public static func requirement(_ text: String) throws -> SecRequirement {
        var req: SecRequirement?
        let status = SecRequirementCreateWithString(text as CFString, [], &req)
        guard status == errSecSuccess, let req else { throw CodeCheckError.invalid("bad requirement \(text) (\(status))") }
        return req
    }

    public static func describe(_ req: SecRequirement) -> String {
        var text: CFString?
        SecRequirementCopyString(req, [], &text)
        return (text as String?) ?? "?"
    }

    /// The bundle at `app` is validly signed, all of it (strict, nested code, every architecture),
    /// and satisfies `requirement`, if there is one.
    public static func validate(app: URL, requirement: SecRequirement?) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { throw CodeCheckError.invalid("cannot read \(app.lastPathComponent)") }
        let flags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckNestedCode | kSecCSCheckAllArchitectures)
        var error: Unmanaged<CFError>?
        let status = SecStaticCodeCheckValidityWithErrors(code, flags, requirement, &error)
        guard status == errSecSuccess else {
            let why = error?.takeRetainedValue().localizedDescription ?? (SecCopyErrorMessageString(status, nil) as String?) ?? "\(status)"
            throw CodeCheckError.invalid(why)
        }
    }

    /// The bundle's identifier, marketing version and build are exactly the ones expected.
    public static func checkBundle(app: URL, identifier: String, version: String, build: String?) throws {
        let plist = app.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw CodeCheckError.bundle("no Info.plist")
        }
        let id = info["CFBundleIdentifier"] as? String, v = info["CFBundleShortVersionString"] as? String
        guard id == identifier else { throw CodeCheckError.bundle("its identifier is \(id ?? "missing"), not \(identifier)") }
        guard v == version else { throw CodeCheckError.bundle("its version is \(v ?? "missing"), the manifest says \(version)") }
        if let build {
            let b = info["CFBundleVersion"] as? String
            guard b == build else { throw CodeCheckError.bundle("its build is \(b ?? "missing"), expected \(build)") }
        }
    }
}
