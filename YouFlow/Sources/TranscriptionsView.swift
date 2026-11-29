import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Past transcriptions: searchable, copyable, and honest about what the
/// dictionary changed.
struct TranscriptionsView: View {
    /// What the control beside the search field offers.
    enum Filter: String, CaseIterable, Identifiable {
        case newest, oldest, corrected
        var id: String { rawValue }
        var label: String {
            switch self {
            case .newest: "Newest first"
            case .oldest: "Oldest first"
            case .corrected: "Only corrected"
            }
        }
    }

    @EnvironmentObject private var app: AppState
    @State private var query = ""
    @State private var filter: Filter = .newest

    private var results: [TranscriptRecord] {
        var records = app.transcripts.dictations

        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty {
            records = records.filter {
                $0.text.localizedCaseInsensitiveContains(trimmed)
                    || $0.engine.localizedCaseInsensitiveContains(trimmed)
                    || ($0.fileName?.localizedCaseInsensitiveContains(trimmed) ?? false)
            }
        }

        switch filter {
        case .newest: break                                    // already newest-first
        case .oldest: records.reverse()
        case .corrected: records = records.filter { !$0.corrections.isEmpty }
        }
        return records
    }

    private var emptyDetail: String {
        if app.transcripts.dictations.isEmpty {
            return "Press RECORD, or use \(app.hotkeyDescription) from any app. Voice notes have their own tab."
        }
        if filter == .corrected {
            return "No transcription here has been changed by the dictionary yet."
        }
        return "No transcription contains \u{201C}\(query)\u{201D}."
    }

    var body: some View {
        VStack(spacing: Tok.S.s12) {
            HStack(spacing: Tok.S.s12) {
                SearchField(placeholder: "Search transcriptions", text: $query)
                FilterButton(selection: $filter)
            }

            if results.isEmpty {
                EmptyState(
                    icon: "waveform",
                    title: app.transcripts.dictations.isEmpty ? "No recordings yet" : "Nothing matches",
                    detail: emptyDetail
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: Tok.S.s8) {
                        ForEach(results, id: \.id) { record in
                            TranscriptRow(record: record, accent: Tok.Brand.vermilion)
                                .transition(.opacity)
                        }
                    }
                    .padding(.bottom, Tok.S.s8)
                }
                .scrollContentBackground(.hidden)
            }

            Spacer(minLength: 0)

            Footer(
                count: app.transcripts.dictations.count,
                noun: ("recording", "recordings"),
                action: app.transcripts.dictations.isEmpty ? nil : ("Delete all", .delete, {
                    withAnimation(Tok.M.listRow) { app.transcripts.deleteAll { $0.fileName == nil } }
                })
            )
        }
        .animation(Tok.M.listRow, value: results.count)
    }
}

// MARK: - Row

private struct TranscriptRow: View {
    let record: TranscriptRecord
    let accent: Color

    @State private var hovering = false
    @State private var justCopied = false
    @State private var copyHovering = false

