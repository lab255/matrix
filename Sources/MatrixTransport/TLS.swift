import Foundation
import Network
import Security

/// TLS is optional and exists for browsers, which only expose WebCrypto and WebCodecs on secure
/// pages. It adds no security the protocol relies on: authentication and confidentiality come
/// from the encrypted session inside it.
public enum TransportTLS {
    public enum TLSError: Error, CustomStringConvertible {
        case unreadable(String), importFailed(OSStatus), noIdentity
        public var description: String {
            switch self {
            case .unreadable(let p): return "cannot read certificate file \(p)"
            case .importFailed(let s): return "cannot import the PKCS#12 file (status \(s)); check the password"
            case .noIdentity: return "the PKCS#12 file contains no certificate with a private key"
            }
        }
    }

    /// Load a certificate and private key from a PKCS#12 file.
    public static func identity(p12Path: String, password: String) throws -> sec_identity_t {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: (p12Path as NSString).expandingTildeInPath)) else { throw TLSError.unreadable(p12Path) }
        var options: [CFString: Any] = [kSecImportExportPassphrase: password]
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly] = true }      // do not add it to the user's keychain
        var items: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess else { throw TLSError.importFailed(status) }
        guard let first = (items as? [[CFString: Any]])?.first, let any = first[kSecImportItemIdentity] else { throw TLSError.noIdentity }
        let identity = any as! SecIdentity
        guard let sec = sec_identity_create(identity) else { throw TLSError.noIdentity }
        return sec
    }

    public static func serverOptions(_ identity: sec_identity_t) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
        return tls
    }

    /// Client options that accept any certificate. The server is authenticated by its pinned server key instead.
    public static func clientOptionsTrustingNoise() -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, DispatchQueue.global())
        return tls
    }
}
