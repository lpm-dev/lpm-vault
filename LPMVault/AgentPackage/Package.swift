// swift-tools-version: 6.2

import PackageDescription

let package = Package(
	name: "LPMVaultAgent",
	platforms: [
		.macOS(.v14),
	],
	targets: [
		.binaryTarget(name: "LPMAgentCore", path: "LPMAgentCore.xcframework"),
		.executableTarget(
			name: "LPMVaultAgent",
			dependencies: ["LPMAgentCore"],
			path: "Sources",
			linkerSettings: [
				.linkedFramework("IOKit"),
				.linkedFramework("LocalAuthentication"),
				.linkedFramework("Security"),
				.linkedFramework("UserNotifications"),
			]
		),
		.testTarget(
			name: "LPMVaultAgentTests",
			dependencies: ["LPMVaultAgent"],
			path: "Tests"
		),
	]
)
