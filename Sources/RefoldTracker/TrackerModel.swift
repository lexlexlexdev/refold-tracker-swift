import AppKit
import Combine

@MainActor
final class TrackerModel: ObservableObject {
    @Published private(set) var state: Snapshot
    @Published private(set) var elapsedMs: Int64 = 0
    @Published private(set) var syncing = false
    @Published private(set) var connected = false
    @Published private(set) var canWrite = false
    @Published var message: String?
    @Published private(set) var storageHealthy = true
    let adapter: RefoldAdapter
    private let database: Database
    private var monotonicStart: TimeInterval?
    private var accumulatedMs: Int64 = 0
    private var lastCheckpoint: TimeInterval = 0
    private var syncQueued = false
    private var checkTask: Task<Void, Never>?

    init(database: Database, initial: Snapshot, adapter: RefoldAdapter) throws {
        self.database = database
        self.adapter = adapter
        var recovered = initial
        // Never count the time between the last durable checkpoint and an unknown restart.
        if var active = recovered.active {
            active.delivery = .review
            active.error = "Recovered the last checkpoint. Review the duration before saving."
            recovered.entries.insert(active, at: 0)
            recovered.active = nil
        }
        for i in recovered.entries.indices where recovered.entries[i].delivery == .sending {
            recovered.entries[i].delivery = .uncertain
            recovered.entries[i].failedAt = Date()
            recovered.entries[i].problem = nil
        }
        try database.save(recovered)
        state = recovered
        adapter.onNavigation = { [weak self] in
            Task { await self?.sync() }
        }
    }

    var menuTitle: String { state.active == nil ? "" : durationText(elapsedMs) }

    var learnedTodayMs: Int64 {
        let today = LearningDay.containing(Date())
        let todaysRemote = state.remoteEntries.filter {
            $0.isInScope && $0.learningDay == today
        }
        let remoteTotal = todaysRemote.reduce(Int64(0)) {
            $0 + max(0, $1.durationMs)
        }
        let localTotal = state.entries
            .filter { entry in
                guard entry.learningDay == today else { return false }
                if let remoteID = entry.remoteID,
                   todaysRemote.contains(where: { $0.id == remoteID }) { return false }
                return !todaysRemote.contains(where: { $0.matches(entry) })
            }
            .reduce(Int64(0)) { $0 + max(0, $1.durationMs) }
        let activeTotal = state.active.map {
            $0.learningDay == today ? max(0, elapsedMs) : 0
        } ?? 0
        return remoteTotal + localTotal + activeTotal
    }

    func start(_ action: TrackingAction) {
        guard state.active == nil, storageHealthy else { return }
        var next = state
        next.active = LocalEntry(action: action)
        guard commit(next) else { return }
        monotonicStart = ProcessInfo.processInfo.systemUptime
        accumulatedMs = 0
        lastCheckpoint = monotonicStart!
        elapsedMs = 0
    }

    func tick() {
        guard let start = monotonicStart, state.active != nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        elapsedMs = accumulatedMs + max(0, Int64((now - start) * 1_000))
        if now - lastCheckpoint >= 5 {
            var next = state
            next.active?.durationMs = elapsedMs
            if commit(next) { lastCheckpoint = now }
        }
    }

    func pause() {
        guard var active = state.active, active.pausedAt == nil,
              let start = monotonicStart, storageHealthy else { return }
        let duration = accumulatedMs + max(0, Int64((ProcessInfo.processInfo.systemUptime - start) * 1_000))
        active.durationMs = duration
        active.pausedAt = Date()
        var next = state
        next.active = active
        guard commit(next) else { return }
        accumulatedMs = duration
        monotonicStart = nil
        elapsedMs = duration
    }

