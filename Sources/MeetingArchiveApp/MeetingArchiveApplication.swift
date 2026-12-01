import AppKit
import MeetingArchiveCore
import ServiceManagement
import SwiftUI

struct MeetingArchiveApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var controller = ArchiveController()
    var body: some Scene {
        // Without isInserted, SwiftUI quits the app whenever its icon is
        // removed. On macOS 26 that includes switching it off under System
        // Settings › Menu Bar: Control Center hides it about 50 ms after every
        // launch, so the app quit before it could record anything. With the
        // binding, a hidden icon just turns this off and recording carries on.
        // $appDelegate isn't synthesised for the adaptor, so use its projected value.
        MenuBarExtra(isInserted: _appDelegate.projectedValue.showsMenuBarIcon) {
            Text(controller.status)
            if let failure = controller.failure {
                Text(failure).lineLimit(3)
                Button("Clear warning") { controller.clearFailure() }
            }
            if controller.isRecording {
                if let started = controller.recordingStartedAt {
                    Text("Started \(started.formatted(date: .omitted, time: .shortened))")
                }
                Button("Stop and save") { controller.stopRecording() }
                Button("Discard this recording…") { controller.confirmDiscardCurrentRecording() }
                if let app = controller.recordingApp {
                    Button("Never record \(app.displayName)…") { controller.confirmNeverRecord(app) }
                }
            } else if controller.isRetrying {
                Button("Stop trying to record") { controller.stopRecording() }
            } else {
                Button("Record now (\(GlobalHotKey.recordToggleDescription))") { controller.recordNow() }
            }
            ForEach(controller.pendingMeetings, id: \.id) { meeting in
                Button("Discard \u{201C}\(meeting.title)\u{201D}…") { controller.confirmDiscardSaved(meeting.id) }
            }
            Button(controller.isPaused ? "Resume automatic recording" : "Pause automatic recording") { controller.togglePause() }
            Divider()
            if !controller.processingMeetings.isEmpty {
                ForEach(controller.processingMeetings, id: \.id) { meeting in
                    Button("Processing: \(meeting.title)") { controller.showFollowUp(meeting.id) }
                }
                Divider()
            }
            WindowButton()
            SettingsLink { Text("Settings…") }
            Divider()
            // The login item comes straight back after any quit, so say so.
            Button(AppDelegate.isLoginItem ? "Restart Meeting Archive" : "Quit Meeting Archive") { controller.quit() }.keyboardShortcut("q")
        } label: {
            HStack(spacing: 3) {
                Image(systemName: controller.isRecording ? "record.circle.fill" : controller.failure != nil ? "exclamationmark.circle" : controller.isPaused ? "pause.circle" : "waveform.circle")
                if !controller.processingMeetings.isEmpty { Image(systemName: "hourglass") }
            }
            .foregroundStyle(controller.isRecording ? .red : .primary)
            .accessibilityLabel(controller.isRecording ? "Meeting Archive: recording" : "Meeting Archive")
        }
        Window("Meeting Archive", id: "library") {
            LibraryView(controller: controller)
                .onOpenURL { url in
                    // The viewer's "open in Mac app" link lands here; show the
                    // meeting's speakers rather than bouncing back to the viewer.
                    guard url.scheme == "meetingarchive", let id = UUID(uuidString: url.lastPathComponent) else { return }
                    controller.showFollowUp(id)
                }
        }.defaultSize(width: 820, height: 540)
            .defaultLaunchBehavior(CommandLine.arguments.contains("--background") ? .suppressed : .presented)
        Settings { ArchiveSettingsView(controller: controller, settings: controller.settings).frame(width: 600, height: 660) }
    }
}

/// Names for bundle IDs in Settings, from the installed app.
enum AppNames {
    @MainActor
    static func installedName(for bundleIdentifier: String) -> String? {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) else { return nil }
        let name = FileManager.default.displayName(atPath: url.path)
        return name.hasSuffix(".app") ? String(name.dropLast(4)) : name
    }
}

