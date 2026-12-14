import AppKit
import Foundation

// MARK: - Menus & User-Facing Status

/// Menu-bar construction and the user-facing status surface (stats line, Live
/// Brief toggles, recent-notes submenu, speaker identification, error banner).
/// Split out of `AppDelegate` to keep the delegate focused on the recording and
/// meeting lifecycle; all state still lives on `AppDelegate`.
extension AppDelegate {

    // MARK: - Menu Updates

    /// Rebuilds the Notes submenu (and refreshes the Main menu) on open.
    @MainActor
    func menuNeedsUpdate(_ menu: NSMenu) {
        switch menu.title {
        case "Main":
            let stats = UsageStats.shared
            let weekMeetings = stats.meetingsThisWeek(in: settings.notesFolder)
            var statsLine = "\(weekMeetings) meeting\(weekMeetings == 1 ? "" : "s") this week · \(stats.dictationCount) dictations"
            // Surface the running cost estimate when there's been any spend.
            if !settings.localOnlyMode, stats.estimatedCostUSD >= 0.01 {
                statsLine += " · ~\(UsageStats.currency(stats.estimatedCostUSD))"
                // Flag when this month's spend has crossed the soft budget.
                if stats.isOverBudget {
                    statsLine += " ⚠️ over budget"
                }
            }
            statsMenuItem?.title = statsLine
            // Which service transcribed last, so a silent switch to on-device is visible.
            if let engine = appState.transcriptionEngine, let at = appState.transcriptionEngineAt {
                let ago = Int(Date().timeIntervalSince(at))
                let when = ago < 90 ? "just now" : (ago < 3600 ? "\(ago / 60) min ago" : "earlier")
                engineMenuItem?.title = "Transcription: \(engine.detailedLabel) · \(when)"
                engineMenuItem?.isHidden = false
            } else {
                engineMenuItem?.isHidden = true
            }
            // Mic mute: only when enabled; the title says what the click will do.
            muteMicMenuItem?.isHidden = !settings.micMuteEnabled
            let micMuted = MainActor.assumeIsolated { MicMute.shared.isMuted }
            muteMicMenuItem?.title = micMuted ? "Unmute Microphone" : "Mute Microphone"
            muteMicMenuItem?.image = NSImage(systemSymbolName: micMuted ? "mic.fill" : "mic.slash", accessibilityDescription: nil)
            // Pause only makes sense mid-meeting — hide it otherwise.
            pauseMenuItem?.isHidden = !appState.isMeetingMode
            // Live Brief show/hide — only while its panel is running.
            let live = LiveMeetingAssistant.shared
            // Available whenever a meeting is running and the brief could run —
            // so it can be started mid-meeting even if it began switched off.
            let canRunLive = !settings.localOnlyMode && KeychainService.groqAPIKey() != nil
            liveBriefMenuItem?.isHidden = !(appState.isMeetingMode && canRunLive)
            liveBriefMenuItem?.title = live.isActive
                ? (live.visible ? "Hide Live Brief" : "Show Live Brief")
                : (live.ended ? "Resume Live Brief" : "Start Live Brief")
            // "Turn Off" only makes sense while it's actively running.
            liveBriefEndMenuItem?.isHidden = !live.isActive
            // Error banner — visible only when there's a recent failure.
            if let message = appState.lastError {
                errorMenuItem?.isHidden = false
                errorMenuItem?.title = "\(message)  (click to dismiss)"
            } else {
                errorMenuItem?.isHidden = true
            }

        case "Recent Notes":
            menu.removeAllItems()

            // Current (or latest) meeting notes — same action as ⌃⌥N —
            // and today's quick notes, the two "get me to my notes" verbs.
            let openItem = NSMenuItem(title: appState.isMeetingMode ? "Open Current Meeting Notes" : "Open Latest Meeting Notes",
                                      action: #selector(openNotes), keyEquivalent: shortcutLetter(.openNotes))
            openItem.keyEquivalentModifierMask = [.control, .option]
            openItem.target = self
            menu.addItem(openItem)
            // Title reflects what actually opens: today's file if it exists,
            // otherwise the most recent quick-notes file, otherwise the folder.
            let hasTodayQuickNotes = FileManager.default.fileExists(
                atPath: MeetingNotesWriter.todaysQuickNotesURL().path)
            let quickNotesTitle = hasTodayQuickNotes
                ? "Open Today's Quick Notes"
                : (MeetingNotesWriter.latestQuickNotesFile() != nil ? "Open Latest Quick Notes" : "Open Quick Notes Folder")
            let quickNotesItem = NSMenuItem(title: quickNotesTitle, action: #selector(openTodaysQuickNotes), keyEquivalent: "")
            quickNotesItem.target = self
            menu.addItem(quickNotesItem)
            menu.addItem(NSMenuItem.separator())

            // Only the 5 most recent here — the Catalog (below) is the full,
            // searchable browser.
            let files = MeetingNotesWriter.allMeetingFiles(under: settings.notesFolder).prefix(5)

            if files.isEmpty {
                let empty = NSMenuItem(title: "No meetings yet", action: nil, keyEquivalent: "")
                empty.isEnabled = false
                menu.addItem(empty)
            }
            // Group by day so the menu mirrors the notes-folder hierarchy.
            var currentDay = ""
            for file in files {
                let stamp = file.deletingPathExtension().lastPathComponent
                    .replacingOccurrences(of: "Meeting_", with: "")   // yyyy-MM-dd_HH-mm-ss
                let day = String(stamp.prefix(10))
                let time = stamp.count > 11
                    ? String(stamp.dropFirst(11)).replacingOccurrences(of: "-", with: ":")
                    : stamp
                if day != currentDay {
                    currentDay = day
                    let header = NSMenuItem(title: DateDisplay.day(day), action: nil, keyEquivalent: "")
                    header.isEnabled = false
                    menu.addItem(header)
                }
                let item = NSMenuItem(title: time, action: #selector(openMeetingFile(_:)), keyEquivalent: "")
                item.indentationLevel = 1
                item.target = self
                item.representedObject = file
                menu.addItem(item)
            }
            // The Catalog is the single, full, searchable notes browser — this
            // submenu is just quick jumps, so link out to it explicitly.
            if !files.isEmpty {
                let browseItem = NSMenuItem(title: "Browse All Notes in Catalog…", action: #selector(showCatalogNotes), keyEquivalent: "")
                browseItem.indentationLevel = 0
                browseItem.target = self
                menu.addItem(browseItem)
            }
            menu.addItem(NSMenuItem.separator())
            let renameItem = NSMenuItem(title: "Identify Speakers…", action: #selector(showRenameSpeakers), keyEquivalent: "")
            renameItem.target = self
            menu.addItem(renameItem)
            let folderItem = NSMenuItem(title: "Open Notes Folder…", action: #selector(openNotesFolder), keyEquivalent: "")
            folderItem.target = self
            menu.addItem(folderItem)

        default:
            break
        }
    }

    // MARK: - Menu Actions

    @objc func clearDictationHistory() {
        dictationHistory.removeAll()
    }

    /// Open a meeting note in the in-app viewer/editor (which itself offers
    /// "Open in Default App", "Reveal in Finder", and "Draft Follow-up").
    @objc func openMeetingFile(_ sender: NSMenuItem) {
        guard let url = sender.representedObject as? URL else { return }
        NotesViewerWindowController.present(fileURL: url)
    }

    /// Rename Them / Them 2 to real names — per meeting. Opens with the live
    /// meeting preselected when one is running; renames touch only the chosen
    /// file, and live-session overrides apply only to the current meeting.
    @objc func showRenameSpeakers() {
        presentRenameSpeakers(preselect: nil)
    }

    /// From the notes viewer: rename speakers with that note preselected.
    @objc func renameSpeakersForFile(_ note: Notification) {
        presentRenameSpeakers(preselect: note.object as? URL)
    }

    private func presentRenameSpeakers(preselect: URL?) {
        renameSpeakersWindowController = RenameSpeakersWindowController(
            liveFile: meetingNotes.currentFilePath,
            preselect: preselect,
            onRename: { [weak self] old, new, personID, file in
                guard let self else { return }
                // Manual identification only: rename the label in this note and
                // link the person to it. No voiceprint is taught — cross-meeting
                // acoustic auto-identification was removed (too unreliable).
                if let personID {
                    Task { @MainActor in CatalogStore.shared.linkPerson(personID, toFile: file) }
                }
                // Keep a live meeting using the new name for later segments.
                if self.meetingNotes.currentFilePath == file {
                    self.meetingNotes.setNameOverride(new, replacing: old)
                }
            })
        renameSpeakersWindowController?.bringToFront()
    }

    /// Opens today's QuickNotes file, or the most recent one, or the folder.
    @objc func openTodaysQuickNotes() {
        if let url = MeetingNotesWriter.latestQuickNotesFile() {
            NSWorkspace.shared.open(url)
        } else {
            let folder = settings.quickNotesFolder
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(folder)
        }
    }

    @objc func openNotesFolder() {
        let folder = settings.notesFolder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(folder)
    }

    // MARK: - Error Surface

    /// Surface a non-fatal error: remember it for the menu and post a
    /// notification. Safe to call from any thread.
    func reportError(_ message: String) {
        Log.app.error("❗️ \(message)")
        DiagnosticsLog.shared.record(message)
        Task { @MainActor in
            self.appState.lastError = message
            if self.settings.errorNotifications {
                NotificationManager.shared.notifyError(message)
            }
        }
    }

    /// Clear the current surfaced error (from the menu).
    @objc func dismissLastError() {
        appState.lastError = nil
    }

    func showError(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "GhostWriter"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
            NSWorkspace.shared.open(url)
        }
    }
}

// MARK: - Microphone mute

extension AppDelegate {

    /// Track the default input and keep the menu-bar icon in step with its mute
    /// state — including a mute made elsewhere (System Settings, another app).
    @MainActor func setUpMicMute() {
        micMuteObserver = nil
        guard settings.micMuteEnabled else { refreshStatusIcon(); return }
        MicMute.shared.start()
        micMuteObserver = MicMute.shared.$isMuted
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshStatusIcon() }
    }

    /// "Muted by default": mute the mic as GhostWriter starts, so it is only live
    /// when you unmute it on purpose (⌃⌥U) for a call.
    @MainActor func applyMuteOnLaunch() {
        guard settings.micMuteEnabled, settings.micMuteOnStart else { return }
        MicMute.shared.start()
        if MicMute.shared.isSupported { MicMute.shared.setMuted(true) }   // every input, even if the default already is
    }

    /// The meeting is over: put the mic back to muted, ready for the next call —
    /// only when you keep it muted by default.
    @MainActor func applyMuteAfterMeeting() {
        guard settings.micMuteEnabled, settings.micMuteOnStart, settings.micMuteAfterMeeting else { return }
        MicMute.shared.start()
        if MicMute.shared.isSupported { MicMute.shared.setMuted(true) }   // every input, even if the default already is
    }

    /// On quit: with "muted by default" the mic goes back to muted (whatever you left
    /// it at during a call); otherwise it is unmuted only if you asked for that.
    @MainActor func applyMuteOnQuit() {
        guard settings.micMuteEnabled else { return }
        if settings.micMuteOnStart {
            if MicMute.shared.isSupported { MicMute.shared.setMuted(true) }   // every input, even if the default already is
        } else if settings.micMuteRestoreOnQuit, MicMute.shared.isMuted {
            MicMute.shared.setMuted(false)
        }
    }

    /// `pkill` / `kill` (and `./ship.sh`, which restarts the app) send SIGTERM,
    /// which would skip `applicationWillTerminate` — route it through a normal quit
    /// so the mic's quit state is applied.
    func installTerminationSignalHandlers() {
        for sig in [SIGTERM, SIGINT] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { NSApp.terminate(nil) }
            source.resume()
            terminationSignalSources.append(source)
        }
    }

    /// Settings turned the feature on or off. Turning it off while muted unmutes —
    /// there'd be no hotkey left to undo it.
    @MainActor func micMuteSettingChanged() {
        if !settings.micMuteEnabled, MicMute.shared.isMuted { MicMute.shared.setMuted(false) }
        if !settings.micMuteEnabled { MicMute.shared.stop() }
        setUpMicMute()
    }

    /// Menu item and ⌃⌥U hotkey.
    @MainActor @objc func toggleMicMute() {
        guard settings.micMuteEnabled else { return }
        MicMute.shared.start()
        guard MicMute.shared.isSupported else {
            let name = MicMute.shared.deviceName
            reportError("\(name.isEmpty ? "The current microphone" : name) can't be muted from here — it has no mute or volume control.")
            return
        }
        let muted = MicMute.shared.toggle()
        NSSound(named: muted ? "Funk" : "Pop")?.play()
    }

    /// The menu-bar icon for the current state: a red slashed mic while muted (so it
    /// is visible at a glance), headphones during Meeting Mode, else the waveform.
    @MainActor func refreshStatusIcon() {
        guard let button = statusItem?.button else { return }
        let separate = settings.micMuteEnabled && settings.micMuteSeparateIcon
        // With its own mic icon, the main icon only tells the app's state; otherwise it
        // doubles as the mute indicator (a red slashed mic while muted).
        let muted = !separate && settings.micMuteEnabled && MicMute.shared.isMuted
        let (symbol, label) = muted ? ("mic.slash.circle.fill", "GhostWriter — microphone muted")
            : appState.isMeetingMode ? ("headphones.circle.fill", "Meeting Mode")
            : ("waveform.circle.fill", "GhostWriter")
        let base = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        if muted {
            // A template image is drawn in the menu bar's own black/white and ignores
            // tint — so paint it: white glyph on a red disc, which stays vivid on any bar.
            let colors = NSImage.SymbolConfiguration(paletteColors: [.white, .systemRed])
            let painted = base?.withSymbolConfiguration(colors)
            painted?.isTemplate = false
            button.image = painted
        } else {
            base?.isTemplate = true
            button.image = base
        }
        button.image?.size = NSSize(width: 18, height: 18)
        refreshMicStatusItem(show: separate)
    }

    /// The second menu-bar icon: a red slashed mic while muted, a green mic while live.
    /// Click it to mute or unmute. Created and removed with the setting.
    @MainActor private func refreshMicStatusItem(show: Bool) {
        guard show else {
            if let item = micStatusItem { NSStatusBar.system.removeStatusItem(item); micStatusItem = nil }
            return
        }
        if micStatusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.target = self
            item.button?.action = #selector(toggleMicMute)
            micStatusItem = item
        }
        guard let button = micStatusItem?.button else { return }
        let muted = MicMute.shared.isMuted
        let symbol = muted ? "mic.slash.fill" : "mic.fill"
        let label = muted ? "Microphone muted — click to unmute" : "Microphone live — click to mute"
        let colors = NSImage.SymbolConfiguration(paletteColors: [muted ? .systemRed : .systemGreen])
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)?.withSymbolConfiguration(colors)
        image?.isTemplate = false
        image?.size = NSSize(width: 16, height: 16)
        button.image = image
        button.toolTip = label
    }
}

// MARK: - Speaker status icon

extension AppDelegate {

