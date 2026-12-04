// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "AnyDiagnostics", platforms: [.iOS(.v15), .macOS(.v12)],
    products: [.library(name: "AnyDiagnostics", targets: ["AnyDiagnostics"])],
    targets: [.target(name: "AnyDiagnostics"), .testTarget(name: "AnyDiagnosticsTests", dependencies: ["AnyDiagnostics"])])
