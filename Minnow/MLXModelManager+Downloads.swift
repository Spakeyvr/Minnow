//
//  MLXModelManager+Downloads
//  Minnow
//
//  Split out of MLXModelManager.swift as part of the Type+Concern organization.
//

import Combine
import Foundation
import OSLog

extension MLXModelManager {
    // MARK: - Download

    private static let activeBackgroundDownloadModelIDKey = "mlx.activeBackgroundDownloadModelID"
    var activeDownloadModel: MLXModelInfo? {
        guard let activeDownloadModelID else { return nil }
        return model(withID: activeDownloadModelID)
    }

    func isDownloading(modelID: String) -> Bool {
        isDownloading && activeDownloadModelID == modelID
    }

    func hasActiveDownload(excluding modelID: String) -> Bool {
        isDownloading && activeDownloadModelID != modelID
    }

    func downloadError(for modelID: String) -> String? {
        guard downloadErrorModelID == modelID else { return nil }
        return downloadError
    }

    func restoreBackgroundDownloadIfNeeded() {
        guard !Self.isUITestFakeDownloadsEnabled,
              let modelID = defaults.string(
                forKey: Self.activeBackgroundDownloadModelIDKey
              ) else {
            return
        }

        guard let model = model(withID: modelID) else {
            defaults.removeObject(forKey: Self.activeBackgroundDownloadModelIDKey)
            return
        }

        guard !model.isAvailable else {
            defaults.removeObject(forKey: Self.activeBackgroundDownloadModelIDKey)
            return
        }

        logger.notice("Restoring background model download: id=\(modelID, privacy: .public)")
        startDownload(for: model)
    }

    // A replacement package can fix local files, but cannot change device limits.
    func canDownload(_ model: MLXModelInfo) -> Bool {
        !model.isAvailable && deviceSupportProfile.supportsModel(model)
    }

    func startDownload(for model: MLXModelInfo) {
        guard !isDownloading else { return }
        if let issue = deviceSupportProfile.availabilityIssue(for: model) {
            downloadError = issue
            downloadErrorModelID = model.id
            return
        }
        isDownloading = true
        activeDownloadModelID = model.id
        downloadProgress = 0
        downloadError = nil
        downloadErrorModelID = nil

        if Self.isUITestFakeDownloadsEnabled {
            startSimulatedDownload(for: model)
            return
        }

        defaults.set(model.id, forKey: Self.activeBackgroundDownloadModelIDKey)

        let modelsDir = documentsDirectory.appendingPathComponent("Models", isDirectory: true)
        let targetDir = modelsDir.appendingPathComponent(model.localDirName, isDirectory: true)
        let tempDir = partialDownloadDirectory(for: model, in: modelsDir)

        let runID = UUID()
        activeDownloadRunID = runID

        downloaderTask = Task { [weak self] in
            guard let self else { return }
            do {
                try FileManager.default.createDirectory(at: modelsDir, withIntermediateDirectories: true)
                self.cleanupLegacyPartialDownloads(for: model, in: modelsDir)
                try await self.downloader.download(
                    repoId: model.hfRepoId,
                    revision: model.hfRevision,
                    to: tempDir,
                    onProgress: { [weak self] progress in
                        Task { @MainActor [weak self] in
                            guard let self, self.activeDownloadRunID == runID else { return }
                            self.publishDownloadProgress(min(progress, 0.99))
                        }
                    }
                )
                guard !Task.isCancelled, self.activeDownloadRunID == runID else { return }
                try await Self.installDownloadedPackage(from: tempDir, to: targetDir)
                guard self.activeDownloadRunID == runID else {
                    // Cancelled while the files were moving; they are in
                    // place, so availability still has to reflect them.
                    await self.refreshModelAvailabilityInBackground(changedModelID: model.id)
                    return
                }
                self.activeDownloadRunID = nil
                self.downloaderTask = nil
                self.downloadProgress = 1.0
                self.isDownloading = false
                self.activeDownloadModelID = nil
                self.downloadErrorModelID = nil
                self.defaults.removeObject(
                    forKey: Self.activeBackgroundDownloadModelIDKey
                )
                self.removePromptPrefixEntries(forModelID: model.id)
                await self.refreshModelAvailabilityInBackground(changedModelID: model.id)
                self.downloadCompleted.send(model.id)
                self.logger.notice("Model downloaded: \(model.displayName, privacy: .public)")
            } catch {
                // Cancelling the background URLSession task surfaces as
                // URLError(.cancelled), not CancellationError.
                let wasCancelled = Task.isCancelled ||
                    error is CancellationError ||
                    (error as? URLError)?.code == .cancelled
                // cancelDownload() or a newer download already owns the state
                // (and the same transfer IDs); leave both untouched.
                guard self.activeDownloadRunID == runID else { return }
                self.activeDownloadRunID = nil
                self.downloaderTask = nil
                BackgroundModelDownloadSession.shared.cancelTransfers(
                    withIDPrefix: model.hfRepoId + "/"
                )
                self.isDownloading = false
                self.activeDownloadModelID = nil
                self.defaults.removeObject(
                    forKey: Self.activeBackgroundDownloadModelIDKey
                )
                if wasCancelled {
                    self.downloadProgress = 0
                    self.downloadError = nil
                    self.downloadErrorModelID = nil
                    self.cleanupPartialDownload(at: tempDir)
                } else {
                    self.downloadError = error.localizedDescription
                    self.downloadErrorModelID = model.id
                    self.logger.error("Model download failed: \((error as NSError).localizedDescription, privacy: .public)")
                }
            }
        }
    }

