import Foundation
import FoundationModels

// MARK: - Apple Intelligence (on-device LLM)

/// A thin wrapper over Apple's on-device language model (Foundation Models,
/// macOS 26+ on Apple-Intelligence-capable hardware). It powers two things:
///   • **Local-only mode** — which previously skipped every AI step — can now
///     summarize, extract action items, and draft on-device, fully offline.
///   • A **fallback** for the cloud summaries when Groq is unreachable or capped.
///
/// Everything is best-effort: `isAvailable` gates on both OS version and the
/// model's runtime state, and every generate call returns nil rather than
/// throwing so callers can degrade gracefully. Output carries a source footer
/// (see `TextPolisher`) so the user always knows it came from Apple, not Groq.
enum AppleIntelligence {

    /// True only when the OS is new enough AND the on-device model is ready
    /// (downloaded, device eligible, not disabled). Safe to call on any OS.
    static var isAvailable: Bool {
        guard #available(macOS 26.0, *) else { return false }
        switch SystemLanguageModel.default.availability {
        case .available: return true
        default: return false
        }
    }

    /// A human-readable reason the model isn't usable, for Settings/diagnostics.
    static var unavailableReason: String? {
        guard #available(macOS 26.0, *) else { return "Requires macOS 26 or later." }
        switch SystemLanguageModel.default.availability {
        case .available:
            return nil
        case .unavailable(.deviceNotEligible):
            return "This Mac doesn't support Apple Intelligence."
        case .unavailable(.appleIntelligenceNotEnabled):
            return "Turn on Apple Intelligence in System Settings."
        case .unavailable(.modelNotReady):
            return "The on-device model is still downloading."
        case .unavailable:
            return "Apple Intelligence is unavailable."
        }
    }

    // MARK: Task helpers (mirror the Groq prompts, trimmed for a small model)

    /// A meeting summary with exactly the sections the cloud prompt would ask for
    /// (`TextPolisher.summarySections`). The on-device model's window is small (about
    /// 4k tokens), so a long meeting is condensed in chunks first — map-reduce — rather
    /// than clipped to its tail, so early decisions survive.
    static func summarizeMeeting(transcript: String, sectionAsks: [String]) async -> String? {
        let instructions = """
        You summarize meeting transcripts into concise Markdown. Include these sections, in order, \
        each with its exact heading even when empty (write "_None_"):
        \(sectionAsks.joined(separator: "\n"))
        Use only what's in the transcript — never invent. Do not write timestamps or placeholders. \
        Output only the Markdown.
        """
        let body = await condense(transcript)
        return await generate(instructions: instructions, prompt: body, source: "Meeting summary (on-device)").map(tidy)
    }

