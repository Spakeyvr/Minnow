import UIKit
import Combine
import Foundation
import FoundationModels
import SwiftData
import Testing
@testable import Minnow

private struct UnavailableBackendGenerator: LLMGenerator {
    func streamResponse(to request: LLMRequest, tools: [any FoundationModelTool]) async throws -> AsyncThrowingStream<String, Error> {
        throw NSError(domain: "TestBackend", code: 10, userInfo: [NSLocalizedDescriptionKey: "Backend unavailable"])
    }
}

extension MinnowTests {

    @Test func temporaryStoreCannotSweepSavedPhotos() throws {
        let fallback = try makeContext()
        #expect(!PersistentStoreRecovery.canSweepAttachments(in: fallback))
    }

    @Test func recoveryRequiresAVerifiedDatabaseAndAllSidecars() throws {
        try FileManager.default.createDirectory(at: testEnvironment.directory, withIntermediateDirectories: true)
        let store = testEnvironment.directory.appendingPathComponent("sample.store")
        #expect(PersistentStoreRecovery.makeVerifiedBackup(of: store) == nil)
        for file in PersistentStoreRecovery.storeFileURLs(for: store) {
            try Data(file.lastPathComponent.utf8).write(to: file)
        }
        let backup = try #require(PersistentStoreRecovery.makeVerifiedBackup(of: store))
        #expect(PersistentStoreRecovery.matchesBackup(store: store, directory: backup))
        try Data("incomplete".utf8).write(to: backup.appendingPathComponent("sample.store-wal"))
        #expect(!PersistentStoreRecovery.matchesBackup(store: store, directory: backup))
        #expect(FileManager.default.fileExists(atPath: store.path))
    }

    @Test func emptyRetryKeepsLaterMessagesAndReportsFailure() async throws {
        let vm = try makeChat([(.user, "Q1"), (.assistant, "A1"), (.user, "Q2"), (.assistant, "A2")])
        let target = try #require(vm.conversation.messages.first { $0.order == 1 })
        await vm.regenerateAfterAssistant(messageID: target.id)
        let fresh = ModelContext(vm.context.container)
        let saved = try fresh.fetch(FetchDescriptor<Minnow.Message>())
        #expect(saved.sortedByOrder.map(\.text) == ["Q1", "A1", "Q2", "A2"])
        #expect(target.text == "A1")
        #expect(target.generationError?.contains("empty response") == true)
    }

    @Test func forcedSearchPreservesStartupError() async throws {
        let vm = try makeViewModel(generator: UnavailableBackendGenerator())
        vm.searchService = try makeSearchService()
        await vm.send(userText: "Latest news", forceSearch: true)
        let error = try #require(vm.conversation.messages.first { $0.role == .assistant }?.generationError)
        #expect(!error.contains("webSearch"))
        #expect(error.contains("Backend unavailable"))
    }

    @Test func userMarkupMatchesPromptAndExport() throws {
        let vm = try makeChat([(.user, "Explain `<sources>ABC</sources>` and `<answer>42</answer>`")])
        let message = try #require(vm.conversation.messages.first)
        #expect(message.userVisibleText == message.text)
        #expect(ChatExportFormatter.text(for: [vm.conversation]).contains(message.text))
        #expect(vm.buildFoundationRequest(upToOrderExclusive: 1).prompt.contains("ABC"))
    }

    @Test func missingCurrentImagePreventsTextOnlyRegeneration() async throws {
        let vm = try makeChat([(.user, "What is this?"), (.assistant, "Original")])
        let first = vm.conversation.messages.sortedByOrder[0]
        let reply = vm.conversation.messages.sortedByOrder[1]
        let url = testEnvironment.directory.appendingPathComponent("absent.jpg")
        first.attachments.append(MessageAttachment(type: .image, fileURL: url, fileName: url.lastPathComponent))
        await vm.regenerateAfterAssistant(messageID: reply.id)
        #expect(reply.text == "Original")
        #expect(reply.generationError?.contains("Image unavailable") == true)
        _ = vm.appendUserMessage("Something else")
        #expect(vm.currentImageURLs(before: 3).isEmpty)
    }

