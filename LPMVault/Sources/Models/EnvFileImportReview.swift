import Foundation

struct EnvFileImportReview: Identifiable, Sendable {
	enum Change: String, Sendable {
		case added = "New"
		case changed = "Different value"
		case unchanged = "Unchanged"
		case blocked = "Blocked"
	}

	struct ValidationSummary: Equatable, Sendable {
		let blockingByKey: [String: [RustSchemaEngine.WritePreviewProblem]]
		let generalBlocking: [RustSchemaEngine.WritePreviewProblem]
		let shadowedBrokered: Set<String>
		let fallbackDroppedKeys: [String]
		let schemaError: String?

		static let empty = ValidationSummary(
			blockingByKey: [:],
			generalBlocking: [],
			shadowedBrokered: [],
			fallbackDroppedKeys: [],
			schemaError: nil
		)

		var isBlocked: Bool {
			schemaError != nil || !blockingByKey.isEmpty || !generalBlocking.isEmpty
		}

		var blockingCount: Int {
			blockingByKey.count + generalBlocking.count + shadowedBrokered.count
		}
	}

	struct Row: Identifiable, Sendable {
		let key: String
		let change: Change
		var id: String { key }
	}

	let id: UUID
	let projectId: String
	let projectName: String
	let projectPath: String
	let schemaFolder: String
	let environment: String
	/// The review is of `environment` as a new environment, which every key is
	/// new to, rather than of an import into one that exists.
	let createsEnvironment: Bool
	let source: EnvImportSource
	let sessionGeneration: Int
	let imported: ImportedEnvFile
	let baseline: [String: String]
	let allEnvironments: [String: [String: String]]
	let schemaSnapshot: VaultSchemaWriteGate.Snapshot?
	let schemaStateError: String?
	let brokeredKeys: Set<String>
	let allBrokeredKeys: [String: Set<String>]
	let rows: [Row]
	/// The rows for each kind of change, sorted by key.
	let added: [Row]
	let changed: [Row]
	let unchanged: [Row]
	let blockedBrokered: [Row]
	let addedKeys: Set<String>
	let changedKeys: Set<String>
	/// What each imported value holds that's hard to see, by key; values
	/// that hold none aren't in it. The import keeps them as they are.
	var characters: [String: ValueCharacterChecker.Inspection] = [:]
	var addedCount: Int { added.count }
	var unchangedCount: Int { unchanged.count }

	/// `creating` reviews `environment` as a new environment, which `project`
	/// mustn't have yet.
	init(
		id: UUID, project: VaultProject, environment: String, creating: Bool = false, source: EnvImportSource,
		sessionGeneration: Int, imported: ImportedEnvFile,
		schemaFolder: String? = nil,
		schemaSnapshot: VaultSchemaWriteGate.Snapshot? = nil,
		schemaStateError: String? = nil,
		allBrokeredKeys: [String: Set<String>] = [:]
	) throws {
		let baseline: [String: String]
		switch (creating, project.environments[environment]) {
		case (false, let existing?): baseline = existing
		case (false, nil): throw EnvFileImportError.targetUnavailable
		case (true, nil): baseline = [:]
		case (true, _?): throw EnvFileImportError.environmentExists(environment)
		}
		let envBrokered = allBrokeredKeys[environment] ?? []
		let foldedKeys = Set(baseline.keys.map { $0.lowercased() })
		for key in imported.secrets.keys where baseline[key] == nil {
			guard !foldedKeys.contains(key.lowercased()) else {
				throw EnvFileImportError.caseInsensitiveCollisionWithExisting
			}
		}
		self.id = id
		self.projectId = project.id
		self.projectName = project.name
		self.projectPath = project.path
		self.schemaFolder = schemaFolder ?? project.path
		self.environment = environment
		self.createsEnvironment = creating
		self.source = source
		self.sessionGeneration = sessionGeneration
		self.imported = imported
		self.baseline = baseline
		self.allEnvironments = project.environments
		self.schemaSnapshot = schemaSnapshot
		self.schemaStateError = schemaStateError
		self.brokeredKeys = envBrokered
		self.allBrokeredKeys = allBrokeredKeys
		self.rows = imported.secrets.keys.sorted().map { key in
			let isBrokered = envBrokered.contains(key)
				|| envBrokered.contains(where: { $0.caseInsensitiveCompare(key) == .orderedSame })
			let change: Change =
				isBrokered ? .blocked
					: baseline[key] == nil ? .added
					: baseline[key].map(ExactText.init) == imported.secrets[key].map(ExactText.init) ? .unchanged : .changed
			return Row(key: key, change: change)
		}
		self.added = rows.filter { $0.change == .added }
		self.changed = rows.filter { $0.change == .changed }
		self.unchanged = rows.filter { $0.change == .unchanged }
		self.blockedBrokered = rows.filter { $0.change == .blocked }
		self.addedKeys = Set(added.lazy.map(\.key))
		self.changedKeys = Set(changed.lazy.map(\.key))
	}