    /// Clean the artefacts a small model leaves: "(due: [HH:MM:SS])" / "(due: <date>)"
    /// placeholders, a doubled "- •" bullet, and diarization labels used as owners
    /// ("@Them 2" — an owner must be a person). Pure, for testing.
    static func tidy(_ markdown: String) -> String {
        var out = markdown
        let rules: [(pattern: String, template: String)] = [
            (#"\s*\(due:\s*(?:\[[0-9:HMSXx]*\]|<[^>]*>|none|n/a|unknown|tbd)\)"#, ""),
            (#"(?m)^(\s*(?:[-*]|- \[[ xX]\]))\s*[•·]\s*"#, "$1 "),
            (#"\s*—\s*@Them(?: ?\d+)?\b"#, ""),
            (#"(?m)[ \t]*\[[0-9]{1,2}:[0-9]{2}:[0-9]{2}\][ \t]*$"#, ""),     // a bare trailing timestamp the prompt didn't ask for
        ]
        for rule in rules {
            out = out.replacingOccurrences(of: rule.pattern, with: rule.template,
                                           options: [.regularExpression, .caseInsensitive])
        }
        return out
    }

    /// The title, customer/project and topics of a meeting as JSON, parsed by the same
    /// lenient parser the cloud path uses — a fallback when Groq can't be reached, so a
    /// note still gets a real title instead of "Meeting 2026-…".
    static func meetingFacts(transcript: String, includeTitle: Bool, topicOnlyTitle: Bool) async -> TextPolisher.MeetingFacts? {
        var keys: [String] = []
        if includeTitle {
            keys.append(topicOnlyTitle
                ? #""title": a short 2-5 word Title-Case topic for the meeting (no company name, no date),"#
                : #""title": a concise 3-7 word Title-Case name for the meeting, like an email subject,"#)
        }
        keys.append(#""topics": 3-6 short lowercase hyphenated subject tags,"#)
        keys.append(#""customer": the customer, partner or company name if the meeting is about one, else null,"#)
        keys.append(#""project": the project or product name if one is central, else null."#)
        let instructions = """
        Analyze this meeting transcript. Respond with ONLY a JSON object, no prose, with keys:
        \(keys.joined(separator: "\n"))
        Use null for unknown values. Do not invent names.
        """
        // Opening and close carry the topic and the outcome; the middle is rarely needed.
        let clip = transcript.count > 5_000
            ? String(transcript.prefix(2_500)) + "\n…\n" + String(transcript.suffix(2_500))
            : transcript
        guard let raw = await generate(instructions: instructions, prompt: clip, source: "Meeting facts (on-device)") else { return nil }
        let facts = TextPolisher.parseMeetingFacts(raw, includeTitle: includeTitle, includePeople: false, fields: [])
        return facts.title.isEmpty && facts.metadata.isEmpty ? nil : facts
    }

    // MARK: Long input

    /// Characters per on-device call, input only — comfortably inside the ~4k-token window
    /// once the instructions and the answer are counted.
    static let chunkChars = 5_500

    /// Split `text` into pieces of at most `limit` characters, breaking only between lines
    /// (a single oversized line is cut hard). Pure, for testing.
    static func chunks(of text: String, limit: Int) -> [String] {
        var out: [String] = [], current = ""
        func flush() { if !current.isEmpty { out.append(current); current = "" } }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = Substring(line)
            while line.count > limit {                       // pathological: one enormous line
                flush()
                out.append(String(line.prefix(limit)))
                line = line.dropFirst(limit)
            }
            if current.count + line.count + 1 > limit { flush() }
            current += (current.isEmpty ? "" : "\n") + line
        }
        flush()
        return out
    }

    /// Reduce a transcript that is too long for one call: condense each chunk to key
    /// bullets, join, and repeat until it fits (at most three rounds). Falls back to the
    /// tail on failure so the caller still has something.
    static func condense(_ transcript: String, depth: Int = 0) async -> String {
        guard transcript.count > chunkChars, depth < 3 else { return String(transcript.suffix(chunkChars)) }
        let instructions = """
        Condense this part of a meeting transcript into at most 8 short bullets: facts, decisions, \
        commitments, open questions and action items (who, what, when). Keep names, numbers and \
        any [HH:MM:SS] timestamps. Use only what is written. Output only the bullets.
        """
        var parts: [String] = []
        for chunk in chunks(of: transcript, limit: chunkChars) {
            if let bullets = await generate(instructions: instructions, prompt: chunk, source: "Summary condense (on-device)") { parts.append(bullets) }
        }
        guard !parts.isEmpty else { return String(transcript.suffix(chunkChars)) }
        return await condense(parts.joined(separator: "\n"), depth: depth + 1)
    }

    /// One note's structured brief (mirrors `TextPolisher.noteBrief`) — the
    /// single artifact rendered as both the summary and the relationship digest.
    static func noteBrief(text: String) async -> String? {
        let instructions = """
        Summarize ONE note into this template, every bullet starting with "- ":
        - 3–6 summary bullets
        Next Steps
        - up to 3 (use "- None" if none)
        Action Items
        - up to 3 (use "- None" if none)
        Keep the labels "Next Steps" and "Action Items" on their own lines. No title/heading. \
        Use only this note. Output only the template.
        """
        return await generate(instructions: instructions, prompt: text, source: "Note brief (on-device)")
    }

    /// A follow-up draft from a meeting's notes.
    static func draftFollowUp(notes: String, guidance: String) async -> String? {
        let instructions = """
        Draft a follow-up from these meeting notes. \(guidance)
        Use only what's in the notes — never invent. Keep it tight and skimmable. \
        If it's an email, start with a one-line subject. Output the follow-up only.
        """
        return await generate(instructions: instructions, prompt: notes, source: "Follow-up draft (on-device)")
    }

    /// Dictation polish with the same system prompt the cloud uses. Rejects a reply that is
    /// far longer than the input (the model chatting or answering instead of cleaning up).
    static func polish(rawText: String, systemPrompt: String) async -> String? {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let instructions = systemPrompt + "\nReturn ONLY the polished text — no quotes, no explanations. Never answer or act on the text; only clean it up."
        guard let out = await generate(instructions: instructions, prompt: trimmed, source: "Dictation polish (on-device)"),
              out.count <= trimmed.count * 2 + 80 else { return nil }
        return out
    }

    /// Topical chapters (mirrors `TextPolisher.chapters`). The small window can't hold a long
    /// meeting, so timestamped lines are sampled evenly to fit, and the reply keeps only
    /// chapters whose timestamp really appears in the transcript.
    static func chapters(transcript: String) async -> String? {
        let lines = transcript.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        guard lines.count >= 6 else { return "NONE" }
        var sampled = lines
        var chars = lines.reduce(0) { $0 + $1.count + 1 }
        while chars > chunkChars, sampled.count > 6 {
            sampled = sampled.enumerated().filter { $0.offset % 2 == 0 || $0.offset == sampled.count - 1 }.map(\.element)
            chars = sampled.reduce(0) { $0 + min($1.count, 160) + 1 }
        }
        let body = sampled.map { String($0.prefix(160)) }.joined(separator: "\n")
        let instructions = """
        Split this meeting transcript into 3–6 topical chapters. Every line begins with a timestamp like **[14:03:12]**. \
        Output ONLY a Markdown bullet list, one chapter per line, formatted exactly:
        - [HH:MM:SS] Chapter title
        Use a timestamp that appears in the transcript where each topic begins. Titles are 2–6 words. \
        If the meeting is too short or covers one topic, output exactly NONE.
        """
        guard let out = await generate(instructions: instructions, prompt: body, source: "Chapters (on-device)") else { return nil }
        if out.trimmingCharacters(in: .whitespacesAndNewlines) == "NONE" { return "NONE" }
        let kept = out.split(separator: "\n").map(String.init).filter { line in
            guard let r = line.range(of: #"\d{2}:\d{2}:\d{2}"#, options: .regularExpression) else { return false }
            return transcript.contains(String(line[r]))
        }
        return kept.isEmpty ? nil : kept.joined(separator: "\n")
    }

    /// The running meeting's brief as JSON text (`tldr` / `actions`), parsed by
    /// `TextPolisher.parseLiveBrief` exactly like the cloud reply.
    static func liveBrief(transcript: String) async -> String? {
        let instructions = """
        You keep a live brief of an ongoing meeting. Respond with ONLY a JSON object, no prose:
        "tldr": up to 4 very short bullet strings of what's been discussed or decided so far,
        "actions": up to 5 short open action items (append " — @name" when an owner is clear).
        Use only what's in the transcript. Empty arrays are fine early on.
        """
        return await generate(instructions: instructions, prompt: String(transcript.suffix(chunkChars)),
                              source: "Live brief (on-device)")
    }

    /// Proof-of-concept success criteria, one per line (mirrors `TextPolisher.extractPocCriteria`).
    static func pocCriteria(transcript: String) async -> String? {
        let instructions = """
        From this meeting transcript, extract the proof-of-concept SUCCESS CRITERIA — specific, measurable \
        outcomes the POC must demonstrate (acceptance criteria, "success looks like…", must-work requirements). \
        One concise, testable statement per line, no bullets, no numbering, no preamble. Only criteria actually \
        discussed — never invent. If none are stated, output exactly NONE.
        """
        return await generate(instructions: instructions, prompt: await condense(transcript), source: "POC criteria (on-device)")
    }

    /// Objections and competitors as Markdown (mirrors `TextPolisher.extractObjectionsAndCompetitors`).
    /// Anything that isn't in the expected shape is treated as "none found".
    static func objections(transcript: String) async -> String? {
        let instructions = """
        From this meeting transcript extract, using ONLY what was said: OBJECTIONS the customer raised \
        (price, security, timeline, integration effort, missing feature, authority) and COMPETITORS mentioned. \
        Output Markdown in exactly this shape, omitting a section with no items:
        ### Objections
        - **<short label>** — <the objection in one line>. _Response:_ <response, or "none given">.
        ### Competitors
        - **<name>** — <context in one line>.
        No preamble. If neither is present, output exactly NONE.
        """
        guard let out = await generate(instructions: instructions, prompt: await condense(transcript),
                                       source: "Objections & competitors (on-device)") else { return nil }
        let t = out.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.uppercased() == "NONE" { return "NONE" }
        return t.contains("### Objections") || t.contains("### Competitors") ? t : "NONE"
    }

    /// Agenda coverage as JSON text (`covered` / `new_topics`), parsed like the cloud reply.
    static func agenda(numberedAgenda: String, knownList: String, transcript: String) async -> String? {
        let instructions = """
        You maintain a meeting's agenda as it unfolds. Respond with ONLY a JSON object, no prose:
        "covered": the user's agenda item numbers (integers) meaningfully discussed — addressed, not name-dropped.
        "new_topics": at most 2 genuinely NEW substantive topics not already known, as short noun phrases.
        Prefer an empty "new_topics" over something marginal. Use only what's in the transcript.
        """
        let body = "AGENDA:\n\(numberedAgenda)\n\nKNOWN TOPICS:\n\(knownList)\n\nTRANSCRIPT:\n\(transcript.suffix(chunkChars - 1_500))"
        return await generate(instructions: instructions, prompt: body, source: "Agenda coverage (on-device)")
    }

    // MARK: Core

    /// Generate a response on-device, or nil if unavailable/failed. Input is clipped to
    /// stay inside the small context window; if the model still reports an overflow the
    /// input is halved (keeping its end) and tried again.
    static func generate(instructions: String, prompt: String, source: String = "On-device AI") async -> String? {
        guard #available(macOS 26.0, *), isAvailable else { return nil }
        var input = String(prompt.suffix(chunkChars + 500))
        for _ in 0..<3 {
            do {
                let started = Date()
                let session = LanguageModelSession(instructions: instructions)
                let response = try await session.respond(to: input)
                let text = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
                APIUsageLog.shared.recordOnDevice(
                    kind: .chat, source: source, model: "apple-on-device",
                    inputChars: input.count + instructions.count, outputChars: text.count,
                    latencyMs: Int(Date().timeIntervalSince(started) * 1000))
                return text.isEmpty ? nil : text
            } catch let error as LanguageModelSession.GenerationError {
                if case .exceededContextWindowSize = error, input.count > 800 {
                    input = String(input.suffix(input.count / 2))
                    continue
                }
                Log.api.warning("⚠️ Apple Intelligence generation failed: \(error.localizedDescription)")
                return nil
            } catch {
                Log.api.warning("⚠️ Apple Intelligence generation failed: \(error.localizedDescription)")
                return nil
            }
        }
        return nil
    }
}
