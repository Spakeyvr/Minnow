//
//  ChatViewModel+ImageAttachments.swift
//  Minnow
//
//  Images are sent only to models that read them directly. The composer
//  disables attachments for every other model.
//

import Foundation
import SwiftData
import UIKit
import OSLog

extension ChatViewModel {

    /// The message sent for an image without a question. It is shown as the user's
    /// message, so it follows the app language.
    static var defaultImagePrompt: String {
        String(localized: "Describe what you see", bundle: .appLocalized)
    }

    /// Send a user message with an image attachment.
    func sendWithImage(
        text: String,
        image: UIImage,
        regenerateTitle: Bool = false,
        editedUserMessageID: UUID? = nil
    ) async {
        _ = await trySendWithImage(
            text: text,
            image: image,
            regenerateTitle: regenerateTitle,
            editedUserMessageID: editedUserMessageID
        )
    }

    /// `sendWithImage`, returning false when the message was not sent (see `trySend`),
    /// so the caller can give the text and image back.
    func trySendWithImage(
        text: String,
        image: UIImage,
        regenerateTitle: Bool = false,
        editedUserMessageID: UUID? = nil
    ) async -> Bool {
        logger.debug("sendWithImage called")

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let userPrompt = trimmed.isEmpty ? Self.defaultImagePrompt : trimmed

        guard beginUserTurn() else { return false }
        var accepted = false
        let started = await runTurn { generationID in
            let url: URL
            do {
                url = try await ImageStore.shared.save(image: image, staged: true)
            } catch {
                self.sendFailure = String(localized: "The image couldn't be saved, so it wasn't sent. Try attaching it again.", bundle: .appLocalized)
                return
            }
            if self.isGenerationActive(generationID) {
                if let editedUserMessageID {
                    accepted = await self.submitEdit(
                        id: editedUserMessageID, text: userPrompt, imageURL: url, removeImage: false,
                        forceSearch: false, disableTools: true, generationID: generationID
                    )
                } else {
                    let turn = self.appendUserMessage(userPrompt, forceAutoNaming: regenerateTitle)
                    self.replaceImages(on: turn.message, with: url)
                    accepted = true
                    let reply = self.appendAssistantPlaceholder(isReasoningMode: self.resolvedReasoningMode(for: userPrompt))
                    await self.streamAssistant(into: reply, basedOnHistoryUpTo: reply.order,
                                               disableWebSearch: true, generationID: generationID)
                    if self.isGenerationActive(generationID) {
                        self.scheduleAutoNamingIfNeeded(turn.needsAutoNaming)
                    }
                }
            }
            await ImageStore.shared.finishStaging(url)
            if !accepted {
                try? await ImageStore.shared.delete(url: url)
                await ImageStore.shared.deleteInferenceVariant(for: url)
            }
        }
        return started && accepted
    }

    func replaceImages(on message: Message, with url: URL?) {
        let old = message.attachments.filter { $0.type == .image }
        message.attachments.removeAll { $0.type == .image }
        for item in old { context.delete(item) }
        if let url {
            let item = MessageAttachment(type: .image, fileURL: url, fileName: url.lastPathComponent)
            message.attachments.append(item)
            item.message = message
        }
    }

    /// Add image attachment (basic version). `savesImmediately: false` leaves the save to
    /// the caller when it saves the rest of the turn right after.
    @discardableResult
    func addImageAttachment(
        _ image: UIImage,
        to message: Message,
        savesImmediately: Bool = true
    ) async throws -> MessageAttachment {
        // Save image to disk
        let fileURL = try await ImageStore.shared.save(image: image)
        
        // Create attachment
        let attachment = MessageAttachment(
            type: .image,
            fileURL: fileURL,
            fileName: fileURL.lastPathComponent
        )
        
        // Add to message
        message.attachments.append(attachment)
        attachment.message = message
        
        conversation.lastUpdated = Date()
        if savesImmediately {
            immediateSave()
        }

        return attachment
    }
}
