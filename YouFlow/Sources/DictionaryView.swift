import SwiftUI

/// Teach it words it keeps getting wrong.
struct DictionaryView: View {
    @EnvironmentObject private var app: AppState
    @State private var query = ""
    @State private var editing: DictionaryEntry?
    @State private var adding: Draft?
    /// nil: everything. Otherwise one kind (words, corrections, shortcuts).
    @State private var kind: DictionaryEntry.Kind?

    /// A new entry's starting point: its kind, and an example's text.
    struct Draft: Identifiable {
        let id = UUID()
        var kind: DictionaryEntry.Kind
        var match = ""
        var replacement = ""
    }

    private var results: [DictionaryEntry] {
        var entries = app.dictionary.entries
        if let kind { entries = entries.filter { $0.kind == kind } }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return entries }
        return entries.filter {
            $0.match.localizedCaseInsensitiveContains(trimmed)
                || $0.replacement.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        VStack(spacing: Tok.S.s12) {
            HStack(spacing: Tok.S.s12) {
                SearchField(placeholder: "Search dictionary", text: $query)
                TokTextButton(title: "+ Add", sound: .add, bordered: true) { adding = Draft(kind: kind ?? .term) }
                    .padding(.horizontal, Tok.S.s8)
                    .frame(height: Tok.L.searchHeight)
                    .background(Tok.C.surface, in: RoundedRectangle(cornerRadius: Tok.R.control, style: .continuous))
                    .emboss(Tok.R.control)
            }

            Picker("", selection: $kind) {
                Text("All").tag(DictionaryEntry.Kind?.none)
                Text("Words").tag(DictionaryEntry.Kind?.some(.term))
                Text("Corrections").tag(DictionaryEntry.Kind?.some(.fix))
                Text("Shortcuts").tag(DictionaryEntry.Kind?.some(.shortcut))
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: kind) { _, _ in SoundKit.play(.tabSwitch) }

            if !app.suggestions.suggestions.isEmpty, kind != .shortcut {
                SuggestionsCard()
            }

            if kind == .shortcut, results.isEmpty, query.isEmpty {
                ShortcutExamples { adding = $0 }
            } else if results.isEmpty {
                EmptyState(
                    icon: "character.book.closed",
                    title: app.dictionary.entries.isEmpty ? "Nothing taught yet" : "Nothing matches",
                    detail: app.dictionary.entries.isEmpty
                        ? "Add a name, a product, or a phrase it keeps mishearing."
                        : "No entry contains \u{201C}\(query)\u{201D}."
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.element.id) { index, entry in
                            DictionaryRow(
                                entry: entry,
                                accent: Tok.Brand.cycled(index),
                                isLast: index == results.count - 1,
                                edit: { editing = entry }
                            )
                        }
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Tok.C.surface, in: RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                        .strokeBorder(Tok.C.hairline, lineWidth: Tok.W.hairline)
                }
            }

            Spacer(minLength: 0)

            Footer(
                count: app.dictionary.entries.count,
                noun: ("entry", "entries"),
                action: ("Reveal dictionary.txt", .copy, { Store.reveal(app.dictionary.fileURL) })
            )
        }
        .animation(Tok.M.listRow, value: results.count)
        .sheet(item: $adding) { draft in
            EntryEditor(draft: draft) { app.dictionary.add($0) }
        }
        .sheet(item: $editing) { entry in
            EntryEditor(entry: entry) { app.dictionary.update($0) }
        }
    }
}

// MARK: - Row

private struct DictionaryRow: View {
    @EnvironmentObject private var app: AppState
    let entry: DictionaryEntry
    let accent: Color
    let isLast: Bool
    let edit: () -> Void

    @State private var hovering = false

