//
//  LogViewerView.swift
//  Available Software
//
//  The Logs pane under Activity: one log file from /Library/Logs/Patcher at a time,
//  with a picker for the others and a search that highlights or filters matches.
//  Shown unless ShowLogViewer is false.
//

import AppKit
import Combine
import SwiftUI

// MARK: - Model

@MainActor
final class LogViewerModel: ObservableObject {
    @Published private(set) var files: [LogFile] = []
    @Published private(set) var selected: LogFile?
    /// What the text view shows: the whole file, or only its matching lines.
    @Published private(set) var displayedText = ""
    /// Bumped whenever `displayedText` is replaced, so the text view reloads only then.
    @Published private(set) var textGeneration = 0
    /// True when the file itself changed (another file was picked), not just a refresh
    /// or a filter, so the text view jumps to the newest entries at the end.
    @Published private(set) var fileChanged = false
    @Published private(set) var matches: [NSRange] = []
    @Published private(set) var matchesGeneration = 0
    @Published var currentMatch: Int?
    @Published private(set) var loadError: String?
    @Published private(set) var isLoading = false

    private(set) var query = ""
    private(set) var matchingLinesOnly = false
    private var fullText = ""
    private var searchGeneration = 0

    // MARK: Files

    /// Lists the folder again, keeps the file on screen when it still exists, and picks
    /// the newest General log otherwise. Returns true when the selection changed.
    @discardableResult
    func refreshFiles() -> Bool {
        files = LogFile.list()
        if let current = selected, let same = files.first(where: { $0.url == current.url }) {
            selected = same
            return false
        }
        selected = LogFile.defaultSelection(in: files)
        return true
    }

    func select(_ url: URL) {
        guard url != selected?.url, let file = files.first(where: { $0.url == url }) else { return }
        selected = file
        Task { await load(isNewFile: true) }
    }

    /// Reads the selected file off the main thread and re-runs the search on it.
    func load(isNewFile: Bool) async {
        guard let file = selected else {
            fullText = ""
            loadError = nil
            publish(text: "", isNewFile: true)
            return
        }
        isLoading = true
        let url = file.url
        let result: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            Result { String(decoding: try Data(contentsOf: url), as: UTF8.self) }
        }.value
        // Another file was picked while this one loaded.
        guard selected?.url == url else { return }
        isLoading = false
        switch result {
        case .success(let text):
            fullText = text
            loadError = nil
        case .failure(let error):
            fullText = ""
            loadError = error.localizedDescription
        }
        await runSearch(isNewFile: isNewFile)
    }

    /// Reloads the file on screen when it grew or changed since it was read, and picks
    /// up files that appeared (a new day's log). Called every few seconds while visible.
    func checkForChanges() async {
        let before = selected
        let selectionChanged = refreshFiles()
        guard let now = selected else {
            if before != nil { await load(isNewFile: true) }
            return
        }
        if selectionChanged {
            await load(isNewFile: true)
        } else if now.size != before?.size || now.modified != before?.modified {
            await load(isNewFile: false)
        }
    }

    // MARK: Search

    func setQuery(_ newQuery: String) async {
        guard newQuery != query else { return }
        query = newQuery
        await runSearch(isNewFile: false)
    }

    func setMatchingLinesOnly(_ on: Bool) {
        guard on != matchingLinesOnly else { return }
        matchingLinesOnly = on
        Task { await runSearch(isNewFile: false) }
    }

    func nextMatch() {
        guard !matches.isEmpty else { return }
        currentMatch = ((currentMatch ?? -1) + 1) % matches.count
    }

    func previousMatch() {
        guard !matches.isEmpty else { return }
        currentMatch = ((currentMatch ?? matches.count) - 1 + matches.count) % matches.count
    }

    /// Filters and searches off the main thread; a newer search supersedes this one.
    private func runSearch(isNewFile: Bool) async {
        searchGeneration += 1
        let generation = searchGeneration
        let text = fullText, query = query, filter = matchingLinesOnly && !query.isEmpty
        let (shown, found) = await Task.detached(priority: .userInitiated) {
            let shown = filter ? LogSearch.matchingLines(of: query, in: text) : text
            return (shown, LogSearch.matches(of: query, in: shown))
        }.value
        // A newer query, filter or file arrived while this ran.
        guard generation == searchGeneration else { return }

        let previous = currentMatch.flatMap { matches.indices.contains($0) ? matches[$0] : nil }
        if shown != displayedText || isNewFile {
            publish(text: shown, isNewFile: isNewFile)
        }
        matches = found
        matchesGeneration += 1
        // Keep the same match across a refresh; otherwise start at the newest one,
        // nearest the end where the view opens.
        if let previous, let same = found.firstIndex(of: previous), !isNewFile {
            currentMatch = same
        } else {
            currentMatch = found.isEmpty ? nil : found.count - 1
        }
    }

    private func publish(text: String, isNewFile: Bool) {
        displayedText = text
        fileChanged = isNewFile
        textGeneration += 1
    }
}

