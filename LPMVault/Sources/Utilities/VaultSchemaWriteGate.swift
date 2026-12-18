import Foundation

/// Shared value-free schema and brokered-key write gate used across Vault's
/// persistence coordinator and live UI review sheets.
enum VaultSchemaWriteGate {
	struct Snapshot: Equatable, Sendable {
		let effectiveSchema: Data?
		let folderIdentity: ProjectConfigFile.DirectoryIdentity?
		let dependencies: [RustSchemaEngine.Dependency]

		static func from(_ descriptions: ProjectKeyDescriptions?) -> Snapshot? {
			guard let descriptions, let schema = descriptions.schema else { return nil }
			switch schema {
			case .loaded(let overview, file: let file):
				return Snapshot(
					effectiveSchema: file == nil ? nil : overview.effectiveSchema,
					folderIdentity: descriptions.folderIdentity,
					dependencies: descriptions.dependencies ?? []
				)
			case .noFolder:
				return Snapshot(effectiveSchema: nil, folderIdentity: nil, dependencies: [])
			case .unreadable:
				return nil
			}
		}

		static func from(_ loaded: ProjectEnvSchemaFile.Loaded) -> Snapshot? {
			switch loaded.schema {
			case .loaded(let overview, file: let file):
				return Snapshot(
					effectiveSchema: file == nil ? nil : overview.effectiveSchema,
					folderIdentity: loaded.folderIdentity,
					dependencies: loaded.dependencies
				)
			case .noFolder:
				return Snapshot(effectiveSchema: nil, folderIdentity: nil, dependencies: [])
			case .unreadable:
				return nil
			}
		}
	}

	enum Verdict: Equatable, Sendable {
		case allowed(fallbackDroppedByEnv: [String: [String]])
		case blocked(problems: [RustSchemaEngine.WritePreviewProblem], shadowedBrokered: [String])
		case schemaChanged
		case invalidSchema(String)

		var isAllowed: Bool {
			if case .allowed = self { return true }
			return false
		}
	}

	/// Evaluates proposed writes against the live `lpm.json` + imported schema
	/// graph on disk and the live brokered bindings map, verifying
	/// `expectedSnapshot` (folder identity, effective schema, import digests)
	/// when provided. Never includes submitted values in diagnostics.
	static func validate(
		projectPath: String,
		vaultId: String,
		beforeEnvironments: [String: [String: String]],
		editsByEnvironment: [String: [RustSchemaEngine.WriteEdit]],
		brokeredKeys: [String: Set<String>],
		expectedSnapshot: Snapshot? = nil
	) -> Verdict {
		let effectiveSchemaData: Data?
		if projectPath.isEmpty {
			if expectedSnapshot?.folderIdentity != nil {
				return .schemaChanged
			}
			effectiveSchemaData = nil
		} else {
			let loaded = ProjectEnvSchemaFile.load(inFolder: projectPath, vaultID: vaultId)
			switch loaded.schema {
			case .noFolder:
				if expectedSnapshot?.folderIdentity != nil {
					return .schemaChanged
				}
				effectiveSchemaData = nil
			case .unreadable(let problem):
				return .invalidSchema(problem.reason)
			case .loaded(let overview, file: let file):
				let currentSnapshot = Snapshot(
					effectiveSchema: file == nil ? nil : overview.effectiveSchema,
					folderIdentity: loaded.folderIdentity,
					dependencies: loaded.dependencies
				)
				if let expectedSnapshot, currentSnapshot != expectedSnapshot {
					return .schemaChanged
				}
				effectiveSchemaData = currentSnapshot.effectiveSchema
			}
		}

		return evaluate(
			effectiveSchema: effectiveSchemaData,
			beforeEnvironments: beforeEnvironments,
			editsByEnvironment: editsByEnvironment,
			brokeredKeys: brokeredKeys
		)
	}