    /// Whole percentages round 99.9% to 100 before verification has finished.
    static func displayedProgress(_ progress: Double) -> Double {
        progress < 1 ? min(0.99, progress) : 1
    }

    func cancelDownload() {
        let model = activeDownloadModel
        activeDownloadRunID = nil
        downloaderTask?.cancel()
        downloaderTask = nil
        isDownloading = false
        activeDownloadModelID = nil
        downloadProgress = 0
        downloadError = nil
        downloadErrorModelID = nil
        defaults.removeObject(forKey: Self.activeBackgroundDownloadModelIDKey)
        if let model {
            let modelsDir = documentsDirectory.appendingPathComponent("Models", isDirectory: true)
            // The partial folder is deleted next, so resume data would be thrown away.
            BackgroundModelDownloadSession.shared.cancelTransfers(
                withIDPrefix: model.hfRepoId + "/",
                preservingResumeData: false
            )
            cleanupPartialDownload(at: partialDownloadDirectory(for: model, in: modelsDir))
            cleanupLegacyPartialDownloads(for: model, in: modelsDir)
        }
    }
    private func partialDownloadDirectory(for model: MLXModelInfo, in modelsDir: URL) -> URL {
        modelsDir.appendingPathComponent(".\(model.localDirName).download", isDirectory: true)
    }

    private func cleanupLegacyPartialDownloads(for model: MLXModelInfo, in modelsDir: URL) {
        let tempPrefix = ".\(model.localDirName).download-"
        let contents = (try? FileManager.default.contentsOfDirectory(at: modelsDir, includingPropertiesForKeys: nil)) ?? []
        for dir in contents where dir.lastPathComponent.hasPrefix(tempPrefix) {
            cleanupPartialDownload(at: dir)
        }
    }

    /// Steps the published progress in whole percents. Transfer callbacks
    /// arrive far more often, and every published change re-renders the
    /// views showing the download.
    func publishDownloadProgress(_ progress: Double) {
        let clamped = min(max(progress, 0), 1)
        guard Self.shouldPublishDownloadProgress(clamped, previous: downloadProgress) else { return }
        downloadProgress = clamped
    }

    nonisolated static func shouldPublishDownloadProgress(_ progress: Double, previous: Double) -> Bool {
        let percent = (progress * 100).rounded(.down)
        let previousPercent = (previous * 100).rounded(.down)
        return percent != previousPercent || (progress >= 1 && previous < 1) || progress < previous
    }

    /// Validates the finished download and moves it into place off the main
    /// actor; replacing an existing package can mean removing gigabytes.
    @concurrent
    nonisolated private static func installDownloadedPackage(from tempDir: URL, to targetDir: URL) async throws {
        try validateDownloadedModel(at: tempDir)
        let fm = FileManager.default
        if fm.fileExists(atPath: targetDir.path) {
            try fm.removeItem(at: targetDir)
        }
        try fm.moveItem(at: tempDir, to: targetDir)
    }

    nonisolated private static func validateDownloadedModel(at dir: URL) throws {
        let fm = FileManager.default
        let hasConfig = fm.fileExists(atPath: dir.appendingPathComponent("config.json").path)
        let contents = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
        let hasWeights = contents.contains { $0.hasSuffix(".safetensors") }
        guard hasConfig, hasWeights else {
            throw NSError(domain: "MLXModelDownload", code: 1, userInfo: [
                NSLocalizedDescriptionKey: String(localized: "Downloaded model is incomplete. Missing config.json or safetensors weights.", bundle: .appLocalized)
            ])
        }
    }

    private func startSimulatedDownload(for model: MLXModelInfo) {
        downloaderTask = Task { [weak self] in
            guard let self else { return }

            do {
                // The long middle step keeps progress on screen for tests that check it.
                let holdsProgress = !Self.isUITestFastFakeDownloadsEnabled
                let progressSteps: [(progress: Double, delay: Duration)] = [
                    (0.2, .milliseconds(120)),
                    (0.55, holdsProgress ? .seconds(5) : .milliseconds(120)),
                    (1.0, .milliseconds(120))
                ]
                for step in progressSteps {
                    try await Task.sleep(for: step.delay)
                    guard !Task.isCancelled else {
                        throw CancellationError()
                    }

                    self.downloadProgress = step.progress
                }

                self.simulatedDownloadedModelIDs.insert(model.id)
                self.isDownloading = false
                self.activeDownloadModelID = nil
                self.downloadProgress = 1.0
                self.downloadErrorModelID = nil
                self.refreshModelAvailability(changedModelID: model.id)
            } catch is CancellationError {
                self.isDownloading = false
                self.activeDownloadModelID = nil
                self.downloadProgress = 0
                self.downloadError = nil
                self.downloadErrorModelID = nil
            } catch {
                self.isDownloading = false
                self.activeDownloadModelID = nil
                self.downloadError = error.localizedDescription
                self.downloadErrorModelID = model.id
            }
        }
    }

    private func cleanupPartialDownload(at dir: URL) {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        for item in items where item.pathExtension == "download" {
            try? fm.removeItem(at: item)
        }
        try? fm.removeItem(at: dir)
    }
}