    func resume() {
        guard var active = state.active, active.pausedAt != nil, storageHealthy else { return }
        active.pausedAt = nil
        var next = state
        next.active = active
        guard commit(next) else { return }
        accumulatedMs = active.durationMs
        monotonicStart = ProcessInfo.processInfo.systemUptime
        lastCheckpoint = monotonicStart!
        elapsedMs = accumulatedMs
    }

    @discardableResult
    func stop(shouldSync: Bool = true) -> Bool {
        guard var entry = state.active else { return true }
        if let start = monotonicStart {
            entry.durationMs = max(1, accumulatedMs + Int64((ProcessInfo.processInfo.systemUptime - start) * 1_000))
        }
        entry.durationMs = max(1, entry.durationMs)
        entry.pausedAt = nil
        entry.delivery = .pending
        var next = state
        next.active = nil
        next.entries.insert(entry, at: 0)
        guard commit(next) else { return false }
        monotonicStart = nil
        accumulatedMs = 0
        elapsedMs = 0
        if shouldSync { Task { await sync() } }
        return true
    }

    func willSleep() { _ = stop(shouldSync: false) }

    func cancelSession(id: UUID) {
        guard state.active?.id == id, storageHealthy else { return }
        var next = state
        next.active = nil
        guard commit(next) else { return }
        monotonicStart = nil
        accumulatedMs = 0
        elapsedMs = 0
    }

    func didWake() {
        // Fallback when willSleep was not delivered. Do not include unobserved sleep time.
        if var active = state.active {
            active.delivery = .review
            active.error = "Sleep was not captured in advance. Review the duration."
            var next = state
            next.active = nil
            next.entries.insert(active, at: 0)
            if commit(next) { monotonicStart = nil; elapsedMs = 0 }
        }
        Task { await sync() }
    }

    func editLocal(id: UUID, durationMs: Int64) {
        guard durationMs > 0, let index = state.entries.firstIndex(where: { $0.id == id }),
              [.pending, .review].contains(state.entries[index].delivery) else { return }
        var next = state
        next.entries[index].durationMs = durationMs
        next.entries[index].delivery = .pending
        next.entries[index].error = nil
        if commit(next) { Task { await sync() } }
    }

    func editRemote(_ entry: RemoteEntry, durationMs: Int64) {
        guard durationMs > 0, entry.isInScope, !state.remoteEdits.contains(where: { $0.id == entry.id }) else { return }
        var next = state
        next.remoteEdits.append(RemoteEdit(original: entry, desiredDurationMs: durationMs))
        if commit(next) { Task { await sync() } }
    }

    func retryEdit(_ id: String) {
        guard !syncing else { return }
        var next = state
        guard let index = next.remoteEdits.firstIndex(where: { $0.id == id }) else { return }
        next.remoteEdits[index].error = nil
        if commit(next) { Task { await sync() } }
    }

    func deleteLocal(_ id: UUID) {
        guard !syncing, let entry = state.entries.first(where: { $0.id == id }),
              [.pending, .review].contains(entry.delivery) || entry.needsAttention else { return }
        var next = state
        next.entries.removeAll { $0.id == id }
        _ = commit(next)
    }

    func deleteRemote(_ entry: RemoteEntry) {
        guard !syncing, entry.isInScope,
              !state.remoteEdits.contains(where: { $0.id == entry.id }),
              !(state.remoteDeletes ?? []).contains(where: { $0.id == entry.id }) else { return }
        var next = state
        next.remoteDeletes = (next.remoteDeletes ?? []) + [RemoteDelete(original: entry)]
        if commit(next) { Task { await sync() } }
    }

