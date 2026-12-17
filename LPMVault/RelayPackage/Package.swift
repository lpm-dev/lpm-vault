// swift-tools-version: 6.2

import PackageDescription

let package = Package(
	name: "LPMVaultRelay",
	platforms: [
		.macOS(.v14),
	],
	targets: [
		.binaryTarget(name: "LPMRelayCore", path: "LPMRelayCore.xcframework"),
		.executableTarget(
			name: "LPMVaultRelay",
			dependencies: ["LPMRelayCore"],
			path: "Sources"
		),
		.testTarget(
			name: "LPMVaultRelayTests",
			dependencies: ["LPMVaultRelay"],
			path: "Tests"
		),
	]
)
