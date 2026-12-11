// App.swift - one window listing every skill and what, if anything, to do about it.

import AppKit
import SwiftUI

@main
enum Entry {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        let invokedAs = URL(fileURLWithPath: CommandLine.arguments.first ?? "").lastPathComponent
        // package-skills: the command's name before the app was renamed.
        if invokedAs == "skill-bridge" || invokedAs == "package-skills" || args.first == "--cli" {
            exit(CLI.run(args.filter { $0 != "--cli" }))
        }
        SkillBridgeApp.main()
    }
}

struct SkillBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage(Updater.installKey) private var installUpdates = true

    var body: some Scene {
        Window("Skill Bridge", id: "main") {
            ContentView()
        }
        .defaultSize(width: 640, height: 680)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("Check for Updates…") { Task { await Updater.shared.check(manual: true) } }
                Toggle("Install Updates Automatically", isOn: $installUpdates)
            }
        }
    }
}

/// The skill whose changes the sheet shows.
struct ChangesSheet: Identifiable {
    let name: String
    let changes: SkillChanges
    var id: String { name }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// A downloaded update goes in as you quit, ready for next time.
    func applicationWillTerminate(_ notification: Notification) {
        Updater.shared.swapIn(reopen: false)
    }

    /// Keeps `skill-bridge` in ~/.local/bin pointing at this copy of the app, so the
    /// Terminal command follows the app wherever it is moved. Never replaces a real file.
    func applicationDidFinishLaunching(_ notification: Notification) {
        let bin = Skills.home.appendingPathComponent(".local/bin")
        guard let exe = Bundle.main.executableURL, FileManager.default.fileExists(atPath: bin.path) else { return }
        link(bin.appendingPathComponent("skill-bridge"), to: exe, create: true)
        // The command's name before the rename keeps working where it already exists.
        link(bin.appendingPathComponent("package-skills"), to: exe, create: false)
    }

    private func link(_ link: URL, to exe: URL, create: Bool) {
        let fm = FileManager.default
        let existing = try? fm.destinationOfSymbolicLink(atPath: link.path)
        if existing == exe.path { return }
        let absent = existing == nil && !fm.fileExists(atPath: link.path)
        guard existing != nil || (absent && create) else { return }
        try? fm.removeItem(at: link)
        try? fm.createSymbolicLink(at: link, withDestinationURL: exe)
    }
}

@MainActor
final class Model: ObservableObject {
    @Published var report: Report?
    @Published var busy = false
    @Published var error: String?
    @Published var changes: ChangesSheet?

    func refresh() { run { } }

    private var watcher: Task<Void, Never>?