    @Test func imageRequestCannotProceedWithoutNativeImageInput() async throws {
        let generator = ToolRecordingGenerator()
        let vm = try makeViewModel(generator: generator)
        let turn = vm.appendUserMessage("What is in this picture?")
        let attachment = try await vm.addImageAttachment(makeTestImage(width: 8, height: 8), to: turn.message)
        testEnvironment.removeAfterTest([attachment.actualFileURL])
        let target = vm.appendAssistantPlaceholder(isReasoningMode: false)
        let result = await vm.streamAssistant(into: target, basedOnHistoryUpTo: target.order, allowNativeImages: false)
        #expect(result == .failedBeforeOutput)
        #expect(target.generationError?.contains("Image unavailable") == true)
        #expect(generator.toolCounts.isEmpty)
    }

    @Test func interruptedResponseCanBeRetriedAfterReopening() throws {
        let vm = try makeChat([(.user, "Q1")])
        let reply = vm.appendAssistantPlaceholder(isReasoningMode: false)
        reply.text = "Partial answer"
        vm.immediateSave()
        let ctx = ModelContext(vm.context.container)
        let chat = try #require(try ctx.fetch(FetchDescriptor<Conversation>()).first)
        let reopened = makeIsolatedChatViewModel(generator: TestLLMGenerator(), context: ctx, conversation: chat)
        reopened.recoverInterruptedReplies()
        #expect(chat.messages.contains { $0.isFinal && $0.generationError != nil && $0.text == "Partial answer" })
        _ = reopened.appendUserMessage("continue")
        let request = reopened.buildFoundationRequest(upToOrderExclusive: 3)
        #expect(request.history.contains { $0.content.contains("Partial answer") })
    }

    @Test func recoveryClearsUnverifiedSearchAndMakesEmptyPlaceholdersRetryable() throws {
        let vm = try makeChat([(.user, "Q1")])
        let first = vm.appendAssistantPlaceholder(isReasoningMode: false, searchQuery: "Q1", requiresWebSearch: true)
        first.text = "Unverified"
        first.finalAnswer = "Unverified"
        _ = vm.appendUserMessage("Q2")
        let empty = vm.appendAssistantPlaceholder(isReasoningMode: false)
        vm.recoverInterruptedReplies()
        #expect(first.isFinal && first.userVisibleText.isEmpty && first.generationError != nil)
        #expect(empty.isFinal && empty.userVisibleText.isEmpty && empty.generationError != nil)
    }