	/// Evaluates the currently selected writes against the captured schema
	/// snapshot and brokered bindings without mutating stored values.
	func validation(replacing: Set<String> = [], skipping: Set<String> = []) -> ValidationSummary {
		let shadowed = Set(blockedBrokered.map(\.key))
		if let schemaStateError {
			return ValidationSummary(
				blockingByKey: [:],
				generalBlocking: [],
				shadowedBrokered: shadowed,
				fallbackDroppedKeys: [],
				schemaError: schemaStateError
			)
		}
		let keysToWrite = writtenKeys(replacing: replacing, skipping: skipping).sorted()
		if keysToWrite.isEmpty {
			return ValidationSummary(
				blockingByKey: [:],
				generalBlocking: [],
				shadowedBrokered: shadowed,
				fallbackDroppedKeys: [],
				schemaError: nil
			)
		}
		let edits = keysToWrite.compactMap { key -> RustSchemaEngine.WriteEdit? in
			guard let value = imported.secrets[key] else { return nil }
			return .set(key, value)
		}
		let verdict = VaultSchemaWriteGate.evaluate(
			effectiveSchema: schemaSnapshot?.effectiveSchema,
			beforeEnvironments: allEnvironments,
			editsByEnvironment: [environment: edits],
			brokeredKeys: allBrokeredKeys
		)
		switch verdict {
		case .allowed(let fallbackDroppedByEnv):
			return ValidationSummary(
				blockingByKey: [:],
				generalBlocking: [],
				shadowedBrokered: shadowed,
				fallbackDroppedKeys: fallbackDroppedByEnv[environment] ?? [],
				schemaError: nil
			)
		case .schemaChanged:
			return ValidationSummary(
				blockingByKey: [:],
				generalBlocking: [],
				shadowedBrokered: shadowed,
				fallbackDroppedKeys: [],
				schemaError: EnvFileImportError.schemaChanged.localizedDescription
			)
		case .invalidSchema(let reason):
			return ValidationSummary(
				blockingByKey: [:],
				generalBlocking: [],
				shadowedBrokered: shadowed,
				fallbackDroppedKeys: [],
				schemaError: reason
			)
		case .blocked(let problems, let extraShadowed):
			let rowKeySet = Set(rows.map(\.key))
			var byKey: [String: [RustSchemaEngine.WritePreviewProblem]] = [:]
			var general: [RustSchemaEngine.WritePreviewProblem] = []
			for problem in problems {
				if rowKeySet.contains(problem.key) {
					byKey[problem.key, default: []].append(problem)
				} else {
					general.append(problem)
				}
			}
			let fallback = RustSchemaEngine.fallbackDroppedKeys(
				environment: environment,
				environments: allEnvironments,
				edits: edits,
				brokeredKeys: brokeredKeys,
				defaultBrokeredKeys: allBrokeredKeys["default"] ?? []
			)
			return ValidationSummary(
				blockingByKey: byKey,
				generalBlocking: general,
				shadowedBrokered: shadowed.union(extraShadowed),
				fallbackDroppedKeys: fallback,
				schemaError: nil
			)
		}
	}

	/// What an import replacing `replacing` and leaving out `skipping` does to each key.
	struct Outcome: Equatable {
		let added: Int
		let replaced: Int
		let kept: Int
		/// Unchanged keys, and new keys left out.
		let skipped: Int
		let blocked: Int