    /// Checks again whenever Claude Code has synced its copy of your account, so a
    /// skill you just uploaded drops off the list without pressing Refresh.
    func watchClaudeCopy() {
        guard watcher == nil else { return }
        watcher = Task { [weak self] in
            var seen = Skills.claudeCopyStamp()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(30))
                guard let self else { return }
                let stamp = Skills.claudeCopyStamp()
                if stamp != seen, !self.busy {
                    seen = stamp
                    self.refresh()
                }
            }
        }
    }

    /// Works out what differs from the Claude copy, off the main thread, then shows it.
    func showChanges(_ name: String) {
        Task.detached {
            let result = Result { try Skills.changes(for: name) }
            await MainActor.run {
                switch result {
                case .success(let changes): self.changes = ChangesSheet(name: name, changes: changes)
                case .failure(let error): self.error = error.localizedDescription
                }
            }
        }
    }
    func add(_ name: String) { run(adding: [name]) { } }
    func setUp(_ name: String) { run { try Skills.setUp(name) } }
    func hide(_ name: String, _ hide: Bool) { run { try Skills.setHidden(name, hide) } }
    func discard(_ name: String) { run { Skills.discard(name) } }
    func delete(_ name: String) { run { try Skills.delete(name) } }
    func openClaudePage(for name: String) { NSWorkspace.shared.open(Skills.claudePage(for: name)) }

    /// Does `action`, then checks everything again, off the main thread.
    private func run(adding: [String] = [], _ action: @escaping @Sendable () throws -> Void) {
        guard !busy else { return }
        busy = true
        Task.detached {
            let failure: String?
            do { try action(); failure = nil } catch { failure = error.localizedDescription }
            let report = Skills.check(adding: adding)
            await MainActor.run {
                self.report = report
                self.error = failure
                self.busy = false
            }
        }
    }

    func openFolderAndClaude() {
        NSWorkspace.shared.open(Skills.outDir)
        if let claude = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
            NSWorkspace.shared.openApplication(at: claude, configuration: NSWorkspace.OpenConfiguration())
        }
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @ObservedObject private var updater = Updater.shared
    @AppStorage("showLocal") private var showLocal = false
    @AppStorage("showHidden") private var showHidden = false
    /// The skill waiting for "Move to Trash" or "Remove from Claude" to be confirmed.
    @State private var toDelete: SkillRow?
    @State private var toRemove: SkillRow?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let report = model.report {
                if report.noSync { noSync } else { content(report) }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 540, minHeight: 480)
        .onAppear {
            model.refresh()
            model.watchClaudeCopy()
            updater.checkIfDue()
        }
        .sheet(item: $model.changes) { ChangesView(sheet: $0) }
        .alert(updater.message ?? "", isPresented: Binding(get: { updater.message != nil }, set: { if !$0 { updater.message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        // Back from uploading in the Claude app: look again.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if model.report != nil { model.refresh() }
        }
        .alert("Couldn't do that", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.error ?? "")
        }
        .alert("Move “\(toDelete?.name ?? "")” to the Trash?",
               isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }), presenting: toDelete) { row in
            Button("Move to Trash", role: .destructive) { model.delete(row.name) }
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text(deleteMessage(row))
        }
        .alert("Remove “\(toRemove?.name ?? "")” from your Claude account?",
               isPresented: Binding(get: { toRemove != nil }, set: { if !$0 { toRemove = nil } }), presenting: toRemove) { row in
            Button("Open claude.ai") { model.openClaudePage(for: row.name) }
                .keyboardShortcut(.defaultAction)
            Button("Cancel", role: .cancel) {}
        } message: { row in
            Text(removeMessage(row))
        }
    }

    private func deleteMessage(_ row: SkillRow) -> String {
        var parts: [String] = []
        if let target = row.linkTarget {
            parts.append("~/.claude/skills/\(row.name) is a link to \(target). Only the link goes to the Trash; the files stay where they are.")
        } else {
            parts.append("Its folder goes from ~/.claude/skills to the Trash, so you can still put it back.")
        }
        if case .upload = row.state { parts.append("Its waiting .skill file goes too.") }
        parts.append(row.inClaude
            ? "Your Claude account keeps its copy: Set Up Here brings it back to this Mac."
            : "It isn't in your Claude account.")
        return parts.joined(separator: " ")
    }

    private func removeMessage(_ row: SkillRow) -> String {
        var text = "Claude doesn't let apps delete skills from your account, so this is done on claude.ai: "
            + "open \(row.name) there and delete it. "
            + "It leaves this list once Claude Code syncs, about every 10 minutes while it runs."
        if row.onThisMac { text += " The copy on this Mac stays." }
        return text
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("Skill Bridge").font(.title2.weight(.semibold))
                Text(subtitle).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if let update = updater.available {
                Group {
                    if updater.preparing {
                        Text("Downloading Skill Bridge \(update.version)…").foregroundStyle(.secondary)
                    } else if updater.ready != nil {
                        Button("Restart to update to \(update.version)") { updater.restart() }
                            .help("Or keep going: it goes in when you quit.")
                    } else if updater.canInstall, update.download != nil {
                        Button("Install Skill Bridge \(update.version)") {
                            Task { await updater.prepare(update, asked: true); updater.restart() }
                        }
                    } else {
                        Button("Skill Bridge \(update.version) is available") { NSWorkspace.shared.open(update.page) }
                    }
                }
                .buttonStyle(.link)
                .font(.callout)
            }
            if model.busy { ProgressView().controlSize(.small) }
            Button { model.refresh() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(model.busy)
                .keyboardShortcut("r")
        }
        .padding(16)
    }

    private var subtitle: String {
        guard let at = model.report?.syncedAt else { return "Your skills compared with your Claude account" }
        return "Compared with your Claude account as of \(at.formatted(date: .abbreviated, time: .shortened))"
    }

    private var noSync: some View {
        VStack(spacing: 10) {
            Image(systemName: "person.crop.circle.badge.questionmark").font(.system(size: 40)).foregroundStyle(.secondary)
            Text("Can't find your Claude account's skills on this Mac").font(.headline)
            Text(Skills.noSyncAdvice + " This window updates by itself once they're here.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func content(_ report: Report) -> some View {
        let upload = report.rows.filter { if case .upload = $0.state { return true }; if case .failed = $0.state { return true }; return false }
        let onlyClaude = report.rows.filter { if case .onlyInClaude = $0.state { return true }; return false }
        let upToDate = report.rows.filter { if case .upToDate = $0.state { return true }; return false }
        let onlyMac = report.rows.filter { if case .onlyOnMac = $0.state { return true }; return false }
        let hidden = report.rows.filter { if case .hidden = $0.state { return true }; return false }

        banner(uploads: upload.filter { if case .upload = $0.state { return true }; return false }.count)
        List {
            if !upload.isEmpty {
                Section("To upload") { ForEach(upload) { row($0) } }
            }
            if !onlyClaude.isEmpty {
                Section("In your Claude account, not on this Mac") { ForEach(onlyClaude) { row($0) } }
            }
            if !upToDate.isEmpty {
                Section("Up to date") { ForEach(upToDate) { row($0) } }
            }
            if !onlyMac.isEmpty {
                Section {
                    if showLocal { ForEach(onlyMac) { row($0) } }
                } header: {
                    foldingHeader("On this Mac, not in Claude (\(onlyMac.count))", isOpen: $showLocal)
                }
            }
            if !hidden.isEmpty {
                Section {
                    if showHidden { ForEach(hidden) { row($0) } }
                } header: {
                    foldingHeader("Hidden (\(hidden.count))", isOpen: $showHidden)
                }
            }
        }
        .listStyle(.inset(alternatesRowBackgrounds: false))
    }

    /// A section header that opens and closes its section; the whole line is the click target.
    private func foldingHeader(_ title: String, isOpen: Binding<Bool>) -> some View {
        Button {
            withAnimation(.easeOut(duration: 0.15)) { isOpen.wrappedValue.toggle() }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .rotationEffect(.degrees(isOpen.wrappedValue ? 90 : 0))
                    .frame(width: 12)
                Text(title)
                Spacer()
            }
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func banner(uploads: Int) -> some View {
        HStack(alignment: .center, spacing: 12) {
            if uploads > 0 {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)).foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(uploads == 1 ? "1 skill to upload" : "\(uploads) skills to upload").font(.headline)
                    Text("In the Claude app: Settings → Plugins → Skills. Replace the old version.")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("Drag a row into Claude, or Open Folder & Claude.")
                        .font(.callout).foregroundStyle(.secondary)
                    Text("Just uploaded? It drops off once Claude Code syncs, about every 10 minutes while it runs.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Open Folder & Claude") { model.openFolderAndClaude() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            } else {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 26)).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Everything matches your Claude account").font(.headline)
                    Text("Nothing to upload.").font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(uploads > 0 ? Color.orange.opacity(0.08) : Color.green.opacity(0.06))
    }

    @ViewBuilder
    private func row(_ row: SkillRow) -> some View {
        let (icon, color, detail) = describe(row.state)
        let line = HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).font(.body.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
                ForEach(row.notes.filter { $0.hasPrefix("WARNING") }, id: \.self) {
                    Text($0.replacingOccurrences(of: "WARNING: ", with: "⚠︎ ")).font(.caption).foregroundStyle(.orange)
                }
            }
            Spacer()
            actions(row)
            Menu {
                moreItems(row)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .disabled(model.busy)
            .help("More")
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu { moreItems(row) }

        if case .upload = row.state {
            // Drag the row to drop its .skill file into Claude's upload dialog or window.
            line
                .onDrag { NSItemProvider(contentsOf: Skills.upload(for: row.name)) ?? NSItemProvider() }
                .help("Drag into Claude to upload \(row.name).skill")
        } else {
            line
        }
    }

    private func describe(_ state: SkillRow.State) -> (String, Color, String) {
        switch state {
        case .upload(new: true): return ("plus.circle.fill", .orange, "Not in your Claude account yet")
        case .upload(new: false): return ("arrow.up.circle.fill", .orange, "Newer on this Mac than in Claude")
        case .upToDate: return ("checkmark.circle.fill", .green, "Same as in Claude")
        case .onlyInClaude: return ("icloud.and.arrow.down", .blue, "Set it up here to edit it on this Mac")
        case .onlyOnMac: return ("circle.dashed", .secondary, "Only on this Mac")
        case .hidden: return ("eye.slash", .secondary, "Not offered for this Mac")
        case .failed(let why): return ("exclamationmark.triangle.fill", .red, why)
        }
    }

    @ViewBuilder
    private func actions(_ row: SkillRow) -> some View {
        HStack(spacing: 6) {
            switch row.state {
            case .upload(let new):
                Button("Changes") { model.showChanges(row.name) }
                Button("Show File") { NSWorkspace.shared.activateFileViewerSelecting([Skills.upload(for: row.name)]) }
                if new { Button("Cancel") { model.discard(row.name) } }
            case .upToDate:
                Button("Show") { NSWorkspace.shared.activateFileViewerSelecting([Skills.skillsDir.appendingPathComponent(row.name)]) }
            case .onlyInClaude:
                Button("Set Up Here") { model.setUp(row.name) }
                Button("Hide") { model.hide(row.name, true) }
            case .onlyOnMac:
                Button("Add to Claude") { model.add(row.name) }
            case .hidden:
                Button("Unhide") { model.hide(row.name, false) }
            case .failed:
                EmptyView()
            }
        }
        .controlSize(.small)
        .disabled(model.busy)
    }

    /// The row's "⋯" menu, also its right-click menu.
    @ViewBuilder
    private func moreItems(_ row: SkillRow) -> some View {
        if row.onThisMac {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([Skills.skillsDir.appendingPathComponent(row.name)]) }
            Divider()
            Button("Move to Trash…") { toDelete = row }
        }
        if row.inClaude {
            Button("Remove from Claude…") { toRemove = row }
        }
    }
}

