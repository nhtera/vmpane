// swift-tools-version:6.1
// VMPaneRemote: what the Mac app and the iPhone app say to each other, and the connection they say it over.
// Its tests are in VMPaneKit (VMPaneGatewayTests), where both ends can run.

import PackageDescription

let package = Package(
    name: "VMPaneRemote",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [.library(name: "VMPaneRemote", targets: ["VMPaneRemote"])],
    targets: [.target(name: "VMPaneRemote")],
    swiftLanguageModes: [.v6]
)