    @Test func slowImageEditSurvivesCleanupUntilItFinishes() async throws {
        let store = makeImageStore()
        let url = try await store.save(image: makeTestImage(width: 60, height: 40), staged: true)
        let old = Date().addingTimeInterval(-3_600)
        try FileManager.default.setAttributes([.creationDate: old, .modificationDate: old], ofItemAtPath: url.path)
        try await store.cleanupOrphanedFiles(referencedURLs: [])
        #expect(FileManager.default.fileExists(atPath: url.path))
        await store.finishStaging(url)
        try await store.cleanupOrphanedFiles(referencedURLs: [])
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func failedImageEditLeavesTheOriginalChatUntouched() async throws {
        let vm = try makeChat([(.user, "Q1"), (.assistant, "A1"), (.user, "Q2"), (.assistant, "A2")])
        let target = vm.conversation.messages.sortedByOrder[0]
        let original = try await vm.addImageAttachment(makeTestImage(width: 8, height: 8), to: target)
        let url = original.actualFileURL
        testEnvironment.removeAfterTest([url])
        let accepted = await vm.trySendWithImage(text: "Edited", image: .init(), editedUserMessageID: target.id)
        #expect(!accepted)
        #expect(vm.sendFailure != nil)
        let saved = try ModelContext(vm.context.container).fetch(FetchDescriptor<Minnow.Message>())
        #expect(saved.sortedByOrder.map(\.text) == ["Q1", "A1", "Q2", "A2"])
        #expect(saved.sortedByOrder.first?.attachments.first?.actualFileURL == url)
        #expect(FileManager.default.isReadableFile(atPath: url.path))
    }

    @Test func interruptedToolReasoningStaysOutOfTheFinalAnswer() throws {
        testEnvironment.bridge.selectedBackend = .mlx
        let vm = try makeViewModel()
        let msg = vm.appendAssistantPlaceholder(isReasoningMode: true)
        msg.streamingReasoningPhase = .postToolReasoning
        msg.postToolReasoningStartCloseTagCount = 1
        let raw = "Checking...</think>\n\nThe results need more analysis."
        vm.updateMessageWithReasoningContent(msg, fullText: raw, finalize: false)
        #expect(msg.text.isEmpty)
        vm.updateMessageWithReasoningContent(msg, fullText: raw, finalize: true)
        #expect(msg.text.isEmpty && msg.finalAnswer == nil)
    }

    @Test func incompatiblePackageCanBeRemovedAndDownloadedAgain() throws {
        let manager = makeModelManager(deviceSupportProfile: makeDeviceProfile(isPhone: false))
        let model = try #require(manager.availableModels.first { $0.requiredProcessorClass != nil })
        let dir = manager.packageDirectoryURL(for: model)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for file in ["config.json", "data.safetensors"] {
            try Data("{}".utf8).write(to: dir.appendingPathComponent(file))
        }
        manager.refreshModelAvailability(changedModelID: model.id)
        let installed = try #require(manager.model(withID: model.id))
        #expect(manager.installationStatus(for: installed).isInstalled)
        #expect(!installed.isAvailable)
        #expect(manager.availabilityIssue(for: installed) != nil)
        #expect(installed.canDelete)
        #expect(manager.canDownload(installed))
        let limited = makeModelManager(deviceSupportProfile: makeDeviceProfile(
            isPhone: true, physicalMemoryBytes: 4 * MLXDeviceSupportProfile.gibibyte
        ))
        let tooLarge = try #require(limited.availableModels.first { !limited.deviceSupportProfile.supportsModel($0) })
        #expect(!limited.canDownload(tooLarge))
        try manager.deleteModel(installed)
        let removed = try #require(manager.model(withID: installed.id))
        #expect(!removed.canDelete)
        #expect(manager.availabilityIssue(for: removed) == nil)
    }

    @Test func firstPersonSearchAnswerSurvivesParsing() {
        let parsed = ChatViewModel.parseReasoningResponseForSearchSessionText("Check sources.</think>\n\nI will be there at 5 PM.")
        #expect(parsed.finalAnswer == "I will be there at 5 PM.")
    }

    @Test func draftReturnsOnlyToItsOwnConversation() throws {
        let vm = try makeChat([(.user, "Q1"), (.assistant, "A1")])
        vm.composerDraft.text = "unsent words"
        vm.deactivate()
        let reopened = makeIsolatedChatViewModel(generator: TestLLMGenerator(), context: vm.context, conversation: vm.conversation)
        #expect(reopened.composerDraft.text == "unsent words")
        let other = try makeChat([(.user, "Other")])
        #expect(other.composerDraft.text.isEmpty)
    }

    @Test func watchdogShortensDeadlineAfterFirstToken() async throws {
        let w = ChatViewModel.StreamWatchdog(
            timeouts: .init(firstToken: .seconds(5)), chunkTimeout: .milliseconds(35),
            prefillAllowance: .milliseconds(150), isSearching: { false }
        )
        var fired = false
        w.start { _ in fired = true }
        defer { w.stop() }
        try await Task.sleep(for: .milliseconds(40))
        w.recordEvent()
        w.hasOutput = true
        w.awaitingPrefill = false
        try await Task.sleep(for: .milliseconds(210))
        #expect(fired)
    }

    @Test func stoppedSearchCannotKeepUnverifiedClaims() async throws {
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        defer { continuation.finish() }
        let vm = try makeViewModel(generator: ControlledMarkdownGenerator(stream: stream))
        vm.searchService = try makeSearchService()
        let sending = Task { await vm.send(userText: "Latest news", forceSearch: true) }
        continuation.yield("This is an unchecked claim.")
        try await waitUntil { vm.conversation.messages.contains { $0.role == .assistant && !$0.text.isEmpty } }
        vm.cancelGeneration()
        await sending.value
        let msg = try #require(vm.conversation.messages.first { $0.role == .assistant })
        #expect(msg.text.isEmpty && msg.isFinal && msg.generationError != nil && msg.requiresWebSearch == true)
        #expect(msg.searchInvocations?.isEmpty != false)
        _ = vm.appendUserMessage("continue")
        #expect(!vm.buildFoundationRequest(upToOrderExclusive: 3).history.contains { $0.content.contains("unchecked") })
    }

    @Test func cancellationRejectsDelayedPreparationAndFileDeliveryButAllowsRestart() {
        var registry = BackgroundTransferRegistry<String>()
        let start = registry.cancelSequence
        let d = BackgroundModelDownloadSession.TransferDescriptor(id: "model/file", destinationPath: "/scratch/file", remoteURL: nil)
        registry.recordTaskCreation(taskID: 1, descriptor: d, resumeFallbackURL: nil)
        _ = registry.beginPrefixCancel("model/")
        #expect(!registry.isAdoptable(taskID: 1, isLive: true, existing: d, requested: d))
        #expect(!registry.isCurrent(start, for: d.id))
        #expect(registry.isCurrent(start, for: "other/file"))
        #expect(!registry.acceptsFile(taskID: 1, transferID: d.id))
        registry.recordTaskCreation(taskID: 2, descriptor: d, resumeFallbackURL: nil)
        #expect(registry.acceptsFile(taskID: 2, transferID: d.id))
    }

    @Test func codeSpansAndFencesPreserveLiteralMarkup() {
        let raw = "Example with a real XML element that you can copy and paste:\n```xml\n<answer>42</answer>\n```"
        #expect(ChatViewModel.cleanGlitchedText(raw) == raw)
        #expect(MarkdownInlineRenderer.sanitizedSource("`![cat](cat.png)`").contains("cat.png"))
    }

    @Test func assistantMarkupOutsideCodeStillWrapsLiteralExamples() throws {
        let literal = "Examples with an emoji 🐟 and literal markup:\n```xml\n<answer>42</answer>\n<sources>URL</sources>\n<think>literal</think>\n```"
        let wrapped = "<answer>\n" + literal + "\n</answer>"
        #expect(ChatViewModel.cleanGlitchedText(wrapped) == literal)
        let vm = try makeViewModel()
        let reply = vm.appendAssistantPlaceholder(isReasoningMode: false)
        vm.updateMessageWithReasoningContent(reply, fullText: "<sources>Real</sources>\n" + wrapped, finalize: true)
        #expect(reply.userVisibleText == literal)
        #expect(reply.text.extractSourcesBlocks().sources == "\nReal\n")
        #expect(MessageSourcesSplit.visibleText(reply.displayText) == literal)
        #expect(vm.extractSources(from: literal) == nil)
    }

    @Test func partialFailurePreservesTheOriginalAnswer() async throws {
        let vm = try makeChat([(.user, "Q1"), (.assistant, "Original answer")])
        let msg = try #require(vm.conversation.messages.first { $0.role == .assistant })
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        continuation.yield("Partial")
        continuation.finish(throwing: NSError(domain: "Test", code: 4))
        let retry = makeIsolatedChatViewModel(generator: ControlledMarkdownGenerator(stream: stream), context: vm.context, conversation: vm.conversation)
        await retry.regenerateAfterAssistant(messageID: msg.id)
        #expect(msg.text == "Original answer" && msg.generationError != nil)
    }

    @Test func cancellingAStreamingEditNeverOverwritesTheSavedTurn() async throws {
        let saved = try makeChat([(.user, "Q1"), (.assistant, "A1"), (.user, "Q2"), (.assistant, "A2")])
        let (stream, continuation) = AsyncThrowingStream<String, Error>.makeStream()
        defer { continuation.finish() }
        let vm = makeIsolatedChatViewModel(generator: ControlledMarkdownGenerator(stream: stream), context: saved.context,
                                           conversation: saved.conversation)
        let id = vm.conversation.messages.sortedByOrder[0].id
        let editing = Task { await vm.trySend(userText: "New question", editedUserMessageID: id) }
        continuation.yield("New partial answer")
        try await waitUntil { vm.streamingState.replacement?.text == "New partial answer" }
        vm.immediateSave()
        func storedText() throws -> [String] {
            try ModelContext(vm.context.container).fetch(FetchDescriptor<Minnow.Message>()).sortedByOrder.map(\.text)
        }
        #expect(try storedText() == ["Q1", "A1", "Q2", "A2"])
        vm.cancelGeneration()
        #expect(await editing.value == false)
        #expect(vm.streamingState.replacement == nil)
        #expect(try storedText() == ["Q1", "A1", "Q2", "A2"])
    }

    @Test func earlierRetryCannotInvalidateAnOpenEdit() async throws {
        let vm = try makeChat([(.user, "Q1"), (.assistant, "A1"), (.user, "Q2"), (.assistant, "A2")])
        let editID = try #require(vm.conversation.messages.first { $0.order == 2 }?.id)
        let retryID = try #require(vm.conversation.messages.first { $0.order == 1 }?.id)
        await vm.regenerateAfterAssistant(messageID: retryID)
        #expect(vm.prepareEdit(messageID: editID)?.messageID == editID)
    }

    @Test func unknownIDNeverFallsBackToFirstModel() throws {
        let manager = makeModelManager(deviceSupportProfile: makeDeviceProfile(isPhone: false))
        let first = try #require(manager.availableModels.first)
        for installed in [false, true] {
            manager.availableModels[0].isAvailable = installed
            manager.startLoading(modelID: "removed-model")
            #expect(manager.loadError?.contains(first.displayName) == false)
            #expect(manager.loadError?.contains("removed-model") == true)
            #expect(manager.pendingModelToLoad == nil)
        }
    }
}

extension MinnowTests {
    @Test func successfulRetryPreservesLaterTurnsInStorage() async throws {
        let saved = try makeChat([(.user, "Q1"), (.assistant, "A1"), (.user, "Q2"), (.assistant, "A2")])
        let vm = makeIsolatedChatViewModel(generator: ToolRecordingGenerator(), context: saved.context,
                                           conversation: saved.conversation)
        let reply = vm.conversation.messages.sortedByOrder[1]
        await vm.regenerateAfterAssistant(messageID: reply.id)
        let rows = try ModelContext(vm.context.container).fetch(FetchDescriptor<Minnow.Message>())
        #expect(rows.sortedByOrder.map(\.text) == ["Q1", "Done.", "Q2", "A2"])
    }

