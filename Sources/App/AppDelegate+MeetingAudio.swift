import AppKit
import Foundation

// MARK: - Meeting Audio Processing

/// Segment-level audio handling for meeting mode: microphone ("You") capture
/// with echo suppression, system-audio ("Them") buffering with voice-based
/// diarization, and the failed-segment retry queue that recovers transcripts
/// dropped by a transient network blip. Split out of `AppDelegate`; all state
/// still lives on the delegate.
extension AppDelegate {

    // MARK: - Mic Capture (self) in Meeting Mode

    func setupMicMeetingCallback() {
        let vad = VoiceActivityDetector()
        micCapture.onAudioBuffer = { [weak self] buffer in
            guard let self, !self.isTranscriptionPaused else { return }
            self.audioRetainer?.appendMic(buffer)
            let rms = vad.calculateRMS(from: buffer)
            let isVoice = vad.rmsToDBFS(rms) >= self.settings.meetingMicThreshold  // mic threshold — louder than system audio
            self.micMeetingQueue.async { [weak self] in
                self?.processMicMeetingBuffer(buffer, isVoice: isVoice)
            }
        }
        micCapture.start()
    }

    func processMicMeetingBuffer(_ buffer: Data, isVoice: Bool) {
        let now = Date()
        if let due = micSegmentPacker.releaseDue(now: now) { transcribeSegment(due, showCaption: false) }

        // Echo suppression: if the speaker was active within the gate window, the
        // mic is almost certainly hearing the remote party through the speaker, not
        // the local user. Drop it so it isn't mislabeled as "You".
        var speakerActive = false
        if settings.echoSuppressionEnabled {
            echoGateLock.lock()
            if let last = speakerLastActiveTime, now.timeIntervalSince(last) < echoGateWindow {
                speakerActive = true
            }
            echoGateLock.unlock()
        }

        let isVoice = isVoice && !speakerActive

        if isVoice {
            if micMeetingSpeechBuffer.isEmpty { micMeetingSegmentStart = now; micSegmentPacker.speechStarted() }
            micMeetingSpeechBuffer.append(buffer)
            micMeetingLastVoiceTime = now
            if let start = micMeetingSegmentStart,
               now.timeIntervalSince(start) >= meetingMaxSegmentSeconds {
                flushMicMeetingSegment()
            }
        } else if let lastVoice = micMeetingLastVoiceTime,
                  now.timeIntervalSince(lastVoice) >= meetingSilenceDebounce,
                  !micMeetingSpeechBuffer.isEmpty {
            flushMicMeetingSegment()
        }
    }

    func flushMicMeetingSegment() {
        let captured = micMeetingSpeechBuffer
        // Stamp lines with when the speech was captured, not when the API
        // returns — keeps interleaved You/Them lines in true order.
        let capturedAt = micMeetingSegmentStart ?? Date()
        micMeetingSpeechBuffer = Data()
        micMeetingLastVoiceTime = nil
        micMeetingSegmentStart = nil

        let minBytes = 16000 * 2 / 2
        guard captured.count >= minBytes else { return }

        let segment = SegmentPacker.Segment(audio: captured, capturedAt: capturedAt, speaker: "You")
        guard settings.packShortSegments else { transcribeSegment(segment, showCaption: false); return }
        micSegmentPacker.maxSeconds = meetingMaxSegmentSeconds
        for ready in micSegmentPacker.offer(segment, now: Date()) { transcribeSegment(ready, showCaption: false) }
    }

    /// Send the mic channel's held short segment, if any (call on micMeetingQueue).
    func drainMicSegments() {
        if let held = micSegmentPacker.drain() { transcribeSegment(held, showCaption: false) }
    }

    func processMeetingBuffer(_ buffer: Data, isVoice: Bool, rms: Float) {
        // Must be called on meetingQueue
        let now = Date()
        if let due = systemSegmentPacker.releaseDue(now: now) { transcribeSegment(due, showCaption: true) }

        if isVoice {
            // Mark the speaker as active so the mic path can suppress echo.
            echoGateLock.lock()
            speakerLastActiveTime = now
            echoGateLock.unlock()

            if meetingSpeechBuffer.isEmpty {
                meetingSegmentStart = now
                systemSegmentPacker.speechStarted()
                DispatchQueue.main.async { [weak self] in
                    self?.appState.isSpeakerActive = true
                    self?.appState.audioLevel = rms
                }
            }
            meetingSpeechBuffer.append(buffer)
            meetingLastVoiceTime = now

            // Flush if segment is too long (Whisper's 25s limit)
            if let start = meetingSegmentStart,
               now.timeIntervalSince(start) >= meetingMaxSegmentSeconds {
                flushMeetingSegment()
            }
        } else {
            // Update UI level
            DispatchQueue.main.async { [weak self] in
                self?.appState.audioLevel = rms
            }

            // Check if we've been silent long enough after speech
            if let lastVoice = meetingLastVoiceTime,
               now.timeIntervalSince(lastVoice) >= meetingSilenceDebounce,
               !meetingSpeechBuffer.isEmpty {
                flushMeetingSegment()
                DispatchQueue.main.async { [weak self] in
                    self?.appState.isSpeakerActive = false
                }
            }
        }
    }