/// Quitting, logging out and shutting down all come through here, so the part
/// being recorded is always saved properly before the app goes.
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    /// False while the menu bar icon is hidden, by the user or by System
    /// Settings. Not saved: every launch asks for the icon again, and macOS
    /// hides it straight away if it's still switched off. Switching it back on
    /// only shows it after a relaunch; Control Center keeps a running copy blocked.
    @Published var showsMenuBarIcon = true {
        didSet {
            if oldValue != showsMenuBarIcon {
                Log.controller.notice("Menu bar icon \(self.showsMenuBarIcon ? "shown" : "hidden", privacy: .public); recording carries on either way")
            }
        }
    }

    /// Started by the login item, which launchd brings back whenever it exits.
    static let isLoginItem = CommandLine.arguments.contains("--background")
    private var terminateSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // launchd stops the login item with SIGTERM, for instance when it's
        // disabled. By default that kills the app on the spot and loses the
        // end of a recording, so quit properly instead and save it first.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler {
            Log.controller.notice("SIGTERM received; saving and quitting")
            // Not NSApp.terminate right here: this runs as a main-queue block,
            // and terminate then waits in a nested run loop for shutDown's
            // Task, which needs the main queue this block is holding. So it
            // never saves or quits. A run loop timer fires outside the queue,
            // and in the common modes it fires during a modal alert too.
            NSApp.perform(#selector(NSApplication.terminate(_:)), with: nil, afterDelay: 0, inModes: [.common])
        }
        source.resume()
        terminateSignal = source
    }

    /// A menu bar app has no last window to close. When macOS tore down the
    /// menu bar icon's window (a full-screen space change, a display change),
    /// the app quit itself a few times a day, splitting any call it was
    /// recording; KeepAlive brought it back, which hid it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        Log.controller.notice("Last window closed; staying open")
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // It once quit without a trace, so say who asked. A quit Apple Event
        // (osascript, logout, shutdown) carries the sender's process ID.
        let asker = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: keySenderPIDAttr)?.int32Value
        Log.controller.notice("Quitting, asked by \(asker.map { "pid \($0)" } ?? "the app itself", privacy: .public)")
        guard let controller = ArchiveController.running else { return .terminateNow }
        Task { @MainActor in
            await controller.shutDown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct WindowButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View { Button("Open meeting library") { openWindow(id: "library"); NSApp.activate(ignoringOtherApps: true) } }
}

private struct RenameMeetingSheet: View {
    @ObservedObject var controller: ArchiveController
    let record: MeetingRecord
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Rename meeting").font(.title3)
            Text("\(record.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(record.sourceApplication.displayName)")
                .font(.caption).foregroundStyle(.secondary)
            TextField("Meeting title", text: $title).onSubmit(save)
            Text(record.acceptance.isPending ? "Saved with this title when it goes to Bruce." : "Updates the title on Bruce and in Notion. Nothing is re-uploaded or re-transcribed.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Rename", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
        .onAppear { title = record.title }
    }

    private func save() {
        guard !saving else { return }
        saving = true
        Task {
            let renamed = await controller.rename(record.id, to: title)
            saving = false
            if renamed { dismiss() }
        }
    }
}