    @Test func failedTextEditDoesNotCommitOrTrim() async throws {
        let vm = try makeChat([(.user, "Q1"), (.assistant, "A1"), (.user, "Q2"), (.assistant, "A2")])
        let id = vm.conversation.messages.sortedByOrder[0].id
        #expect(await vm.trySend(userText: "Edited", editedUserMessageID: id) == false)
        #expect(vm.conversation.messages.sortedByOrder.map(\.text) == ["Q1", "A1", "Q2", "A2"])
        #expect(vm.sendFailure != nil)
    }

    @Test func failedFirstReplyKeepsModelChoiceOpen() throws {
        let chat = try makeChat([(.user, "Question"), (.assistant, "")]).conversation
        let reply = chat.messages.sortedByOrder[1]
        reply.generationError = "Unavailable"
        #expect(!chat.hasSuccessfulReply)
        reply.generationError = nil
        reply.text = "Done"
        #expect(chat.hasSuccessfulReply)
        let bridge = testEnvironment.bridge
        bridge.selectedBackend = .mlx
        bridge.selectedModelID = "missing"
        #expect(!bridge.canStartChat)
    }

    @Test func saveWarningPersistsUntilSuccessfulWrite() async throws {
        let vm = try makeChat([(.user, "Q1")])
        vm.conversation.title = "An unsaved title"
        vm.saveContext = { _ in throw CocoaError(.fileWriteOutOfSpace) }
        vm.immediateSave()
        #expect(vm.saveFailed)
        vm.scheduleCoalescedSave()
        try await waitUntil { vm.pendingSaveTask == nil }
        #expect(vm.saveFailed)
        vm.deactivate()
        let reopened = makeIsolatedChatViewModel(generator: TestLLMGenerator(), context: vm.context, conversation: vm.conversation)
        #expect(reopened.saveFailed)
        reopened.immediateSave()
        #expect(!reopened.saveFailed)
        #expect(!vm.conversation.lastSaveFailed)
    }