    /// Track the default output and keep the speaker icon in step with it. Called at
    /// launch and whenever the setting (or a settings reset) changes.
    @MainActor func setUpSpeakerStatus() {
        speakerObserver = nil
        guard settings.speakerIconEnabled else {
            SpeakerStatus.shared.stop()
            if let item = speakerStatusItem { NSStatusBar.system.removeStatusItem(item); speakerStatusItem = nil }
            return
        }
        SpeakerStatus.shared.start()
        let speaker = SpeakerStatus.shared
        speakerObserver = speaker.$isMuted.combineLatest(speaker.$volume, speaker.$deviceName)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refreshSpeakerStatusItem() }
    }

    /// Click the icon to mute or unmute the speaker.
    @MainActor @objc func toggleSpeakerMute() {
        guard SpeakerStatus.shared.isSupported else {
            let name = SpeakerStatus.shared.deviceName
            reportError("\(name.isEmpty ? "The current output" : name) can't be muted from here — it has no mute or volume control.")
            return
        }
        SpeakerStatus.shared.toggle()
    }

    /// A speaker whose waves follow the volume; red and slashed while muted.
    @MainActor private func refreshSpeakerStatusItem() {
        if speakerStatusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
            item.button?.target = self
            item.button?.action = #selector(toggleSpeakerMute)
            speakerStatusItem = item
        }
        guard let button = speakerStatusItem?.button else { return }
        let speaker = SpeakerStatus.shared
        let percent = Int((speaker.volume * 100).rounded())
        let symbol: String
        if speaker.isMuted { symbol = "speaker.slash.fill" }
        else if speaker.volume < 0.34 { symbol = "speaker.wave.1.fill" }
        else if speaker.volume < 0.67 { symbol = "speaker.wave.2.fill" }
        else { symbol = "speaker.wave.3.fill" }
        let device = speaker.deviceName.isEmpty ? "Speaker" : speaker.deviceName
        let label = speaker.isMuted ? "\(device) — muted · click to unmute" : "\(device) — volume \(percent)% · click to mute"
        let base = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        if speaker.isMuted {
            let painted = base?.withSymbolConfiguration(NSImage.SymbolConfiguration(paletteColors: [.systemRed]))
            painted?.isTemplate = false
            button.image = painted
        } else {
            base?.isTemplate = true      // the menu bar's own black/white — quiet while live
            button.image = base
        }
        button.image?.size = NSSize(width: 16, height: 16)
        button.toolTip = label
    }
}