struct LibraryView: View {
    @ObservedObject var controller: ArchiveController
    @State private var search = ""
    @State private var renaming: MeetingRecord?
    @State private var transcriptResults: [WorkerSearchResult] = []
    @State private var transcriptSearchStatus: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(controller.status).font(.headline)
                Spacer()
                Button("Refresh") {
                    controller.refresh()
                    Task { await controller.refreshWorkerStatuses(force: true) }
                }
                SettingsLink { Image(systemName: "gear") }
            }
            if let failure = controller.failure {
                HStack(alignment: .top) {
                    Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                    Text(failure).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button("Dismiss") { controller.clearFailure() }
                }.padding(12).background(.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            if let failure = controller.workerStatusFailure {
                HStack(alignment: .top) {
                    Image(systemName: "network.slash").foregroundStyle(.secondary)
                    Text("Bruce status is unavailable: \(failure)").font(.callout).textSelection(.enabled)
                    Spacer()
                }.padding(10).background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
            TextField("Search titles and transcripts", text: $search)
                .task(id: search) { await searchTranscripts() }
            if let transcriptSearchStatus {
                Text(transcriptSearchStatus).font(.caption).foregroundStyle(.secondary)
            }
            if !transcriptResults.isEmpty {
                GroupBox("Said in meetings") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 8) {
                            ForEach(transcriptResults) { result in
                                VStack(alignment: .leading, spacing: 3) {
                                    Button(controller.meetings.first { $0.id == result.meetingID }?.title ?? result.title ?? "Meeting") {
                                        controller.openInViewer(result.meetingID)
                                    }.buttonStyle(.link)
                                    ForEach(Array(result.matches.enumerated()), id: \.offset) { _, match in
                                        Text("\(Duration.seconds(match.startSeconds).formatted(.time(pattern: .minuteSecond))) \(match.speaker.map { "\($0): " } ?? "")\(match.text)")
                                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                                    }
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 180)
                }
            }
            List {
                ForEach(controller.meetings.filter { record in
                    if case .discarded = record.acceptance { return false }
                    return search.isEmpty || record.title.localizedCaseInsensitiveContains(search)
                }, id: \.id) { record in
                    HStack {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(record.title).font(.headline)
                            Text("\(record.startedAt.formatted()) · \(Duration.seconds(record.endedAt.timeIntervalSince(record.startedAt)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))) · \(record.sourceApplication.displayName)")
                                .font(.caption).foregroundStyle(.secondary)
                            Text(jobLabel(record)).font(.caption).foregroundStyle(.secondary)
                            if controller.followUpPhase(for: record).isBusy {
                                ProgressView().controlSize(.small)
                            }
                        }
                        Spacer()
                        // Open, Transcript and Speakers all need Bruce, so a capture that can't be archived gets none.
                        if !controller.cannotArchive(record) {
                            if controller.canRename(record) {
                                Button("Rename…") { renaming = record }
                            }
                            Button("Open") { controller.openInViewer(record.id) }
                                .help("Listen with the transcript in Bruce's viewer")
                            Button("Transcript") { controller.openTranscript(record.id) }
                                .help("Download the transcript as Markdown")
                            Button("Speakers…") { controller.showFollowUp(record.id) }
                            if currentWorkerStatus(record)?.retryStage != nil {
                                Button("Retry") { controller.retryWorker(record.id) }
                            }
                        }
                    }.padding(.vertical, 6)
                }
            }
            .sheet(item: $renaming) { record in
                RenameMeetingSheet(controller: controller, record: record)
            }
            .overlay {
                if controller.meetings.isEmpty { ContentUnavailableView("No meetings yet", systemImage: "waveform", description: Text("Calls appear here once they're recorded. Check the permissions in Settings first.")) }
            }
        }.padding(20)
    }

    private func searchTranscripts() async {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.count >= 2 else {
            transcriptResults = []
            transcriptSearchStatus = nil
            return
        }
        // Debounce: each keystroke restarts this task, so only a pause searches.
        try? await Task.sleep(for: .milliseconds(500))
        guard !Task.isCancelled else { return }
        transcriptSearchStatus = "Searching transcripts on Bruce…"
        do {
            let results = try await controller.searchTranscripts(query)
            guard !Task.isCancelled else { return }
            transcriptResults = results
            transcriptSearchStatus = results.isEmpty ? "No transcript matches" : nil
        } catch {
            guard !Task.isCancelled else { return }
            transcriptResults = []
            transcriptSearchStatus = "Transcript search unavailable: \(error.localizedDescription)"
        }
    }

    private func jobLabel(_ record: MeetingRecord) -> String {
        if record.acceptance.isPending { return "Saving shortly" }
        guard let job = controller.jobs.first(where: { $0.meetingID == record.id }) else { return "Saved locally" }
        if job.status == .failed { return MeetingFollowUpPhase.notArchived(reason: job.lastError).detail }
        if let error = job.lastError { return "Waiting to retry: \(error)" }
        if job.status == .succeeded {
            return currentWorkerStatus(record)?.detail
                ?? (controller.workerStatusFailure == nil
                    ? "Archived • checking processing status"
                    : "Archived • remote status unavailable")
        }
        return "Archive: \(job.status.rawValue)"
    }

    private func currentWorkerStatus(_ record: MeetingRecord) -> WorkerMeetingStatus? {
        guard let status = controller.workerStatuses[record.id], status.manifestRevision == record.metadataRevision else { return nil }
        return status
    }
}

