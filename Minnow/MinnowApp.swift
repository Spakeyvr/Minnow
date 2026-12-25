//
//  MinnowApp.swift
//  Minnow
//
//  Created by Nevio on 10/24/25.
//

import SwiftUI
import SwiftData
import UIKit
import OSLog

nonisolated private let storeLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Minnow", category: "PersistentStore")

final class MinnowAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == BackgroundModelDownloadSession.sessionIdentifier else {
            completionHandler()
            return
        }

        // UIKit's handler is not Sendable. Wrapping it in a main-actor closure
        // lets the download session hold it while only ever calling it here.
        BackgroundModelDownloadSession.shared.handleEventsForBackgroundSession { @MainActor in
            completionHandler()
        }

        // Recreate the model manager promptly when iOS relaunches the app to
        // deliver background-session events. It reconnects to the persisted task.
        _ = ModelBackendBridge.shared
    }
}

@main
struct MinnowApp: App {
    @UIApplicationDelegateAdaptor(MinnowAppDelegate.self) private var appDelegate

    private static let appSchema = Schema([
        Conversation.self,
        Message.self,
        MessageAttachment.self
    ])

    init() {
        #if DEBUG
        // Reset test data before opening SQLite, never underneath a live store.
        Self.configureUITestStateIfNeeded()
        #endif
        sharedModelContainer = Self.makeModelContainer()
    }

    var sharedModelContainer: ModelContainer

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-ui-test-markdown") {
                    MarkdownRenderingPreview()
                } else {
                    ContentView()
                }
                #else
                ContentView()
                #endif
            }
            // Fade content softly under the bars instead of the hard top edge.
            .scrollEdgeEffectStyle(.soft, for: .all)
        }
        .modelContainer(sharedModelContainer)
        .commands { MinnowCommands() }
    }

    #if DEBUG
    /// Wipes preferences, the Tavily key, chats and attachments for a UI test run. Debug
    /// only, like the fixtures it prepares for: no shipping build can erase data this way.
    private static func configureUITestStateIfNeeded() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-ui-test-reset-app-state") else {
            return
        }

        if let bundleIdentifier = Bundle.main.bundleIdentifier {
            UserDefaults.standard.removePersistentDomain(forName: bundleIdentifier)
        }

        TavilyAPIKeyStore.clear(postNotification: false)
        clearSwiftDataStoreIfNeeded()
        clearAttachmentStorageIfNeeded()

        if arguments.contains("-ui-test-web-search-demo") {
            UserDefaults.standard.set(true, forKey: AppSettingsKeys.hasCompletedOnboarding)
        }
    }
    #endif

    private static func makeModelConfiguration() -> ModelConfiguration {
        ModelConfiguration(schema: appSchema, isStoredInMemoryOnly: false)
    }

    /// Pause before the single retry, long enough for a briefly locked store file to free up.
    private static let storeOpenRetryDelay: TimeInterval = 0.2

    private static func makeModelContainer() -> ModelContainer {
        let modelConfiguration = makeModelConfiguration()
        var lastError: Error?
        // Retry once after a short pause: a transient failure (for example a briefly
        // locked file) must not be treated as a corrupt store.
        for attempt in 0..<2 {
            if attempt > 0 {
                storeLogger.error("Could not open SwiftData store, retrying: \(String(describing: lastError), privacy: .public)")
                // App init is synchronous and nothing is on screen yet, so blocking here is
                // the only way to wait; it only happens on this failure path.
                Thread.sleep(forTimeInterval: storeOpenRetryDelay)
            }
            do {
                #if DEBUG && targetEnvironment(simulator)
                if ProcessInfo.processInfo.arguments.contains("-ui-test-store-open-failure") {
                    throw CocoaError(.fileReadUnknown)
                }
                #endif
                return try ModelContainer(for: appSchema, configurations: [modelConfiguration])
            } catch {
                lastError = error
            }
        }
        storeLogger.error("Could not create SwiftData container; using in-memory store for this launch: \(String(describing: lastError), privacy: .public)")

        // Leave the on-disk store where it is so a later launch (or an app
        // update that fixes a migration) can still open it. Keep a copy aside
        // as a backup, and let the user decide whether to start fresh.
        PersistentStoreRecovery.markOpenFailed(storeURL: modelConfiguration.url)

        let fallbackConfiguration = ModelConfiguration(schema: appSchema, isStoredInMemoryOnly: true)
        do {
            return try ModelContainer(for: appSchema, configurations: [fallbackConfiguration])
        } catch {
            preconditionFailure("Could not create fallback in-memory SwiftData container: \(error)")
        }
    }

    #if DEBUG
    private static func clearSwiftDataStoreIfNeeded() {
        let storeURL = Self.makeModelConfiguration().url
        for url in PersistentStoreRecovery.storeFileURLs(for: storeURL) where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func clearAttachmentStorageIfNeeded() {
        guard let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else {
            return
        }

        let attachmentsURL = documentsURL.appendingPathComponent("Attachments", isDirectory: true)
        guard FileManager.default.fileExists(atPath: attachmentsURL.path) else {
            return
        }

        try? FileManager.default.removeItem(at: attachmentsURL)
    }
    #endif
}