    func sync(resending resendID: UUID? = nil) async {
        guard storageHealthy else { return }
        guard !syncing else {
            // Do not lose a new entry's first save because a history check is running.
            // A resend is never queued: it needs the user's press each time.
            if resendID == nil { syncQueued = true }
            return
        }
        if let resendID {
            guard state.entries.contains(where: { $0.id == resendID && $0.needsAttention }) else { return }
        }
        syncing = true
        defer { finishSyncing() }
        do {
            try await refresh()
            checkUnconfirmed()
            // Unconfirmed entries are sent again only when the user asked for that exact entry.
            let ids = state.entries.filter {
                $0.delivery == .pending || ($0.id == resendID && $0.needsAttention)
            }.map(\.id)
            for id in ids {
                guard storageHealthy, let index = state.entries.firstIndex(where: { $0.id == id }) else { return }
                let entry = state.entries[index]
                if entry.delivery == .uncertain {
                    // checkUnconfirmed() has just compared it with fresh history.
                    guard entry.problem == .missing || entry.problem == .unverifiable else { continue }
                }
                guard canWrite else { message = "Refold changed: write operations not found."; return }
                // Persist the pre-request history and sending state before the POST.
                var next = state
                next.entries[index].knownRemoteIDs = state.remoteEntries.map(\.id)
                next.entries[index].delivery = .sending
                next.entries[index].error = nil
                next.entries[index].problem = nil
                next.entries[index].failedAt = nil
                guard commit(next) else { return }
                do {
                    try await adapter.save(entry)
                } catch {
                    // A timeout is not evidence that the server did not save the entry.
                    updateEntry(id) {
                        $0.delivery = .uncertain
                        $0.error = error.localizedDescription
                        $0.failedAt = Date()
                    }
                    if (try? await refresh()) != nil { checkUnconfirmed() }
                    continue
                }
                // Refold confirmed the save; a failed refresh below must not cast doubt on it.
                updateEntry(id) { $0.delivery = .synced; $0.error = nil }
                try await refresh()
                if let saved = state.entries.first(where: { $0.id == id }),
                   case .registered(let remoteID) = saved.check(against: state.remoteEntries) {
                    updateEntry(id) { $0.remoteID = remoteID }
                }
            }
            for edit in state.remoteEdits {
                guard storageHealthy, canWrite else { return }
                try await refresh()
                guard let current = state.remoteEntries.first(where: { $0.id == edit.id }) else {
                    setEditError(edit.id, "Entry not found in recent history. Check it on the website.")
                    continue
                }
                if current.durationMs == edit.desiredDurationMs {
                    completeEdit(edit.id)
                    continue
                }
                guard current.durationMs == edit.original.durationMs,
                      current.name == edit.original.name, current.activityId == edit.original.activityId,
                      current.languageCode == edit.original.languageCode,
                      current.attributedDate == edit.original.attributedDate,
                      current.startTime == edit.original.startTime, current.note == edit.original.note else {
                    setEditError(edit.id, "Entry changed on the website. Changes were not overwritten; check it there.")
                    continue
                }
                // Uncertain edits are checked but not repeated automatically.
                if edit.error != nil { continue }
                // Journal uncertainty before sending so a crash cannot trigger a blind retry.
                setEditError(edit.id, "Edit interrupted or awaiting confirmation. Check history before retrying.")
                guard storageHealthy else { return }
                do {
                    try await adapter.edit(current, durationMs: edit.desiredDurationMs)
                    try await refresh()
                    if state.remoteEntries.first(where: { $0.id == edit.id })?.durationMs == edit.desiredDurationMs {
                        completeEdit(edit.id)
                    } else { setEditError(edit.id, "Could not confirm the edit. Check the entry on the website.") }
                } catch { setEditError(edit.id, error.localizedDescription) }
            }
            for deletion in state.remoteDeletes ?? [] {
                guard storageHealthy, canWrite else { return }
                try await refresh()
                guard let current = state.remoteEntries.first(where: { $0.id == deletion.id }) else {
                    // Recent-history absence alone is not proof of deletion (pagination).
                    setDeleteError(deletion.id, "Entry is absent from recent history. Verify deletion on the website.")
                    continue
                }
                guard current == deletion.original else {
                    setDeleteError(deletion.id, "Entry changed on the website. Deletion blocked.")
                    continue
                }
                guard deletion.error == nil else { continue }
                setDeleteError(deletion.id, "Deletion result is unknown. Check the website; it will not be repeated automatically.")
                guard storageHealthy else { return }
                do {
                    try await adapter.delete(current)
                    try await refresh()
                    if !state.remoteEntries.contains(where: { $0.id == deletion.id }) {
                        var next = state
                        next.remoteDeletes?.removeAll { $0.id == deletion.id }
                        next.entries.removeAll { $0.remoteID == deletion.id }
                        _ = commit(next)
                    } else { setDeleteError(deletion.id, "Refold still shows this entry. Verify deletion on the website.") }
                } catch { setDeleteError(deletion.id, error.localizedDescription) }
            }
        } catch {
            connected = false
            message = error.localizedDescription
        }
    }