    @Test func stalePhotoCompletionCannotReplaceNewerSelectionOrUndoClear() {
        var selection = AttachmentImportState()
        let old = selection.begin()
        let latest = selection.begin()
        #expect(!selection.isCurrent(old))
        #expect(selection.isCurrent(latest))
        selection.invalidate()
        #expect(!selection.isCurrent(latest))
    }

    @Test func keychainDeletionFailureIsReportedWithoutClearingFallback() throws {
        let defaults = try makeScratchDefaults(#function)
        defaults.set("synthetic", forKey: TavilyAPIKeyStore.userDefaultsKey)
        var calls = 0
        let success = TavilyAPIKeyStore.clear(userDefaults: defaults, postNotification: false) { _, _ in
            calls += 1
            return calls == 1
        }
        #expect(!success)
        #expect(calls == 2)
        #expect(defaults.string(forKey: TavilyAPIKeyStore.userDefaultsKey) == "synthetic")
    }

    @Test func savedSourceUsesLocalDomainInitialEvenWithRemoteIcon() {
        let source = WebSearchSource(title: "Example", url: "https://example.com", snippet: "",
                                     faviconURL: "https://remote.example/icon.png")
        #expect(source.localMonogram == "E")
    }

    @Test func copyDoesNotOfferEmptyErrorOrReasoningContent() {
        let reply = Minnow.Message(role: .assistant, text: "", order: 0, isFinal: true)
        reply.generationError = "Failed"
        #expect(!reply.canCopyContent)
        reply.reasoning = "Planning"
        #expect(!reply.canCopyContent)
        reply.text = "Useful"
        #expect(reply.canCopyContent)
    }

    @Test func rewritingEarlierReplyDoesNotJumpToBottom() {
        let last = UUID()
        #expect(!ChatView.shouldFollowReply(UUID(), last: last))
        #expect(!ChatView.shouldFollowReply(nil, last: nil))
        #expect(ChatView.shouldFollowReply(last, last: last))
    }

    @Test func blankDraftAdoptsPreferencesButSavedChatsKeepTheirs() throws {
        let draft = Conversation(title: "New Chat")
        draft.applyDraftPreferences("  Concise  ")
        #expect(draft.chatPreferences == "Concise")
        let existing = try makeChat([(.user, "Q1")]).conversation
        existing.chatPreferences = "Original"
        existing.applyDraftPreferences("Concise")
        #expect(existing.chatPreferences == "Original")
    }

    @Test func unfinishedProgressNeverRoundsUpToComplete() {
        #expect(MLXModelManager.displayedProgress(0.999) == 0.99)
        #expect(MLXModelManager.displayedProgress(1) == 1)
    }

    @Test func modelWarningFollowsLanguageWithoutRescan() throws {
        let manager = makeModelManager(deviceSupportProfile: makeDeviceProfile(
            isPhone: true, physicalMemoryBytes: 6 * MLXDeviceSupportProfile.gibibyte
        ))
        let model = try #require(manager.model(withID: "qwen3.5-4b-4bit-hybrid"))
        let language = AppLanguage.current
        defer { AppLanguage.overrideCurrent(with: language) }
        AppLanguage.overrideCurrent(with: .english)
        let english = try #require(manager.availabilityIssue(for: model))
        AppLanguage.overrideCurrent(with: .german)
        let german = try #require(manager.availabilityIssue(for: model))
        #expect(english != german)
    }

    @Test func failedRenameCannotBeCommittedByAnUnrelatedSave() throws {
        let vm = try makeChat([(.user, "Q1")])
        let chat = vm.conversation
        chat.hasAutoGeneratedTitle = true
        let old = chat.title
        #expect(throws: CocoaError.self) {
            try chat.rename(to: "Changed") { throw CocoaError(.fileWriteOutOfSpace) }
        }
        try vm.context.save()
        let row = try #require(try ModelContext(vm.context.container).fetch(FetchDescriptor<Conversation>()).first)
        #expect(row.title == old)
        #expect(row.hasAutoGeneratedTitle)
    }