    var body: some View {
        HStack(spacing: Tok.S.s12) {
            Circle()
                .fill(entry.isEnabled ? accent : Tok.C.textTertiary.opacity(0.4))
                .frame(width: 7, height: 7)

            Text(entry.kind.label)
                .tokType(Tok.T.micro)
                .foregroundStyle(Tok.C.textSecondary)
                .frame(width: 58, alignment: .leading)

            HStack(spacing: Tok.S.s8) {
                Text(entry.match)
                    .tokType(Tok.T.term)
                    .foregroundStyle(entry.kind == .term ? Tok.C.textPrimary : Tok.C.textSecondary)

                if entry.kind != .term {
                    Image(systemName: entry.kind == .shortcut ? "text.insert" : "arrow.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Tok.C.textTertiary)
                    // A multi-line shortcut shows on one line, breaks as ↵.
                    Text(entry.replacement.replacingOccurrences(of: "\n", with: " \u{21B5} "))
                        .tokType(Tok.T.term)
                        .foregroundStyle(Tok.C.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .opacity(entry.isEnabled ? 1 : 0.5)

            Spacer(minLength: Tok.S.s12)

            if hovering {
                HStack(spacing: Tok.S.s16) {
                    TokTextButton(title: "Edit", tint: Tok.C.textSecondary, sound: .tabSwitch, action: edit)
                    TokTextButton(
                        title: entry.isEnabled ? "Off" : "On",
                        tint: Tok.C.textSecondary,
                        sound: .tabSwitch
                    ) {
                        app.dictionary.toggle(entry)
                    }
                    TokTextButton(title: "Delete", tint: Tok.C.danger, sound: .delete) {
                        withAnimation(Tok.M.listRow) { app.dictionary.delete(entry) }
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, Tok.S.s12)
        .frame(minHeight: Tok.L.rowMinHeight)
        .background(hovering ? Tok.C.surfaceRaised : .clear)
        .overlay(alignment: .bottom) {
            if !isLast {
                Rectangle()
                    .fill(Tok.C.hairline)
                    .frame(height: Tok.W.hairline)
                    .padding(.horizontal, Tok.S.s12)
            }
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .onTapGesture(count: 2, perform: edit)
        .animation(Tok.M.hover, value: hovering)
    }
}

// MARK: - Suggestions

/// Fixes proposed from the user's own corrections ("Learn from my
/// corrections"). Nothing joins the dictionary until Add is pressed.
private struct SuggestionsCard: View {
    @EnvironmentObject private var app: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Suggested from your corrections")
                .tokType(Tok.T.micro)
                .foregroundStyle(Tok.C.textSecondary)
                .padding(.horizontal, Tok.S.s12)
                .padding(.top, Tok.S.s8)
                .padding(.bottom, Tok.S.s4)

            // Up to three rows as they are; beyond that they scroll, so the
            // dictionary below stays in view.
            if app.suggestions.suggestions.count <= 3 {
                rows
            } else {
                ScrollView { rows }
                    .frame(height: Tok.L.rowMinHeight * 3.5)
            }
        }
        .background(Tok.C.surface, in: RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .strokeBorder(Tok.C.corrected.opacity(0.5), lineWidth: Tok.W.hairline)
        }
    }

    private var rows: some View {
        LazyVStack(spacing: 0) {
            ForEach(app.suggestions.suggestions) { suggestion in
                SuggestionRow(suggestion: suggestion)
            }
        }
    }
}

private struct SuggestionRow: View {
    @EnvironmentObject private var app: AppState
    let suggestion: CorrectionSuggestion

    /// The same check the editor shows before saving an entry.
    private var risk: DictionaryEntry.Risk? {
        DictionaryEntry.risk(kind: .fix, match: suggestion.heard, replacement: suggestion.written)
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Tok.S.s12) {
            VStack(alignment: .leading, spacing: Tok.S.s2) {
                HStack(spacing: Tok.S.s8) {
                    Text(suggestion.heard)
                        .tokType(Tok.T.term)
                        .foregroundStyle(Tok.C.textSecondary)
                    Image(systemName: "arrow.right")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Tok.C.textTertiary)
                    Text(suggestion.written)
                        .tokType(Tok.T.term)
                        .foregroundStyle(Tok.C.textPrimary)
                    if suggestion.count > 1 {
                        Text("\(suggestion.count)\u{00D7}")
                            .tokType(Tok.T.count)
                            .foregroundStyle(Tok.C.corrected)
                    }
                }
                if let risk {
                    Text(risk.message)
                        .tokType(Tok.T.caption)
                        .foregroundStyle(Tok.C.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: Tok.S.s12)

            HStack(spacing: Tok.S.s16) {
                TokTextButton(title: "Add", sound: .add) {
                    withAnimation(Tok.M.listRow) { app.acceptSuggestion(suggestion) }
                }
                TokTextButton(title: "Dismiss", tint: Tok.C.textSecondary, sound: .delete) {
                    withAnimation(Tok.M.listRow) { app.dismissSuggestion(suggestion) }
                }
            }
        }
        .padding(.horizontal, Tok.S.s12)
        .padding(.vertical, Tok.S.s6)
        .frame(minHeight: Tok.L.rowMinHeight)
    }
}

// =============================================================================
// MARK: - Editor
// =============================================================================

/// Add or edit one entry, with the risk check live under the fields.
private struct EntryEditor: View {
    let entry: DictionaryEntry?
    let commit: (DictionaryEntry) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var kind: DictionaryEntry.Kind
    @State private var match: String
    @State private var replacement: String

    init(entry: DictionaryEntry?, commit: @escaping (DictionaryEntry) -> Void) {
        self.entry = entry
        self.commit = commit
        _kind = State(initialValue: entry?.kind ?? .term)
        _match = State(initialValue: entry?.match ?? "")
        _replacement = State(initialValue: entry.map { $0.kind != .term ? $0.replacement : "" } ?? "")
    }

    /// A new entry, starting from the Dictionary filter's kind or an example.
    init(draft: DictionaryView.Draft, commit: @escaping (DictionaryEntry) -> Void) {
        self.entry = nil
        self.commit = commit
        _kind = State(initialValue: draft.kind)
        _match = State(initialValue: draft.match)
        _replacement = State(initialValue: draft.replacement)
    }

    private var risk: DictionaryEntry.Risk? {
        DictionaryEntry.risk(kind: kind, match: match, replacement: replacement)
    }

    private var canSave: Bool {
        let source = match.trimmingCharacters(in: .whitespaces)
        guard !source.isEmpty else { return false }
        if kind != .term { return !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return true
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s16) {
            Text(entry == nil ? (kind == .shortcut ? "New shortcut" : "New entry")
                              : (kind == .shortcut ? "Edit shortcut" : "Edit entry"))
                .tokType(Tok.T.tab)
                .foregroundStyle(Tok.C.textPrimary)

            Picker("", selection: $kind) {
                ForEach(DictionaryEntry.Kind.allCases, id: \.self) { kind in
                    Text(kind.name).tag(kind)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: kind) { _, _ in SoundKit.play(.tabSwitch) }

            VStack(alignment: .leading, spacing: Tok.S.s8) {
                Field(
                    label: kind == .term ? "Word or phrase" : kind == .fix ? "When you hear" : "When you say",
                    placeholder: kind == .term ? "Anthropic" : kind == .fix ? "cloud code" : "my email",
                    text: $match
                )
                if kind == .fix {
                    Field(label: "Write", placeholder: "Claude Code", text: $replacement)
                }
                if kind == .shortcut {
                    Field(label: "Type", placeholder: "me@example.com", text: $replacement, lines: 4)
                }
            }

            Text(kind == .term
                 ? "Fed to the speech engine as a hint, and its spelling is enforced afterwards."
                 : kind == .fix
                 ? "Matched whole-word and case-insensitively. Spaces, hyphens or nothing at all between the words all count."
                 : "Say the phrase anywhere in a dictation and UFlow types this instead — an email address, a signature, an address over several lines. Pick a phrase you wouldn't say by accident.")
                .tokType(Tok.T.caption)
                .foregroundStyle(Tok.C.textTertiary)
                .fixedSize(horizontal: false, vertical: true)

            if let risk {
                HStack(alignment: .top, spacing: Tok.S.s8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Tok.C.warning)
                    Text(risk.message)
                        .tokType(Tok.T.caption)
                        .foregroundStyle(Tok.C.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(Tok.S.s8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    Tok.C.warning.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: Tok.R.chip, style: .continuous)
                )
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(entry == nil ? "Add" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSave)
            }
        }
        .padding(Tok.S.s20)
        .frame(width: 420)
        .background(Tok.C.appBg)
    }

    private func save() {
        let source = match.trimmingCharacters(in: .whitespaces)
        let target = kind == .fix ? replacement.trimmingCharacters(in: .whitespaces)
            : kind == .shortcut ? replacement.trimmingCharacters(in: .whitespacesAndNewlines) : source
        SoundKit.play(.add)
        commit(
            DictionaryEntry(
                id: entry?.id ?? UUID(),
                kind: kind,
                match: source,
                replacement: target,
                isEnabled: entry?.isEnabled ?? true
            )
        )
        dismiss()
    }
}

private struct Field: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    /// More than one: a multi-line field (Return starts a new line).
    var lines: Int = 1

    var body: some View {
        VStack(alignment: .leading, spacing: Tok.S.s4) {
            Text(label)
                .tokType(Tok.T.micro)
                .foregroundStyle(Tok.C.textSecondary)
            TextField(placeholder, text: $text, axis: lines > 1 ? .vertical : .horizontal)
                .lineLimit(lines > 1 ? 2...lines : 1...1)
                .textFieldStyle(.plain)
                .tokType(Tok.T.body)
                .foregroundStyle(Tok.C.textPrimary)
                .padding(.horizontal, Tok.S.s8)
                .padding(.vertical, lines > 1 ? Tok.S.s8 : 0)
                .frame(minHeight: Tok.L.searchHeight)
                .background(Tok.C.field, in: RoundedRectangle(cornerRadius: Tok.R.panel, style: .continuous))
                .emboss(Tok.R.panel, inset: true)
        }
    }
}

// MARK: - Shortcut examples

/// Shown under the Shortcuts filter before there are any: what a shortcut
/// is, by example. Clicking one opens the editor with it filled in.
private struct ShortcutExamples: View {
    let start: (DictionaryView.Draft) -> Void

    private let examples: [(said: String, typed: String)] = [
        ("my email", "you@example.com"),
        ("my address", "House 12, Road 5\nDhanmondi, Dhaka 1209"),
        ("my signature", "Best regards,\nYour Name"),
        ("meeting link", "https://meet.google.com/abc-defg-hij"),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Tok.S.s4) {
                Text("Say a phrase, get saved text")
                    .tokType(Tok.T.tab)
                    .foregroundStyle(Tok.C.textPrimary)
                Text("Say \u{201C}my email\u{201D} anywhere in a dictation and UFlow types the address instead. Click an example to start from it.")
                    .tokType(Tok.T.caption)
                    .foregroundStyle(Tok.C.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(Tok.S.s12)

            ForEach(Array(examples.enumerated()), id: \.offset) { index, example in
                ExampleRow(said: example.said, typed: example.typed, isLast: index == examples.count - 1) {
                    start(DictionaryView.Draft(kind: .shortcut, match: example.said, replacement: example.typed))
                }
            }
        }
        .background(Tok.C.surface, in: RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: Tok.R.card, style: .continuous)
                .strokeBorder(Tok.C.hairline, lineWidth: Tok.W.hairline)
        }
    }
}

private struct ExampleRow: View {
    let said: String
    let typed: String
    let isLast: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: { SoundKit.play(.add); action() }) {
            HStack(spacing: Tok.S.s8) {
                Text("\u{201C}\(said)\u{201D}")
                    .tokType(Tok.T.term)
                    .foregroundStyle(Tok.C.textSecondary)
                Image(systemName: "text.insert")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Tok.C.textTertiary)
                Text(typed.replacingOccurrences(of: "\n", with: " \u{21B5} "))
                    .tokType(Tok.T.term)
                    .foregroundStyle(Tok.C.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: Tok.S.s12)
                if hovering {
                    Text("Use")
                        .tokType(Tok.T.micro)
                        .foregroundStyle(Tok.C.accent)
                }
            }
            .padding(.horizontal, Tok.S.s12)
            .frame(minHeight: Tok.L.rowMinHeight)
            .background(hovering ? Tok.C.surfaceRaised : .clear)
            .overlay(alignment: .top) {
                Rectangle().fill(Tok.C.hairline).frame(height: Tok.W.hairline).padding(.horizontal, Tok.S.s12)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
    }
}
