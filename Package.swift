// swift-tools-version:5.9
//
// QuotaHelm — SwiftPM manifest.
//
// QuotaCore and UsageCore are maintained independently; this manifest only
// wires them into the executable. Test targets are added when their folders
// contain Swift sources, so a partial checkout still builds and newly created
// test suites are picked up without edits here.

import PackageDescription
import Foundation

let packageDirectory = URL(fileURLWithPath: #filePath).deletingLastPathComponent()

func containsSwiftSources(_ relativePath: String) -> Bool {
    let directory = packageDirectory.appendingPathComponent(relativePath, isDirectory: true)
    guard let enumerator = FileManager.default.enumerator(
        at: directory,
        includingPropertiesForKeys: [.isRegularFileKey],
        options: [.skipsHiddenFiles]
    ) else { return false }
    for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
        return true
    }
    return false
}

var targets: [Target] = [
    .target(
        name: "QuotaCore",
        path: "Sources/QuotaCore"
    ),
    .target(
        name: "UsageCore",
        path: "Sources/UsageCore",
        linkerSettings: [.linkedLibrary("sqlite3")]
    ),
    .executableTarget(
        name: "AICopilot",
        dependencies: ["QuotaCore", "UsageCore"],
        path: "Sources/AICopilot",
        linkerSettings: [.linkedLibrary("sqlite3")]
    )
]

if containsSwiftSources("Tests/QuotaCoreTests") {
    targets.append(.testTarget(name: "QuotaCoreTests", dependencies: ["QuotaCore"], path: "Tests/QuotaCoreTests"))
}
if containsSwiftSources("Tests/UsageCoreTests") {
    targets.append(.testTarget(name: "UsageCoreTests", dependencies: ["UsageCore"], path: "Tests/UsageCoreTests"))
}
if containsSwiftSources("Tests/AICopilotTests") {
    targets.append(
        .testTarget(
            name: "AICopilotTests",
            dependencies: ["AICopilot", "QuotaCore", "UsageCore"],
            path: "Tests/AICopilotTests",
            linkerSettings: [.linkedLibrary("sqlite3")]
        )
    )
}

let package = Package(
    name: "QuotaHelm",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "AICopilot", targets: ["AICopilot"]),
        .library(name: "QuotaCore", targets: ["QuotaCore"]),
        .library(name: "UsageCore", targets: ["UsageCore"])
    ],
    targets: targets
)
