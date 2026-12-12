import Foundation
import MatrixClient
import MatrixCrypto

enum MatrixClientForTests {
    /// Another viewer: a person at a Matrix viewer, as far as the server can tell.
    static func connect(port: UInt16, key: Data, token: String) -> MatrixClient {
        let c = MatrixClient(options: .init(host: "127.0.0.1", port: port, name: "person", kind: "native", identity: .generate(),
                                            pinnedServerKey: key, pairToken: token))
        c.connect()
        return c
    }
}