    private func refresh() async throws {
        let history = try await adapter.history()
        var next = state
        next.remoteEntries = history.entries
        guard commit(next) else { throw NSError(domain: "RefoldTracker.Storage", code: 1) }
        connected = true
        canWrite = history.canWrite
        message = nil
    }

    /// Read-only: compares unconfirmed saves with the history that was just loaded.
    private func checkUnconfirmed() {
        for entry in state.entries where entry.delivery == .uncertain {
            switch entry.check(against: state.remoteEntries) {
            case .registered(let remoteID):
                updateEntry(entry.id) {
                    $0.delivery = .synced; $0.remoteID = remoteID; $0.error = nil; $0.problem = nil
                }
            case .problem(let problem):
                if entry.problem != problem { updateEntry(entry.id) { $0.problem = problem } }
            case .tooEarly:
                break
            }
        }
    }

    private var hasUncheckedEntries: Bool {
        state.entries.contains { $0.delivery == .uncertain && $0.problem == nil }
    }

    private func finishSyncing() {
        syncing = false
        if syncQueued {
            syncQueued = false
            Task { await sync() }
        }
        scheduleChecks()
    }

    /// Re-reads history until every unconfirmed save has a verdict. Never sends anything.
    private func scheduleChecks() {
        guard checkTask == nil, hasUncheckedEntries else { return }
        checkTask = Task { [weak self] in
            var delays: [UInt64] = [3, 7, 15, 60]
            while true {
                let delay = delays.isEmpty ? 300 : delays.removeFirst()
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard let self else { return }
                guard self.storageHealthy, self.hasUncheckedEntries else { break }
                guard !self.syncing else { continue }
                self.syncing = true
                do {
                    try await self.refresh()
                    self.checkUnconfirmed()
                } catch {
                    self.connected = false
                    self.message = error.localizedDescription
                }
                self.finishSyncing()
            }
            self?.checkTask = nil
        }
    }

    private func updateEntry(_ id: UUID, change: (inout LocalEntry) -> Void) {
        var next = state
        guard let index = next.entries.firstIndex(where: { $0.id == id }) else { return }
        change(&next.entries[index])
        _ = commit(next)
    }
    private func setEditError(_ id: String, _ error: String) {
        var next = state
        guard let i = next.remoteEdits.firstIndex(where: { $0.id == id }) else { return }
        next.remoteEdits[i].error = error
        _ = commit(next)
    }
    private func completeEdit(_ id: String) {
        var next = state
        next.remoteEdits.removeAll { $0.id == id }
        _ = commit(next)
    }
    private func setDeleteError(_ id: String, _ error: String) {
        var next = state
        guard let index = next.remoteDeletes?.firstIndex(where: { $0.id == id }) else { return }
        next.remoteDeletes?[index].error = error
        _ = commit(next)
    }
    private func commit(_ next: Snapshot) -> Bool {
        do {
            try database.save(next)
            state = next
            storageHealthy = true
            return true
        } catch {
            storageHealthy = false
            message = "Could not save to disk: \(error.localizedDescription). Tracking is blocked."
            return false
        }
    }
}
