import Foundation

/// Multi-environment atomic bulk import review comparing one imported `.env`
/// source against an explicitly chosen set of existing target environments.
struct MultiEnvImportReview: Identifiable, Sendable {
	static let maxProjectPayloadBytes = VaultConstants.maxVaultSizeWarning
	static let maxTransactionOperations = 32

	struct ValidationSummary: Equatable, Sendable {
		let perEnvironment: [String: EnvFileImportReview.ValidationSummary]
		let preflightError: String?
		let totalOutcome: EnvFileImportReview.Outcome

		var isBlocked: Bool {
			preflightError != nil || perEnvironment.values.contains(where: \.isBlocked)
		}

		var blockingCount: Int {
			perEnvironment.values.reduce(0) { $0 + $1.blockingCount } + (preflightError == nil ? 0 : 1)
		}
	}

	let id: UUID
	let projectId: String
	let projectName: String
	let projectPath: String
	let schemaFolder: String
	/// Explicitly selected canonical target environments in display order.
	let environments: [String]
	let perEnvironment: [String: EnvFileImportReview]
	let source: EnvImportSource
	let sessionGeneration: Int
	let imported: ImportedEnvFile
	let allEnvironments: [String: [String: String]]
	let schemaSnapshot: VaultSchemaWriteGate.Snapshot?
	let schemaStateError: String?
	let allBrokeredKeys: [String: Set<String>]
	let sensitiveEnvironments: Set<String>
	var characters: [String: ValueCharacterChecker.Inspection] = [:]

	static func isProductionClassEnvironment(_ env: String, sensitiveEnvironments: Set<String>) -> Bool {
		if sensitiveEnvironments.contains(env) { return true }
		let lower = env.lowercased()
		return lower == "live" || lower == "prod" || lower == "production"
	}

	var productionTargetEnvironments: [String] {
		environments.filter { Self.isProductionClassEnvironment($0, sensitiveEnvironments: sensitiveEnvironments) }
	}

	var requiresProductionConfirmation: Bool {
		!productionTargetEnvironments.isEmpty
	}

	init(
		id: UUID,
		project: VaultProject,
		schemaFolder: String? = nil,
		environments targetEnvironments: [String],
		source: EnvImportSource,
		sessionGeneration: Int,
		imported: ImportedEnvFile,
		schemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil,
		schemaStateError: String? = nil,
		allBrokeredKeys: [String: Set<String>] = [:],
		sensitiveEnvironments: Set<String> = []
	) throws {
		let deduped = targetEnvironments.reduce(into: [String]()) { acc, env in
			if !acc.contains(env) { acc.append(env) }
		}
		guard !deduped.isEmpty else {
			throw EnvFileImportError.targetUnavailable
		}
		var reviews: [String: EnvFileImportReview] = [:]
		for env in deduped {
			reviews[env] = try EnvFileImportReview(
				id: id,
				project: project,
				environment: env,
				creating: false,
				source: source,
				sessionGeneration: sessionGeneration,
				imported: imported,
				schemaSnapshot: schemaSnapshot,
				schemaStateError: schemaStateError,
				allBrokeredKeys: allBrokeredKeys
			)
		}
		self.id = id
		self.projectId = project.id
		self.projectName = project.name
		self.projectPath = project.path
		self.schemaFolder = schemaFolder ?? project.path
		self.environments = deduped
		self.perEnvironment = reviews
		self.source = source
		self.sessionGeneration = sessionGeneration
		self.imported = imported
		self.allEnvironments = project.environments
		self.schemaSnapshot = schemaSnapshot
		self.schemaStateError = schemaStateError
		self.allBrokeredKeys = allBrokeredKeys
		self.sensitiveEnvironments = sensitiveEnvironments
	}

	func baselinesByEnvironment() -> [String: [String: String]] {
		perEnvironment.mapValues(\.baseline)
	}