/// What uploading a skill would change in the Claude account, file by file.
struct ChangesView: View {
    let sheet: ChangesSheet
    @Environment(\.dismiss) private var dismiss

    private var summary: String {
        let n = sheet.changes.files.count
        if sheet.changes.isNew { return "New skill: \(n) file\(n == 1 ? "" : "s")" }
        if n == 0 { return "No differences from your Claude account" }
        return "\(n) file\(n == 1 ? "" : "s") differ from your Claude account"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(sheet.name).font(.title3.weight(.semibold))
                    Text(summary).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(sheet.changes.files) { file($0) }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 640, height: 520)
    }

    private func file(_ change: FileChange) -> some View {
        let (icon, color, label): (String, Color, String) = switch change.kind {
        case .added: ("plus.circle.fill", .green, "added")
        case .removed: ("minus.circle.fill", .red, "removed")
        case .modified: ("pencil.circle.fill", .orange, "modified")
        }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(color)
                Text(change.path).font(.system(.body, design: .monospaced).weight(.medium))
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            if let note = change.note {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            if !change.lines.isEmpty {
                VStack(alignment: .leading, spacing: 1) {
                    ForEach(Array(change.lines.enumerated()), id: \.offset) { _, line in
                        Text("\(String(line.sign)) \(line.text)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(line.sign == "-" ? Color.red : line.sign == "+" ? Color.green : Color.secondary)
                            .lineLimit(3)
                            .textSelection(.enabled)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}