struct MeetingFollowUpView: View {
    @ObservedObject var controller: ArchiveController
    let meetingID: UUID

    var body: some View {
        if let record = controller.meetings.first(where: { $0.id == meetingID }) {
            let phase = controller.followUpPhase(for: record)
            VStack(alignment: .leading, spacing: 16) {
                Text(record.title).font(.title2).lineLimit(2)
                if controller.workerStatuses[meetingID]?.speakerReview == .available,
                   controller.workerStatuses[meetingID]?.manifestRevision == record.metadataRevision {
                    SpeakerReviewView(
                        meetingID: meetingID,
                        revision: record.metadataRevision,
                        configuration: controller.transferConfiguration,
                        // A save that changed anything already refreshed Bruce's status.
                        onComplete: { controller.closeFollowUp() },
                        onReviewChanged: { controller.speakerReviewChanged() },
                        onLater: { controller.closeFollowUp() }
                    )
                } else if case .notArchived = phase {
                    Spacer()
                    HStack(spacing: 12) {
                        Image(systemName: "info.circle").font(.largeTitle)
                        Text(phase.detail).font(.headline)
                    }
                    Text("Nothing is sent to Bruce, so there's no transcript or speaker review for this recording.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    HStack {
                        Spacer()
                        Button("Close") { controller.closeFollowUp() }
                    }
                } else {
                    Spacer()
                    HStack(spacing: 12) {
                        if phase.isBusy { ProgressView().controlSize(.large) }
                        else { Image(systemName: "clock.badge.exclamationmark").font(.largeTitle) }
                        Text(phase.detail).font(.headline)
                    }
                    Text("Your recording is saved. You can close this window. Once Bruce has worked out who spoke, any voices it doesn't recognize can be named from Speakers… in the library whenever you like.")
                        .foregroundStyle(.secondary)
                    Spacer()
                    HStack {
                        if controller.workerStatuses[meetingID]?.manifestRevision == record.metadataRevision,
                           controller.workerStatuses[meetingID]?.retryStage != nil {
                            Button("Retry") { controller.retryWorker(meetingID) }
                        }
                        Button("Refresh") { controller.speakerReviewChanged() }
                        Spacer()
                        Button("Continue in background") { controller.closeFollowUp() }
                    }
                }
            }.padding(20)
        }
    }
}

struct ArchiveSettingsView: View {
    @ObservedObject var controller: ArchiveController
    @ObservedObject var settings: AppSettings
    @StateObject private var permissions = AppPermissions()
    @State private var calendars: [(id: String, title: String)] = []
    @State private var loginStatus = ""
    private var service: SMAppService { .agent(plistName: "com.mikerosoft.meeting-archive.plist") }