	func mergedEnvironments(
		replacingByEnv: [String: Set<String>] = [:],
		skippingByEnv: [String: Set<String>] = [:]
	) -> [String: [String: String]] {
		var merged = allEnvironments
		for env in environments {
			guard let envReview = perEnvironment[env] else { continue }
			let replacing = replacingByEnv[env] ?? []
			let skipping = skippingByEnv[env] ?? []
			var next = envReview.baseline
			for key in envReview.writtenKeys(replacing: replacing, skipping: skipping) {
				if let value = imported.secrets[key] {
					next[key] = value
				}
			}
			merged[env] = next
		}
		return merged
	}

	private struct KeychainPayloadEnvelope: Encodable {
		let environments: [String: [String: String]]
	}

	static func preflightLimits(
		mergedEnvironments: [String: [String: String]],
		targetEnvironmentCount: Int
	) -> String? {
		// One project values update + metadata + journal operations; guard against huge multi-env batches.
		if targetEnvironmentCount + 2 > maxTransactionOperations {
			return "Too many target environments (\(targetEnvironmentCount)) for one atomic transaction (maximum \(maxTransactionOperations - 2))."
		}
		guard var encoded = try? JSONEncoder().encode(KeychainPayloadEnvelope(environments: mergedEnvironments)) else {
			return "Could not encode the combined project payload to verify size limits."
		}
		defer {
			if !encoded.isEmpty {
				encoded.resetBytes(in: 0..<encoded.count)
			}
		}
		if encoded.count > maxProjectPayloadBytes {
			let kb = (encoded.count + 1023) / 1024
			let capKB = maxProjectPayloadBytes / 1024
			return "Combined project payload (\(kb) KiB) exceeds the \(capKB) KiB Keychain item limit. Deselect some keys or environments and try again."
		}
		return nil
	}

	func validation(
		replacingByEnv: [String: Set<String>] = [:],
		skippingByEnv: [String: Set<String>] = [:]
	) -> ValidationSummary {
		var perEnvSummary: [String: EnvFileImportReview.ValidationSummary] = [:]
		var totalAdded = 0
		var totalReplaced = 0
		var totalKept = 0
		var totalSkipped = 0
		var totalBlocked = 0

		for env in environments {
			if Task.isCancelled {
				return ValidationSummary(
					perEnvironment: perEnvSummary,
					preflightError: nil,
					totalOutcome: EnvFileImportReview.Outcome(
						added: totalAdded,
						replaced: totalReplaced,
						kept: totalKept,
						skipped: totalSkipped,
						blocked: totalBlocked
					)
				)
			}
			guard let review = perEnvironment[env] else { continue }
			let replacing = replacingByEnv[env] ?? []
			let skipping = skippingByEnv[env] ?? []
			perEnvSummary[env] = review.validation(replacing: replacing, skipping: skipping)
			let outcome = review.outcome(replacing: replacing, skipping: skipping)
			totalAdded += outcome.added
			totalReplaced += outcome.replaced
			totalKept += outcome.kept
			totalSkipped += outcome.skipped
			totalBlocked += outcome.blocked
		}
		if Task.isCancelled {
			return ValidationSummary(
				perEnvironment: perEnvSummary,
				preflightError: nil,
				totalOutcome: EnvFileImportReview.Outcome(
					added: totalAdded,
					replaced: totalReplaced,
					kept: totalKept,
					skipped: totalSkipped,
					blocked: totalBlocked
				)
			)
		}

		let merged = mergedEnvironments(replacingByEnv: replacingByEnv, skippingByEnv: skippingByEnv)
		let preflight = Self.preflightLimits(
			mergedEnvironments: merged,
			targetEnvironmentCount: environments.count
		)

		return ValidationSummary(
			perEnvironment: perEnvSummary,
			preflightError: preflight,
			totalOutcome: EnvFileImportReview.Outcome(
				added: totalAdded,
				replaced: totalReplaced,
				kept: totalKept,
				skipped: totalSkipped,
				blocked: totalBlocked
			)
		)
	}
}