		init(added: Int, replaced: Int, kept: Int, skipped: Int, blocked: Int = 0) {
			self.added = added
			self.replaced = replaced
			self.kept = kept
			self.skipped = skipped
			self.blocked = blocked
		}

		/// The keys whose values the import writes.
		var changes: Int { added + replaced }

		var summary: String {
			if blocked > 0 {
				return "\(added) added · \(replaced) replaced · \(kept) kept · \(skipped) skipped · \(blocked) blocked"
			}
			return "\(added) added · \(replaced) replaced · \(kept) kept · \(skipped) skipped"
		}
	}

	/// The keys an import replacing `replacing` and leaving out `skipping` writes.
	func writtenKeys(replacing: Set<String> = [], skipping: Set<String> = []) -> Set<String> {
		addedKeys.subtracting(skipping).union(changedKeys.intersection(replacing))
	}

	func outcome(replacing: Set<String> = [], skipping: Set<String> = []) -> Outcome {
		let replaced = changedKeys.intersection(replacing).count
		let leftOut = addedKeys.intersection(skipping).count
		return Outcome(
			added: addedCount - leftOut,
			replaced: replaced,
			kept: changedKeys.count - replaced,
			skipped: unchangedCount + leftOut,
			blocked: blockedBrokered.count
		)
	}
}

/// What an import or a Raw text save did to one or more environments, which undoing it reverses.
struct EnvironmentChangeReceipt: Sendable, Equatable {
	let projectId: String
	let environment: String
	let before: [String: String]
	let after: [String: String]
	let beforeByEnvironment: [String: [String: String]]
	let afterByEnvironment: [String: [String: String]]
	/// The history entry the change recorded as, which an undo names.
	var historyEntry: HistoryEngine.Related?

	init(
		projectId: String,
		environment: String,
		before: [String: String],
		after: [String: String],
		historyEntry: HistoryEngine.Related? = nil
	) {
		self.projectId = projectId
		self.environment = environment
		self.before = before
		self.after = after
		self.beforeByEnvironment = [environment: before]
		self.afterByEnvironment = [environment: after]
		self.historyEntry = historyEntry
	}

	init(
		projectId: String,
		beforeByEnvironment: [String: [String: String]],
		afterByEnvironment: [String: [String: String]],
		historyEntry: HistoryEngine.Related? = nil
	) {
		let primary = beforeByEnvironment.keys.sorted().first ?? "default"
		self.projectId = projectId
		self.environment = primary
		self.before = beforeByEnvironment[primary] ?? [:]
		self.after = afterByEnvironment[primary] ?? [:]
		self.beforeByEnvironment = beforeByEnvironment
		self.afterByEnvironment = afterByEnvironment
		self.historyEntry = historyEntry
	}

	var environments: [String] { beforeByEnvironment.keys.sorted() }

	var isMultiEnvironment: Bool { beforeByEnvironment.count > 1 }

	var changed: Bool {
		for env in Set(beforeByEnvironment.keys).union(afterByEnvironment.keys) {
			let b = beforeByEnvironment[env] ?? [:]
			let a = afterByEnvironment[env] ?? [:]
			if !b.isExactly(a) { return true }
		}
		return false
	}

	static func == (lhs: Self, rhs: Self) -> Bool {
		guard lhs.projectId == rhs.projectId,
			lhs.environment == rhs.environment,
			lhs.before.isExactly(rhs.before),
			lhs.after.isExactly(rhs.after),
			Set(lhs.beforeByEnvironment.keys) == Set(rhs.beforeByEnvironment.keys),
			Set(lhs.afterByEnvironment.keys) == Set(rhs.afterByEnvironment.keys)
		else { return false }
		for key in lhs.beforeByEnvironment.keys {
			guard lhs.beforeByEnvironment[key]?.isExactly(rhs.beforeByEnvironment[key] ?? [:]) == true else { return false }
		}
		for key in lhs.afterByEnvironment.keys {
			guard lhs.afterByEnvironment[key]?.isExactly(rhs.afterByEnvironment[key] ?? [:]) == true else { return false }
		}
		return true
	}
}