    var body: some View {
        Form {
            if let failure = permissions.failure {
                Section {
                    Label(failure, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                        .textSelection(.enabled)
                }
            }
            Section("Recording") {
                Text("Whenever an app uses the microphone, Meeting Archive records your mic and everything your Mac plays as two audio tracks. Recordings under a minute, or where nobody else spoke, are deleted automatically. Record now (\(GlobalHotKey.recordToggleDescription)) covers anything else, like a meeting in the room.")
                ForEach([
                    AppPermissionKind.microphone,
                    .systemAudio,
                    .notifications,
                ]) { permission in
                    PermissionRow(permission: permission, status: permissions.status(for: permission)) {
                        Task { await permissions.performAction(for: permission, calendar: controller.calendar) }
                    }
                }
            }
            Section("Never record these apps") {
                let ignored = settings.ignoredBundleIDs.filter { !AppSettings.isMeetingArchive($0) }
                let named = ignored.compactMap { id in AppNames.installedName(for: id).map { (id: id, name: $0) } }
                    .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
                ForEach(named, id: \.id) { app in
                    HStack {
                        Text(app.name)
                        Spacer()
                        Button("Record it") { settings.stopIgnoring(app.id) }
                    }
                }
                if ignored.count > named.count {
                    Text("Also ignored: Siri, dictation and other system listeners, plus dictation and recording apps you don't have installed.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                let seen = controller.recentMicUsers.filter { !settings.isIgnored($0.bundleIdentifier) }
                if !seen.isEmpty {
                    Text("Recently used the mic").font(.caption).foregroundStyle(.secondary)
                    ForEach(seen, id: \.self) { user in
                        HStack {
                            Text(user.displayName)
                            Spacer()
                            Button("Never record") { settings.ignore(user.bundleIdentifier) }
                        }
                    }
                }
            }
            Section("Start automatically") {
                HStack {
                    Button("Enable at login") {
                        do { try service.register(); loginStatus = service.status == .enabled ? "Enabled" : "Allow Meeting Archive in Login Items" }
                        catch { controller.fail(error.localizedDescription) }
                    }
                    Button("Disable at login") { Task { do { try await service.unregister(); loginStatus = "Disabled" } catch { controller.fail(error.localizedDescription) } } }
                    Text(loginStatus).foregroundStyle(.secondary)
                }
            }
            Section("Calendar suggestions") {
                Text("Select your personal and Convex calendars. Accounts must be added in macOS Internet Accounts.").font(.caption).foregroundStyle(.secondary)
                PermissionRow(permission: .calendar, status: permissions.status(for: .calendar)) {
                    Task {
                        await permissions.performAction(for: .calendar, calendar: controller.calendar)
                        loadCalendars()
                    }
                }
                if !calendars.isEmpty, settings.selectedCalendarIDs.isEmpty {
                    Label("No calendars selected, so meetings are not named from your calendar.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                ForEach(calendars, id: \.id) { calendar in
                    Toggle(calendar.title, isOn: Binding(get: { settings.selectedCalendarIDs.contains(calendar.id) }, set: { selected in
                        if selected { settings.selectedCalendarIDs.insert(calendar.id) } else { settings.selectedCalendarIDs.remove(calendar.id) }
                    }))
                }
            }
            Section("Bruce archive") {
                TextField("SSH host", text: $settings.archiveHost)
                TextField("Archive directory", text: $settings.archiveRoot)
                TextField("Viewer address", text: $settings.viewerURL)
                Toggle("This directory is covered by Bruce’s backup; remove verified local media", isOn: $settings.backupCoverageVerified)
                    .help("Media is removed only after Bruce verifies every file and saves its processing job.")
            }
        }
        .formStyle(.grouped)
        .onAppear { loginStatus = service.status == .enabled ? "Enabled" : "Disabled" }
        .task { await refreshPermissionsAndCalendars() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshPermissionsAndCalendars() }
        }
    }

    private func refreshPermissionsAndCalendars() async {
        await permissions.refresh()
        loadCalendars()
    }

    private func loadCalendars() {
        controller.calendar.reload()
        calendars = controller.calendar.calendars()
        if settings.selectedCalendarIDs.isEmpty {
            settings.selectedCalendarIDs = controller.calendar.defaultCalendarIDs()
        }
    }
}

private struct PermissionRow: View {
    let permission: AppPermissionKind
    let status: AppPermissionStatus
    let action: () -> Void

    var body: some View {
        HStack {
            Text(permission.title)
            Spacer()
            Button(buttonTitle, action: action)
                .disabled(status == .granted)
        }
    }

    private var buttonTitle: String {
        switch status {
        case .notRequested:
            return permission == .calendar ? "Not requested · Connect" : "Not requested · Allow"
        case .granted:
            return "Granted"
        case .denied:
            return "Denied · Open Settings"
        case .restricted:
            return "Restricted · Open Settings"
        case .unknown:
            return "Unknown · Open Settings"
        case .cannotCheck:
            return "Can't be checked · Open Settings"
        }
    }
}