/// Tracks a launch whose on-disk SwiftData store could not be opened, so the
/// UI can tell the user that chats are temporarily not being saved.
@MainActor
enum PersistentStoreRecovery {
    private(set) static var openFailed = false
    private static var storeURL: URL?

    static func markOpenFailed(storeURL: URL) {
        openFailed = true
        self.storeURL = storeURL
        backupURL = makeVerifiedBackup(of: storeURL)
    }

    private static var backupURL: URL?
    static var hasBackup: Bool { backupURL != nil }

    static func canSweepAttachments(in context: ModelContext) -> Bool {
        !openFailed && !context.container.configurations.contains(where: \.isStoredInMemoryOnly)
    }

    static func makeVerifiedBackup(of store: URL) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: store.path), let directory = makeBackupDirectory(near: store) else { return nil }
        do {
            for source in storeFileURLs(for: store) where fm.fileExists(atPath: source.path) {
                try fm.copyItem(at: source, to: directory.appendingPathComponent(source.lastPathComponent))
            }
            return matchesBackup(store: store, directory: directory) ? directory : nil
        } catch {
            storeLogger.error("Database backup failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    static func matchesBackup(store: URL, directory: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: store.path) else { return false }
        return storeFileURLs(for: store).allSatisfy { source in
            let copy = directory.appendingPathComponent(source.lastPathComponent)
            if !fm.fileExists(atPath: source.path) { return !fm.fileExists(atPath: copy.path) }
            return fm.contentsEqual(atPath: source.path, andPath: copy.path)
        }
    }

    nonisolated static func storeFileURLs(for storeURL: URL) -> [URL] {
        [
            storeURL,
            URL(fileURLWithPath: storeURL.path + "-shm"),
            URL(fileURLWithPath: storeURL.path + "-wal")
        ]
    }

    nonisolated static func makeBackupDirectory(near storeURL: URL) -> URL? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        let safeTimestamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let backupURL = storeURL.deletingLastPathComponent()
            .appendingPathComponent("FailedStores", isDirectory: true)
            .appendingPathComponent(safeTimestamp + "-" + UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: backupURL, withIntermediateDirectories: true)
            return backupURL
        } catch {
            storeLogger.error("Could not create SwiftData recovery directory: \((error as NSError).localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Moves the unreadable store aside (a backup copy already exists) so the
    /// next launch starts with an empty, working store. The store is not open
    /// during this launch, which runs on the in-memory fallback.
    static func discardUnreadableStore() {
        guard openFailed, let storeURL, let backupURL,
              matchesBackup(store: storeURL, directory: backupURL) else { return }
        for url in storeFileURLs(for: storeURL) where FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.removeItem(at: url)
            } catch {
                storeLogger.error("Could not remove unreadable SwiftData store file \(url.lastPathComponent, privacy: .public): \((error as NSError).localizedDescription, privacy: .public)")
            }
        }
    }
}
