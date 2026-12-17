// swift-tools-version: 6.2

import PackageDescription

let package = Package(
	name: "LPMVault",
	platforms: [
		.macOS(.v14),
	],
	dependencies: [
		.package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.0"),
	],
	targets: [
		.binaryTarget(name: "LPMEnv", path: "Vendor/EnvEngine/LPMEnv.xcframework"),
		.binaryTarget(name: "LPMAgentCore", path: "Vendor/AgentCore/LPMAgentCore.xcframework"),
		.binaryTarget(name: "LPMRelayCore", path: "Vendor/RelayCore/LPMRelayCore.xcframework"),
		.executableTarget(
			name: "LPMVault",
			dependencies: [.product(name: "Sparkle", package: "Sparkle"), "LPMEnv"],
			path: "Sources",
			resources: [
				.process("Assets.xcassets"),
				.copy("Resources"),
			]
		),
		.executableTarget(
			name: "LPMVaultAgent",
			dependencies: ["LPMAgentCore"],
			path: "AgentSources",
			linkerSettings: [
				.linkedFramework("IOKit"),
				.linkedFramework("LocalAuthentication"),
				.linkedFramework("Security"),
				.linkedFramework("UserNotifications"),
			]
		),
		.executableTarget(
			name: "LPMVaultRelay",
			dependencies: ["LPMRelayCore"],
			path: "RelaySources"
		),
		.testTarget(
			name: "LPMVaultTests",
			dependencies: ["LPMVault"],
			path: "Tests",
			exclude: ["Fixtures"]
		),
		.testTarget(
			name: "LPMVaultAgentTests",
			dependencies: ["LPMVaultAgent"],
			path: "AgentTests"
		),
		.testTarget(
			name: "LPMVaultRelayTests",
			dependencies: ["LPMVaultRelay"],
			path: "RelayTests"
		),
	]
)