    var body: some View {
        HStack(alignment: .top, spacing: Tok.S.s12) {
            ZStack {
                Circle().fill(accent.opacity(0.16))
                Circle().strokeBorder(accent.opacity(0.45), lineWidth: Tok.W.hairline)
                Image(systemName: record.fileName == nil ? "mic.fill" : "waveform")
                    .font(.system(size: 13))
                    .foregroundStyle(accent)
            }
            .frame(width: 32, height: 32)

            VStack(alignment: .leading, spacing: Tok.S.s6) {
                HStack(alignment: .firstTextBaseline, spacing: Tok.S.s8) {
                    Text(record.engine)
                        .tokType(Tok.T.meta)
                        .foregroundStyle(Tok.C.engineTag)
                    Text(record.durationLabel)
                        .tokType(Tok.T.caption)
                        .foregroundStyle(Tok.C.textSecondary)
                        .monospacedDigit()
                    if let name = record.fileName {
                        Text(name)
                            .tokType(Tok.T.caption)
                            .foregroundStyle(Tok.C.textTertiary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer(minLength: Tok.S.s12)

                    Text(record.timeLabel)
                        .tokType(Tok.T.caption)
                        .foregroundStyle(Tok.C.textSecondary)
                        .monospacedDigit()

                    Button {
                        SoundKit.play(.copy)
                        copy()
                    } label: {
                        Image(systemName: justCopied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(copyHovering ? Tok.C.danger : Tok.C.textSecondary)
                            .frame(width: 20, height: 20)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .help("Copy")
                    .onHover { copyHovering = $0 }
                    .animation(Tok.M.hover, value: copyHovering)

                    RowMenu(record: record)
                        .opacity(hovering ? 1 : 0.35)
                }

                if !record.displayText.isEmpty {
                    Text(record.displayText)
                        .tokType(Tok.T.body)
                        .foregroundStyle(Tok.C.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }

                if !record.corrections.isEmpty {
                    CorrectionStrip(corrections: record.corrections)
                }
            }
        }
        .padding(Tok.S.s12)
        .background(
            hovering ? Tok.C.surfaceRaised : Tok.C.surface,
            in: RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
        )
        .overlay {
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .strokeBorder(Tok.C.hairline, lineWidth: Tok.W.hairline)
        }
        .tokShadow(Tok.Sh.card)
        .onHover { hovering = $0 }
        .animation(Tok.M.hover, value: hovering)
    }

    private func copy() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(record.displayText, forType: .string)
        justCopied = true
        Task {
            try? await Task.sleep(for: .seconds(1.4))
            justCopied = false
        }
    }
}

/// What the dictionary changed on this transcript, and how often.
private struct CorrectionStrip: View {
    let corrections: [AppliedCorrection]

    var body: some View {
        HStack(alignment: .center, spacing: Tok.S.s8) {
            Text("Corrected")
                .tokType(Tok.T.meta)
                .foregroundStyle(Tok.C.corrected)

            ForEach(corrections) { correction in
                HStack(spacing: Tok.S.s6) {
                    Text(correction.heard)
                        .foregroundStyle(Tok.C.textSecondary)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(Tok.C.textTertiary)
                    Text(correction.written)
                        .foregroundStyle(Tok.C.textPrimary)
                    if correction.count > 1 {
                        Text("\u{00D7}\(correction.count)")
                            .foregroundStyle(Tok.C.textTertiary)
                    }
                }
                .tokType(Tok.T.caption)
                .padding(.horizontal, Tok.S.s8)
                .padding(.vertical, Tok.S.s4)
                .background(
                    Tok.C.corrected.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: Tok.R.chip, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: Tok.R.chip, style: .continuous)
                        .strokeBorder(Tok.C.corrected.opacity(0.35), lineWidth: Tok.W.hairline)
                }
            }
        }
    }
}

private struct RowMenu: View {
    @EnvironmentObject private var app: AppState
    let record: TranscriptRecord
    @State private var correcting = false

    var body: some View {
        Menu {
            Button("Copy text") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(record.displayText, forType: .string)
                SoundKit.play(.copy)
            }
            Button(record.correctedText == nil ? "Correct text\u{2026}" : "Edit correction\u{2026}") { correcting = true }
            Divider()
            Button("Delete", role: .destructive) {
                SoundKit.play(.delete)
                withAnimation(Tok.M.listRow) { app.transcripts.delete(record) }
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .rotationEffect(.degrees(90))
                .foregroundStyle(Tok.C.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(.rect)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: 20)
        .sheet(isPresented: $correcting) {
            CorrectionSheet(record: record) { app.transcripts.setCorrection($0, for: record.id) }
        }
    }
}

/// "Correct text…": what the dictation should have said. Kept with the
/// entry (and its recording, when recordings are kept) as the right answer
/// for measuring UFlow on your own speech.
private struct CorrectionSheet: View {
    let record: TranscriptRecord
    let save: (String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(record: TranscriptRecord, save: @escaping (String?) -> Void) {
        self.record = record
        self.save = save
        _text = State(initialValue: record.displayText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s12) {
            Text("Correct text")
                .tokType(Tok.T.tab)
                .foregroundStyle(Tok.C.textPrimary)
            Text(record.audioFile == nil
                 ? "Write what you actually said. It replaces the text shown and copied here."
                 : "Write exactly what you said. Together with this dictation's recording it becomes a test case, so every UFlow change is measured on your own speech. Stays on your Mac.")
                .tokType(Tok.T.caption)
                .foregroundStyle(Tok.C.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            TextEditor(text: $text)
                .font(.system(size: 14))
                .scrollContentBackground(.hidden)
                .padding(Tok.S.s8)
                .frame(minHeight: 120)
                .background(Tok.C.field, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
            HStack {
                if record.correctedText != nil {
                    Button("Remove correction") { save(nil); dismiss() }
                }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save(text); SoundKit.play(.add); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Tok.S.s20)
        .frame(width: 480)
        .background(Tok.C.appBg)
    }
}

// =============================================================================
// MARK: - Shared list furniture
// =============================================================================

/// The count-and-action bar under both lists.
struct Footer: View {
    let count: Int
    /// Singular and plural given explicitly — "entry" does not pluralise by
    /// bolting an s on the end.
    let noun: (one: String, many: String)
    let action: (title: String, sound: Tok.Sfx, run: () -> Void)?

    var body: some View {
        HStack {
            Text("\(count) \(count == 1 ? noun.one : noun.many)")
                .tokType(Tok.T.count)
                .foregroundStyle(Tok.C.textSecondary)
            Spacer()
            if let action {
                TokTextButton(title: action.title, tint: Tok.C.danger, sound: action.sound, action: action.run)
            }
        }
        .padding(.horizontal, Tok.S.s12)
        .frame(height: Tok.L.footerHeight)
        .background(Tok.C.surface, in: RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .strokeBorder(Tok.C.hairline, lineWidth: Tok.W.hairline)
        }
    }
}

struct EmptyState: View {
    let icon: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: Tok.S.s8) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(Tok.C.textTertiary)
            Text(title)
                .tokType(Tok.T.meta)
                .foregroundStyle(Tok.C.textSecondary)
            Text(detail)
                .tokType(Tok.T.body)
                .foregroundStyle(Tok.C.textTertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(Tok.S.s32)
    }
}

/// Sort and filter, in the square control the reference puts beside search.
private struct FilterButton: View {
    @Binding var selection: TranscriptionsView.Filter
    @State private var hovering = false

    var body: some View {
        Menu {
            Picker("", selection: $selection) {
                ForEach(TranscriptionsView.Filter.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(selection == .newest ? Tok.C.textSecondary : Tok.C.accent)
                .frame(width: Tok.L.searchHeight, height: Tok.L.searchHeight)
                .background(
                    hovering ? Tok.C.surfaceRaised : Tok.C.surface,
                    in: RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous)
                )
                .emboss(Tok.R.control)
                .contentShape(.rect)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .frame(width: Tok.L.searchHeight)
        .onHover { hovering = $0 }
        .onChange(of: selection) { _, _ in SoundKit.play(.tabSwitch) }
        .help("Sort and filter")
    }
}

// MARK: - Voice notes

/// "Transcribing “voice-note.opus” · 1 of 2" while a file runs.
private struct FileJobStrip: View {
    let job: FileJob

    var body: some View {
        HStack(spacing: Tok.S.s8) {
            ProgressView().controlSize(.small)
            Text("Transcribing \u{201C}\(job.name)\u{201D}")
                .tokType(Tok.T.caption)
                .foregroundStyle(Tok.C.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: Tok.S.s8)
            if job.total > 1 {
                Text("\(job.index) of \(job.total)")
                    .tokType(Tok.T.caption)
                    .foregroundStyle(Tok.C.textSecondary)
                    .monospacedDigit()
            }
        }
        .padding(.horizontal, Tok.S.s12)
        .padding(.vertical, Tok.S.s8)
        .background(Tok.C.surface, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
        .emboss(Tok.R.panel)
    }
}

private struct FileErrorStrip: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Tok.S.s8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12))
                .foregroundStyle(Tok.C.warning)
            Text(message)
                .tokType(Tok.T.caption)
                .foregroundStyle(Tok.C.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: Tok.S.s8)
            Button(action: dismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Tok.C.textTertiary)
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
        .padding(Tok.S.s8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Tok.C.warning.opacity(0.10), in: RoundedRectangle(cornerRadius: Tok.R.chip, style: .continuous))
    }
}

/// Voice notes: drop a recording, get its text. Kept apart from dictations,
/// so the Transcriptions list and ⌃⌥V stay about what you said live.
struct VoiceNotesView: View {
    @EnvironmentObject private var app: AppState
    @State private var query = ""

    private var results: [TranscriptRecord] {
        let notes = app.transcripts.voiceNotes
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return notes }
        return notes.filter {
            $0.text.localizedCaseInsensitiveContains(trimmed)
                || ($0.fileName?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    var body: some View {
        VStack(spacing: Tok.S.s12) {
            VoiceNoteDropZone()

            if let job = app.fileJob {
                FileJobStrip(job: job)
                    .transition(.opacity)
            } else if let error = app.fileError {
                FileErrorStrip(message: error) { app.fileError = nil }
                    .transition(.opacity)
            }

            if !app.transcripts.voiceNotes.isEmpty {
                SearchField(placeholder: "Search voice notes", text: $query)
                if results.isEmpty {
                    EmptyState(icon: "waveform", title: "Nothing matches",
                               detail: "No voice note contains \u{201C}\(query)\u{201D}.")
                } else {
                    ScrollView {
                        LazyVStack(spacing: Tok.S.s8) {
                            ForEach(results, id: \.id) { record in
                                TranscriptRow(record: record, accent: Tok.Brand.vermilion)
                                    .transition(.opacity)
                            }
                        }
                        .padding(.bottom, Tok.S.s8)
                    }
                    .scrollContentBackground(.hidden)
                }
            }

            Spacer(minLength: 0)

            Footer(
                count: app.transcripts.voiceNotes.count,
                noun: ("voice note", "voice notes"),
                action: app.transcripts.voiceNotes.isEmpty ? nil : ("Delete all", .delete, {
                    withAnimation(Tok.M.listRow) { app.transcripts.deleteAll { $0.fileName != nil } }
                })
            )
        }
        .animation(Tok.M.listRow, value: results.count)
        .animation(Tok.M.listRow, value: app.fileJob)
    }
}

/// The drop target, with the two things a drop needs: another way in
/// (Choose files…) and the language to hear it in.
private struct VoiceNoteDropZone: View {
    @EnvironmentObject private var app: AppState
    @State private var targeted = false

    var body: some View {
        VStack(spacing: Tok.S.s8) {
            Image(systemName: "waveform.badge.plus")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(targeted ? Tok.Brand.vermilion : Tok.C.textSecondary)
            Text(targeted ? "Release to transcribe" : "Drop voice notes here")
                .tokType(Tok.T.tab)
                .foregroundStyle(Tok.C.textPrimary)
            Text("WhatsApp and Telegram (.opus), Voice Memos (.m4a), .mp3, .wav · up to 15 minutes · never uploaded")
                .tokType(Tok.T.caption)
                .foregroundStyle(Tok.C.textSecondary)
                .multilineTextAlignment(.center)
            HStack(spacing: Tok.S.s12) {
                TokTextButton(title: "Choose files\u{2026}", sound: .tabSwitch, bordered: true) {
                    app.chooseAudioFiles()
                }
                .disabled(app.isTranscribingFile)
                Picker("Transcribe as", selection: Binding(
                    get: { app.dictationLanguage },
                    set: { app.dictationLanguage = $0 }
                )) {
                    ForEach(SpeechLanguage.allCases, id: \.self) { language in
                        Text(language.label).tag(language)
                    }
                }
                .pickerStyle(.menu)
                .fixedSize()
                .help("The language mode voice notes are heard in — the same one dictation uses")
            }
            .padding(.top, Tok.S.s4)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, Tok.S.s20)
        .padding(.horizontal, Tok.S.s16)
        .background(targeted ? Tok.C.surfaceRaised : Tok.C.surface,
                    in: RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .strokeBorder(targeted ? Tok.Brand.vermilion : Tok.C.textTertiary.opacity(0.5),
                              style: StrokeStyle(lineWidth: targeted ? 2 : 1.2, dash: [6, 5]))
        }
        .onDrop(of: [.fileURL], isTargeted: $targeted) { providers in
            MainWindowView.loadURLs(from: providers) { app.transcribeFiles($0) }
            return true
        }
        .animation(Tok.M.hover, value: targeted)
    }
}
