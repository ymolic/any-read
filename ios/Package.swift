// swift-tools-version: 6.0

import Foundation
import PackageDescription

let adhocOTAEnabled = ProcessInfo.processInfo.environment["ANYREAD_ENABLE_ADHOC_OTA"] == "1"

let package = Package(
    name: "any-read-ios",
    platforms: [
        .iOS(.v15),
    ],
    products: [
        .library(
            name: "any_read_ios",
            targets: ["any_read_ios"]
        ),
    ],
    dependencies: [.package(path: "Vendor/AnyDiagnostics")],
    targets: [
        .target(
            name: "any_read_ios",
            dependencies: [.product(name: "AnyDiagnostics", package: "AnyDiagnostics")],
            resources: [
                .copy("Resources/ecdict_core.sqlite"),
            ],
            swiftSettings: adhocOTAEnabled ? [.define("ENABLE_ADHOC_OTA")] : [],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("MediaPlayer"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("Vision"),
                .linkedFramework("VisionKit"),
                .linkedFramework("PhotosUI"),
                .linkedFramework("WidgetKit"),
                .linkedLibrary("sqlite3"),
            ]
        ),
    ]
)