// MARK: - Pane

struct LogViewerView: View {
    @StateObject private var model = LogViewerModel()
    @State private var searchText = ""
    @State private var matchingLinesOnly = false
    @AppStorage("LogViewerWrapsLines") private var wrapsLines = true
    @FocusState private var searchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            fileBar
            Divider()
            searchBar
            Divider()
            content
            Divider()
            statusBar
        }
        .task {
            model.refreshFiles()
            await model.load(isNewFile: true)
            // Follow the file while the pane is open: Patcher appends as it works.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled else { break }
                await model.checkForChanges()
            }
        }
        // Wait for a pause in typing before searching a multi-megabyte file.
        .task(id: searchText) {
            if !searchText.isEmpty {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            await model.setQuery(searchText)
        }
        .onChange(of: matchingLinesOnly) { _, on in model.setMatchingLinesOnly(on) }
    }

    // MARK: Bars

    private var fileBar: some View {
        HStack(spacing: 10) {
            // One submenu per log type, newest first, so the latest log of each type is
            // the first item of its submenu.
            Menu {
                ForEach(groupedFiles, id: \.title) { group in
                    Menu(group.title) {
                        ForEach(group.files) { file in
                            Toggle(isOn: Binding(
                                get: { model.selected?.url == file.url },
                                set: { if $0 { model.select(file.url) } }
                            )) {
                                Text(verbatim: itemTitle(file))
                            }
                        }
                    }
                }
            } label: {
                if let file = model.selected {
                    Text(verbatim: menuTitle(file))
                } else {
                    Text("Log File", comment: "Logs pane: label of the menu that picks which log file to show.")
                }
            }
            .fixedSize()
            .disabled(model.files.isEmpty)

            if model.isLoading {
                ProgressView().controlSize(.small)
            }

            Spacer()

            Toggle(isOn: $wrapsLines) {
                Label {
                    Text("Wrap Lines", comment: "Logs pane toggle: wrap long log lines to the window width.")
                } icon: {
                    Image(systemName: "text.word.spacing")
                }
            }
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .help(Text("Wrap long lines", comment: "Logs pane: tooltip of the Wrap Lines toggle."))

            Button {
                Task { await model.checkForChanges() }
            } label: {
                Label {
                    Text("Refresh", comment: "Logs pane button: read the log folder and the open file again.")
                } icon: {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .labelStyle(.iconOnly)
            .keyboardShortcut("r")
            .help(Text("Refresh", comment: "Logs pane: tooltip of the Refresh button."))

            Button {
                if let url = model.selected?.url {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                } else {
                    NSWorkspace.shared.open(LogFile.directory)
                }
            } label: {
                Label {
                    Text("Show in Finder", comment: "Logs pane button: reveal the open log file in Finder.")
                } icon: {
                    Image(systemName: "folder")
                }
            }
            .labelStyle(.iconOnly)
            .help(Text("Show in Finder", comment: "Logs pane: tooltip of the Show in Finder button."))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var searchBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.tertiary)
                TextField(String(localized: "Search this log", comment: "Logs pane: placeholder of the search field."),
                          text: $searchText)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .onSubmit {
                        if NSEvent.modifierFlags.contains(.shift) { model.previousMatch() } else { model.nextMatch() }
                    }
                    .onExitCommand { searchText = "" }
                if !searchText.isEmpty {
                    Text(matchCountText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .fixedSize()
                    Button { searchText = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.tertiary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color.secondary.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 7))

            ControlGroup {
                Button { model.previousMatch() } label: {
                    Label {
                        Text("Previous Match", comment: "Logs pane button: go to the previous search match.")
                    } icon: {
                        Image(systemName: "chevron.up")
                    }
                }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                Button { model.nextMatch() } label: {
                    Label {
                        Text("Next Match", comment: "Logs pane button: go to the next search match.")
                    } icon: {
                        Image(systemName: "chevron.down")
                    }
                }
                .keyboardShortcut("g")
            }
            .labelStyle(.iconOnly)
            .fixedSize()
            .disabled(model.matches.isEmpty)

            Toggle(isOn: $matchingLinesOnly) {
                Text("Matching Lines Only", comment: "Logs pane checkbox: show only the log lines that contain the search text.")
            }
            .toggleStyle(.checkbox)
            .fixedSize()

            // ⌘F puts the cursor in the search field.
            Button { searchFocused = true } label: { EmptyView() }
                .keyboardShortcut("f")
                .hidden()
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private var content: some View {
        if model.files.isEmpty && !model.isLoading {
            placeholder(symbol: "doc.text",
                        title: Text("No Logs", comment: "Logs pane: title shown when the log folder has no log files."),
                        message: Text("Patcher hasn't written any logs to /Library/Logs/Patcher yet.",
                                      comment: "Logs pane: message shown when the log folder has no log files."))
        } else if let error = model.loadError {
            placeholder(symbol: "exclamationmark.triangle",
                        title: Text("Couldn't Open the Log", comment: "Logs pane: title shown when the log file can't be read."),
                        message: Text(verbatim: error))
        } else if !searchText.isEmpty && matchingLinesOnly && model.matches.isEmpty && !model.isLoading
                    && model.query == searchText {
            placeholder(symbol: "magnifyingglass",
                        title: Text("No Matches", comment: "Logs pane: title shown when no log line contains the search text."),
                        message: Text("No lines in this log contain “\(searchText)”.",
                                      comment: "Logs pane: message when no log line matches. %@ = the search text."))
        } else {
            LogTextView(text: model.displayedText,
                        textGeneration: model.textGeneration,
                        scrollToEndOnLoad: model.fileChanged,
                        matches: model.matches,
                        matchesGeneration: model.matchesGeneration,
                        currentMatch: model.currentMatch,
                        wrapsLines: wrapsLines)
        }
    }

    private var statusBar: some View {
        HStack(spacing: 8) {
            if let file = model.selected {
                Text(verbatim: file.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(verbatim: "·")
                Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))
                if let modified = file.modified {
                    Text(verbatim: "·")
                    Text("Updated \(modified.formatted(date: .abbreviated, time: .shortened))",
                         comment: "Logs pane status bar: when the log file was last written. %@ = date and time.")
                }
            }
            Spacer()
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }

    private func placeholder(symbol: String, title: Text, message: Text) -> some View {
        VStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 36)).foregroundStyle(.tertiary)
            title.font(.headline)
            message
                .font(.subheadline).foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }

    // MARK: Labels

    private var matchCountText: String {
        guard model.query == searchText else { return "" }
        let count = model.matches.count
        if count == 0 {
            return String(localized: "No matches", comment: "Logs pane search field: the search text isn't in the log.")
        }
        let total = count >= LogSearch.matchLimit
            ? String(localized: "\(count.formatted())+", comment: "Logs pane: a match count that reached the limit, e.g. 10,000+. %@ = the limit.")
            : count.formatted()
        let position = (model.currentMatch ?? 0) + 1
        return String(localized: "\(position) of \(total)",
                      comment: "Logs pane search field: which match is selected. %lld = its position, %@ = how many matches there are.")
    }

    private struct FileGroup { let title: String; let files: [LogFile] }

    /// General first, then the other dated types, then undated files, each newest first.
    private var groupedFiles: [FileGroup] {
        var order: [String] = []
        var byKind: [String: [LogFile]] = [:]
        for file in model.files {
            let key = file.day == nil ? "" : (file.kind ?? "")
            if byKind[key] == nil { order.append(key) }
            byKind[key, default: []].append(file)
        }
        func rank(_ kind: String) -> Int { kind == "General" ? 0 : (kind.isEmpty ? 2 : 1) }
        order.sort { (rank($0), $0) < (rank($1), $1) }
        return order.map { FileGroup(title: groupTitle(kind: $0), files: byKind[$0] ?? []) }
    }

    private func groupTitle(kind: String) -> String {
        switch kind {
        case "General":
            return String(localized: "General", comment: "Logs pane file menu section: Patcher's main daily logs.")
        case "Updates":
            return String(localized: "Updates", comment: "Logs pane file menu section: the daily logs of installed updates.")
        case "":
            return String(localized: "Other", comment: "Logs pane file menu section: log files that aren't daily Patcher logs.")
        default:
            return kind
        }
    }

    /// A file's item in its type's submenu: just the day, since the submenu names the type.
    private func itemTitle(_ file: LogFile) -> String {
        guard let day = file.day else { return file.name }
        let date = day.formatted(date: .abbreviated, time: .omitted)
        if Calendar.current.isDateInToday(day) {
            return String(localized: "Today (\(date))",
                          comment: "Logs pane file submenu: today's log. %@ = the date.")
        }
        return date
    }

    /// The menu button's title: the type and day of the file on screen.
    private func menuTitle(_ file: LogFile) -> String {
        guard let day = file.day else { return file.name }
        let date = day.formatted(date: .abbreviated, time: .omitted)
        let kind = groupTitle(kind: file.kind ?? "")
        if Calendar.current.isDateInToday(day) {
            return String(localized: "\(kind) — Today (\(date))",
                          comment: "Logs pane file menu: today's log. First %@ = log type (General, Updates), second = the date.")
        }
        return String(localized: "\(kind) — \(date)",
                      comment: "Logs pane file menu: one day's log. First %@ = log type (General, Updates), second = the date.")
    }
}

// MARK: - Text view

/// A read-only NSTextView for multi-megabyte logs: TextKit 1 with non-contiguous
/// layout, which SwiftUI's Text and TextEditor can't match at this size.
private struct LogTextView: NSViewRepresentable {
    let text: String
    let textGeneration: Int
    let scrollToEndOnLoad: Bool
    let matches: [NSRange]
    let matchesGeneration: Int
    let currentMatch: Int?
    let wrapsLines: Bool

    private static let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
    private static let matchColor = NSColor.systemYellow.withAlphaComponent(0.35)
    private static let currentColor = NSColor.systemOrange.withAlphaComponent(0.75)

    final class Coordinator {
        var textGeneration = -1
        var matchesGeneration = -1
        var currentMatch: Int?
        var wrapsLines: Bool?
        var highlighted: [NSRange] = []
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let textView = NSTextView(usingTextLayoutManager: false)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = false
        textView.usesFontPanel = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.font = Self.font
        textView.textColor = .textColor
        textView.backgroundColor = .textBackgroundColor
        textView.textContainerInset = NSSize(width: 6, height: 8)
        textView.isVerticallyResizable = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.layoutManager?.allowsNonContiguousLayout = true

        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = .textBackgroundColor
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView,
              let storage = textView.textStorage else { return }
        let state = context.coordinator

        if state.wrapsLines != wrapsLines {
            state.wrapsLines = wrapsLines
            applyWrapping(wrapsLines, textView: textView, scrollView: scrollView)
        }

        var textReplaced = false
        if state.textGeneration != textGeneration {
            state.textGeneration = textGeneration
            textReplaced = true
            let clip = scrollView.contentView
            let wasAtEnd = clip.bounds.maxY >= textView.frame.height - 24
            let origin = clip.bounds.origin

            storage.beginEditing()
            storage.setAttributedString(NSAttributedString(string: text, attributes: [
                .font: Self.font,
                .foregroundColor: NSColor.textColor,
            ]))
            storage.endEditing()
            state.highlighted = []

            // A new file opens at its end, where the newest entries are; a refresh
            // follows the end only if the reader was already there.
            if scrollToEndOnLoad || wasAtEnd {
                textView.scrollToEndOfDocument(nil)
            } else {
                clip.scroll(to: origin)
                scrollView.reflectScrolledClipView(clip)
            }
        }

        let length = storage.length
        if textReplaced || state.matchesGeneration != matchesGeneration {
            state.matchesGeneration = matchesGeneration
            storage.beginEditing()
            for range in state.highlighted where NSMaxRange(range) <= length {
                storage.removeAttribute(.backgroundColor, range: range)
            }
            let valid = matches.filter { NSMaxRange($0) <= length }
            for range in valid {
                storage.addAttribute(.backgroundColor, value: Self.matchColor, range: range)
            }
            storage.endEditing()
            state.highlighted = valid
            state.currentMatch = nil
        }

        if state.currentMatch != currentMatch {
            if let old = state.currentMatch, matches.indices.contains(old), NSMaxRange(matches[old]) <= length {
                storage.addAttribute(.backgroundColor, value: Self.matchColor, range: matches[old])
            }
            state.currentMatch = currentMatch
            if let index = currentMatch, matches.indices.contains(index), NSMaxRange(matches[index]) <= length {
                let range = matches[index]
                storage.addAttribute(.backgroundColor, value: Self.currentColor, range: range)
                textView.scrollRangeToVisible(range)
                textView.showFindIndicator(for: range)
            }
        }
    }

    private func applyWrapping(_ wraps: Bool, textView: NSTextView, scrollView: NSScrollView) {
        guard let container = textView.textContainer else { return }
        scrollView.hasHorizontalScroller = !wraps
        textView.isHorizontallyResizable = !wraps
        if wraps {
            container.widthTracksTextView = true
            container.containerSize = NSSize(width: scrollView.contentSize.width, height: .greatestFiniteMagnitude)
            textView.autoresizingMask = [.width]
            textView.setFrameSize(NSSize(width: scrollView.contentSize.width, height: textView.frame.height))
        } else {
            container.widthTracksTextView = false
            container.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
            textView.autoresizingMask = []
        }
        textView.sizeToFit()
    }
}