    @Test func partialToolUsageIsNeverPresentedAsMeasuredTotals() {
        let msg = Minnow.Message(role: .assistant, text: "Some answer", order: 0)
        msg.recordGenerationMetrics(GenerationMetrics(promptTokenCount: 20, cachedPromptTokenCount: 2,
            promptTime: 0.4, outputTokenCount: 5, decodeTime: 0.3, timeToFirstToken: 0.6,
            incompleteToolMetrics: true))
        #expect(msg.generationOutputTokenCount == nil)
        #expect(msg.generationPromptTokenCount == nil)
        #expect(msg.estimatedOutputTokenCount != nil)
    }

    @Test func rawCaptureNeverPresentsCleanedTextAsRaw() {
        let msg = Minnow.Message(role: .assistant, text: "Cleaned", order: 0)
        #expect(msg.developerRawText.isEmpty)
        msg.completeGenerationCapture(rawText: String(repeating: "a", count: 40_000), captureRawText: true)
        #expect(msg.rawCaptureAtLimit)
        #expect(msg.developerRawText.count == 32_768)
    }

    @Test func dismissingTheSameErrorTwicePublishesOnlyOnce() {
        let manager = makeModelManager()
        manager.reportLoadError("Failure")
        var changes = 0
        let token = manager.$loadError.dropFirst().sink { _ in changes += 1 }
        manager.clearLoadError()
        manager.clearLoadError()
        token.cancel()
        #expect(changes == 1)
    }
}
