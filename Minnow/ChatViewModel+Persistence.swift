//
//  ChatViewModel+Persistence.swift
//  Minnow
//

import Foundation
import SwiftData
import os

extension ChatViewModel {

    // MARK: - Coalesced Save

    internal func scheduleCoalescedSave(after requestedInterval: Duration? = nil) {
        let interval = requestedInterval ?? saveInterval
        // Every mutation either joins the pending save or schedules one, so a
        // crash loses at most `interval` of changes. The count of mutations
        // since the last save additionally forces a save during a burst of
        // updates that arrive faster than the debounce interval.
        saveCount += 1

        if saveCount >= forceSaveThreshold {
            immediateSave()
            return
        }

        let deadline = ContinuousClock.now + interval
        if let existing = pendingSaveTask, !existing.isCancelled {
            // The scheduled task saves this mutation too, unless it runs too late for it.
            if let pendingSaveDeadline, pendingSaveDeadline <= deadline { return }
            existing.cancel()
        }

        pendingSaveDeadline = deadline
        pendingSaveTask = Task { @MainActor [weak self] in
            guard let self = self else { return }
            try? await Task.sleep(for: interval)
            // After this guard the body runs synchronously on the main actor,
            // so it cannot interleave with immediateSave() or a newer task; the
            // unconditional nil-out below can only clear this task.
            guard !Task.isCancelled else { return }
            if !self.persistChanges() { self.persistChanges() }
            self.pendingSaveTask = nil
            self.pendingSaveDeadline = nil
        }
    }

    /// Inserts the conversation into the model context if it hasn't been persisted yet.
    /// Called before every save so draft conversations are transparently promoted on first message send.
    private func insertIntoContextIfNeeded() {
        guard canPromoteDraft, !didPromoteDraft, conversation.modelContext == nil else { return }
        context.insert(conversation)
        didPromoteDraft = true
    }

    internal func immediateSave() {
        insertIntoContextIfNeeded()
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        pendingSaveDeadline = nil
        saveCount = 0
        persistChanges()
    }

    @discardableResult
    private func persistChanges() -> Bool {
        do {
            try saveContext(context)
            saveCount = 0
            if saveFailed { saveFailed = false }
            return true
        } catch {
            logger.error("Could not save chat: \(error.localizedDescription, privacy: .public)")
            if !saveFailed { saveFailed = true }
            return false
        }
    }

    /// Called only when opening a saved chat, never when recreating its view.
    func recoverInterruptedReplies() {
        let abandoned = conversation.messages.filter { $0.role == .assistant && !$0.isFinal }
        guard !isBusy, !abandoned.isEmpty else { return }
        for message in abandoned {
            if message.requiresWebSearch == true && message.searchInvocations?.contains(where: { $0.succeeded }) != true {
                message.text = ""
                message.finalAnswer = nil
                message.reasoning = nil
            }
            message.generationError = String(localized: "Reply interrupted. Try again.", bundle: .appLocalized)
            message.markAsComplete()
        }
        immediateSave()
    }

    /// Flushes coalesced changes before the view model is discarded (deinit
    /// cannot flush: it is nonisolated). Skips unsent drafts so discarding one
    /// does not promote it into the store.
    func flushPendingSaveForTeardown() {
        guard conversation.modelContext != nil else { return }
        immediateSave()
    }

    func renumberMessagesByOrder() {
        let sorted = conversation.messages.sorted {
            if $0.order == $1.order {
                return $0.createdAt < $1.createdAt
            }
            return $0.order < $1.order
        }
        // Assigning an unchanged order still marks the row dirty, so the next
        // save would rewrite every message.
        for (i, msg) in sorted.enumerated() where msg.order != i {
            msg.order = i
        }
    }
}