    // MARK: - Failed-Segment Retry Queue

    /// Queue a failed segment for retry (main thread).
    func enqueueFailedSegment(audio: Data, speaker: String, capturedAt: Date) {
        retryQueue.append(PendingSegment(audio: audio, speaker: speaker, capturedAt: capturedAt, attempts: 1))
        Log.meeting.warning("⚠️ Segment transcription failed — queued for retry (\(self.retryQueue.count) pending)")
        if retryTimer == nil {
            retryTimer = Timer.scheduledTimer(
                timeInterval: max(5, settings.retryIntervalSeconds), target: self,
                selector: #selector(drainRetryQueue), userInfo: nil, repeats: true)
        }
    }

    @objc func drainRetryQueue() {
        guard !retryQueue.isEmpty else {
            retryTimer?.invalidate(); retryTimer = nil
            return
        }
        let pending = retryQueue
        retryQueue.removeAll()

        Task { @MainActor [weak self] in
            guard let self else { return }
            for var segment in pending {
                do {
                    let text = try await self.transcribeMeetingSegment(segment.audio, capturedAt: segment.capturedAt, speaker: segment.speaker)
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty, !self.whisperHallucinations.contains(trimmed.lowercased()) {
                        self.meetingNotes.append(segment: trimmed, speaker: segment.speaker, at: segment.capturedAt)
                        Log.meeting.info("✅ Recovered segment from \(segment.capturedAt)")
                    }
                } catch let error as OfflineTranscriber.OfflineError where error.isNoSpeech {
                    continue   // no words in it — not a failure worth retrying or flagging
                } catch {
                    segment.attempts += 1
                    if segment.attempts >= self.maxRetryAttempts {
                        self.writeFailureMarker(for: segment)
                    } else {
                        self.retryQueue.append(segment)
                    }
                }
            }
            if self.retryQueue.isEmpty {
                self.retryTimer?.invalidate(); self.retryTimer = nil
            }
        }
    }

    /// A gap should be visible in the notes, not silent.
    func writeFailureMarker(for segment: PendingSegment) {
        let seconds = segment.audio.count / (16000 * 2)
        meetingNotes.appendMarker("⚠️ Transcription failed for a \(seconds)s segment captured around this time")
        Log.meeting.error("❌ Gave up on segment from \(segment.capturedAt) after \(self.maxRetryAttempts) attempts")
    }

    /// Wait for in-flight segment transcriptions to finish (bounded).
    func waitForPendingTranscriptions(timeout: TimeInterval) async {
        let deadline = Date().addingTimeInterval(timeout)
        while pendingTranscriptions > 0 && Date() < deadline {
            try? await Task.sleep(nanoseconds: 300_000_000)
        }
        if pendingTranscriptions > 0 {
            Log.meeting.warning("⚠️ \(self.pendingTranscriptions) transcription(s) still pending at meeting end — proceeding")
        }
    }

    /// At meeting end: one final retry for queued failures, then whatever is
    /// still failing becomes a visible marker before the file is finalized.
    @MainActor
    func finalRetryPass() async {
        retryTimer?.invalidate(); retryTimer = nil
        let pending = retryQueue
        retryQueue.removeAll()

        for segment in pending {
            do {
                let text = try await transcribeMeetingSegment(segment.audio, capturedAt: segment.capturedAt, speaker: segment.speaker)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !whisperHallucinations.contains(trimmed.lowercased()) {
                    meetingNotes.append(segment: trimmed, speaker: segment.speaker, at: segment.capturedAt)
                }
            } catch {
                writeFailureMarker(for: segment)
            }
        }
    }

    /// Experimental voice-based diarization for remote audio: each segment's
    /// voice fingerprint (pitch, timbre) is clustered into speaker profiles,
    /// so distinct voices get distinct labels (Them / Them 2 / …).
    /// Must be called on meetingQueue.
    func diarizedSpeakerLabel(for audio: Data) -> String {
        guard settings.diarizationEnabled else { return "Them" }
        return speakerProfiler.label(for: audio)
    }

    func flushMeetingSegment() {
        // Must be called on meetingQueue
        let capturedAudio = meetingSpeechBuffer
        let capturedAt = meetingSegmentStart ?? Date()
        meetingSpeechBuffer = Data()
        meetingLastVoiceTime = nil
        meetingSegmentStart = nil

        guard !capturedAudio.isEmpty else { return }

        // Require at least 0.5s of audio (16kHz × 2 bytes × 0.5s = 16000 bytes)
        // Whisper hallucinates on very short clips
        let minBytes = 16000 * 2 / 2  // 0.5s at 16kHz Int16
        guard capturedAudio.count >= minBytes else {
            Log.meeting.debug("⏭ Segment too short (\(capturedAudio.count) bytes), skipping")
            return
        }

        let segment = SegmentPacker.Segment(audio: capturedAudio, capturedAt: capturedAt,
                                            speaker: diarizedSpeakerLabel(for: capturedAudio))
        guard settings.packShortSegments else { transcribeSegment(segment, showCaption: true); return }
        systemSegmentPacker.maxSeconds = meetingMaxSegmentSeconds
        for ready in systemSegmentPacker.offer(segment, now: Date()) { transcribeSegment(ready, showCaption: true) }
    }

    /// Send the system channel's held short segment, if any (call on meetingQueue).
    func drainSystemSegments() {
        if let held = systemSegmentPacker.drain() { transcribeSegment(held, showCaption: true) }
    }

    /// Transcribe a meeting segment and record which engine did it. A change of engine
    /// (Groq → on-device because its quota ran low, and back) leaves a marker in the note
    /// at that point, stamped with when the speech was captured.
    func transcribeMeetingSegment(_ audio: Data, capturedAt: Date, speaker: String) async throws -> String {
        let (text, engine) = try await transcribeTracked(audio, context: meetingNotes.promptContext, engine: engineTimeline.preferred)
        let seconds = AudioTranscoder.seconds(ofPCMBytes: audio.count)
        recordingSidecar.record(speaker: speaker, capturedAt: capturedAt, seconds: seconds, engine: engine.label)
        if let event = engineTimeline.record(engine, capturedAt: capturedAt, audioSeconds: seconds),
           let marker = EngineTimeline.markerText(for: event) {
            Log.meeting.info("🎙️ \(marker)")
            if settings.transcriptionProvenance { meetingNotes.appendMarker(marker, at: capturedAt) }
        }
        return text
    }

    /// Transcribe one segment and write it to the notes — the single path for both
    /// channels. A failure goes to the retry queue instead of dropping the speech.
    private func transcribeSegment(_ segment: SegmentPacker.Segment, showCaption: Bool) {
        beginPendingTranscription()
        Task {
            defer { self.endPendingTranscription() }
            do {
                let text = try await self.transcribeMeetingSegment(segment.audio, capturedAt: segment.capturedAt, speaker: segment.speaker)
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                // Discard known Whisper hallucinations (it invents text on near-silence).
                guard !trimmed.isEmpty, !self.whisperHallucinations.contains(trimmed.lowercased()) else { return }
                Log.meeting.debug("📡 \(segment.speaker): segment transcribed (\(trimmed.count) chars)")
                self.meetingNotes.append(segment: trimmed, speaker: segment.speaker, at: segment.capturedAt)
                if showCaption, self.settings.overlayMode == .captions {
                    await MainActor.run { [weak self] in self?.appState.meetingCaption = trimmed }
                }
            } catch let error as OfflineTranscriber.OfflineError where error.isNoSpeech {
                // The engine ran fine and found no words (silence, music, another language) —
                // nothing to retry and no gap to flag.
                Log.meeting.info("🔇 \(segment.speaker): no speech recognised in a \(segment.audio.count / 32_000)s segment")
            } catch {
                Log.meeting.error("❌ \(segment.speaker) transcription error: \(error.localizedDescription)")
                await MainActor.run { [weak self] in
                    self?.enqueueFailedSegment(audio: segment.audio, speaker: segment.speaker, capturedAt: segment.capturedAt)
                }
            }
        }
    }
}
