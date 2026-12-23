// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Matrix",
    platforms: [.macOS("26.0")],
    targets: [
        .target(name: "MatrixProtocol"),
        .target(name: "MatrixCrypto", dependencies: ["MatrixProtocol"]),
        .target(name: "MatrixHID", dependencies: ["MatrixProtocol"]),
        .target(name: "MatrixTransport", dependencies: ["MatrixProtocol", "MatrixCrypto"]),
        .testTarget(name: "MatrixTransportTests", dependencies: ["MatrixTransport"]),
        .target(name: "MatrixMedia", dependencies: ["MatrixProtocol", "MatrixTransport"]),
        .testTarget(name: "MatrixMediaTests", dependencies: ["MatrixMedia"]),
        .target(name: "MatrixServerCore", dependencies: ["MatrixProtocol", "MatrixCrypto", "MatrixTransport", "MatrixMedia", "MatrixHID"]),
        .target(name: "MatrixClient", dependencies: ["MatrixProtocol", "MatrixCrypto", "MatrixTransport"]),
        .target(name: "MatrixServerMain", dependencies: ["MatrixServerCore", "MatrixUpdate", "MatrixProtocol", "MatrixCrypto", "MatrixMedia", "MatrixHID"]),
        .executableTarget(name: "matrix-server", dependencies: ["MatrixServerMain"]),
        .executableTarget(name: "matrix-probe", dependencies: ["MatrixClient", "MatrixMedia", "MatrixProtocol", "MatrixCrypto", "MatrixTransport"]),
        .target(name: "MatrixUpdate"),
        .testTarget(name: "MatrixUpdateTests", dependencies: ["MatrixUpdate"]),
        .executableTarget(name: "MatrixViewer", dependencies: ["MatrixUpdate", "MatrixServerMain", "MatrixServerCore", "MatrixClient", "MatrixMedia", "MatrixHID", "MatrixProtocol", "MatrixCrypto", "MatrixTransport"]),
        .testTarget(name: "MatrixViewerTests", dependencies: ["MatrixViewer"]),
        .target(name: "MatrixAgent", dependencies: ["MatrixHID", "MatrixClient", "MatrixMedia", "MatrixProtocol", "MatrixCrypto", "MatrixTransport"]),
        .executableTarget(name: "matrix-mcp", dependencies: ["MatrixAgent"]),
        .testTarget(name: "MatrixAgentTests", dependencies: ["MatrixAgent", "MatrixServerCore", "MatrixClient", "MatrixMedia", "MatrixHID", "MatrixProtocol"]),
        .executableTarget(name: "matrix-vectors", dependencies: ["MatrixHID", "MatrixProtocol"]),
        .testTarget(name: "MatrixServerTests", dependencies: ["MatrixServerCore", "MatrixClient", "MatrixMedia", "MatrixHID"]),
        .testTarget(name: "MatrixHIDTests", dependencies: ["MatrixHID", "MatrixProtocol"]),
        .testTarget(name: "MatrixProtocolTests", dependencies: ["MatrixProtocol"]),
        .testTarget(name: "MatrixCryptoTests", dependencies: ["MatrixCrypto", "MatrixProtocol"]),
    ]
)