	/// Evaluates proposed edits against an already-resolved `effectiveSchema`
	/// and `brokeredKeys` map (for live UI preview and tests).
	static func evaluate(
		effectiveSchema: Data?,
		beforeEnvironments: [String: [String: String]],
		editsByEnvironment: [String: [RustSchemaEngine.WriteEdit]],
		brokeredKeys: [String: Set<String>],
		cancellable: Bool = false
	) -> Verdict {
		var allBlocking: [RustSchemaEngine.WritePreviewProblem] = []
		var allShadowed: [String] = []
		var fallbackDroppedByEnv: [String: [String]] = [:]

		let defaultBrokered = brokeredKeys["default"] ?? []
		for environment in editsByEnvironment.keys.sorted() {
			if cancellable && Task.isCancelled {
				return .allowed(fallbackDroppedByEnv: [:])
			}
			let edits = editsByEnvironment[environment] ?? []
			if edits.isEmpty { continue }
			let envBrokered = brokeredKeys[environment] ?? []
			// Always enforce case-insensitive brokered-key shadowing regardless of
			// whether an envSchema is configured so review and commit rules never diverge.
			for edit in edits where edit.value != nil {
				if envBrokered.contains(edit.key)
					|| envBrokered.contains(where: { $0.caseInsensitiveCompare(edit.key) == .orderedSame })
				{
					allShadowed.append(edit.key)
				}
			}
			if let effectiveSchema {
				guard let preview = RustSchemaEngine.previewWrite(
					schema: effectiveSchema,
					environment: environment,
					environments: beforeEnvironments,
					edits: edits,
					brokeredKeys: brokeredKeys
				) else {
					return .invalidSchema("The env schema engine could not evaluate this write.")
				}
				allBlocking.append(contentsOf: preview.blocking)
				allShadowed.append(contentsOf: preview.shadowedBrokered)
				if !preview.fallbackDroppedKeys.isEmpty {
					fallbackDroppedByEnv[environment] = preview.fallbackDroppedKeys
				}
			} else {
				let dropped = RustSchemaEngine.fallbackDroppedKeys(
					environment: environment,
					environments: beforeEnvironments,
					edits: edits,
					brokeredKeys: envBrokered,
					defaultBrokeredKeys: defaultBrokered
				)
				if !dropped.isEmpty {
					fallbackDroppedByEnv[environment] = dropped
				}
			}
		}

		let uniqueShadowed = Array(Set(allShadowed)).sorted()
		if !allBlocking.isEmpty || !uniqueShadowed.isEmpty {
			return .blocked(problems: allBlocking, shadowedBrokered: uniqueShadowed)
		}
		return .allowed(fallbackDroppedByEnv: fallbackDroppedByEnv)
	}

	/// Extracts active `environment -> Set<key>` (including discrete PostgreSQL
	/// keys, excluding disabled bindings to match Rust's mirror) from an
	/// authoritative `ProjectBindingsRecord`.
	static func brokeredKeysByEnvironment(from record: ProjectBindingsRecord?) -> [String: Set<String>] {
		var result: [String: Set<String>] = [:]
		for binding in record?.bindings ?? [] {
			if case .disabled = binding.state { continue }
			var keys = result[binding.environment] ?? []
			keys.insert(binding.key)
			if case .postgresql(let pg) = binding.spec, let discrete = pg.discreteKeys {
				keys.formUnion(discrete.allKeys)
			}
			result[binding.environment] = keys
		}
		return result
	}

	/// Runs a blocking evaluation off the main actor while propagating
	/// cooperative cancellation from the caller's structured task.
	static func runCancellableDetached<T: Sendable>(
		priority: TaskPriority = .userInitiated,
		_ operation: @escaping @Sendable () -> T
	) async -> T {
		let detached = Task.detached(priority: priority, operation: operation)
		return await withTaskCancellationHandler {
			await detached.value
		} onCancel: {
			detached.cancel()
		}
	}

	/// Builds per-environment `WriteEdit` diffs between `before` and `after`.
	static func editsDiff(
		before: [String: [String: String]],
		after: [String: [String: String]],
		environments: [String]
	) -> [String: [RustSchemaEngine.WriteEdit]] {
		var byEnv: [String: [RustSchemaEngine.WriteEdit]] = [:]
		for env in environments {
			let oldMap = before[env] ?? [:]
			let newMap = after[env] ?? [:]
			var edits: [RustSchemaEngine.WriteEdit] = []
			for key in Set(oldMap.keys).union(newMap.keys).sorted() {
				let oldVal = oldMap[key]
				let newVal = newMap[key]
				if oldVal.map(ExactText.init) == newVal.map(ExactText.init) { continue }
				if let newVal {
					edits.append(.set(key, newVal))
				} else {
					edits.append(.remove(key))
				}
			}
			if !edits.isEmpty {
				byEnv[env] = edits
			}
		}
		return byEnv
	}

	/// Value-free summary of blocking schema problems and brokered shadows.
	static func formatBlockingMessage(
		problems: [RustSchemaEngine.WritePreviewProblem],
		shadowedBrokered: [String]
	) -> String {
		var lines: [String] = []
		for key in shadowedBrokered {
			lines.append("\(key) is managed Through LPM and cannot be overwritten as a raw value.")
		}
		for problem in problems {
			lines.append(problem.message)
		}
		return lines.joined(separator: "\n")
	}

	/// Warning shown before the first write to a previously empty named
	/// environment that stops inheriting keys from `default`.
	static func formatFallbackWarning(environment: String, droppedKeys: [String]) -> String? {
		guard !droppedKeys.isEmpty else { return nil }
		let listed: String
		if droppedKeys.count <= 4 {
			listed = droppedKeys.joined(separator: ", ")
		} else {
			listed = droppedKeys.prefix(4).joined(separator: ", ") + " and \(droppedKeys.count - 4) more"
		}
		let noun = droppedKeys.count == 1 ? "key" : "keys"
		return "Saving to \(VaultProject.displayName(for: environment)) stops inheriting \(droppedKeys.count) \(noun) from Default (\(listed))."
	}
}
