//
//  LogsView.swift
//  iTorrent+
//
//  Settings > Logs: the on-disk log with category and level filters, search, copy, share and clear.
//

import HttpDownloadCore
import MvvmFoundation
import SwiftUI
import UIKit

class LogsViewModel: BaseViewModel, ObservableObject {
    @Published var category: LogCategory?
    @Published var level: LogLevel?
    @Published var search = ""
    @Published private(set) var entries: [LogEntry] = []

    required init() {
        super.init()
        reload()
    }

    func reload() { entries = AppLog.store.entries() }

    var filtered: [LogEntry] { LogFilter(level: level, category: category, text: search).apply(entries) }

    func clear() {
        AppLog.store.clear()
        Log.app.info("Log cleared")
        reload()
    }

    /// The whole log as a text file for the share sheet.
    func exportFile() -> URL? {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("iTorrentPlus-log-\(Int(Date().timeIntervalSince1970)).txt")
        do {
            try AppDiagnostics.shared.exportText().write(to: url, atomically: true, encoding: .utf8)
            return url
        } catch {
            Log.app.warning("Could not export the log: \(error.localizedDescription)")
            return nil
        }
    }
}

struct LogsView<VM: LogsViewModel>: MvvmSwiftUIViewProtocol {
    @ObservedObject var viewModel: VM
    var title: String = "Logs"
    @State private var confirmClear = false
    @State private var sharedFile: SharedLogFile?

    /// Lines drawn at once; copy and share are not limited by it.
    private var shownLimit: Int { 1000 }

    init(viewModel: VM) {
        self.viewModel = viewModel
    }

    var body: some View {
        let lines = viewModel.filtered
        List {
            Section {
                Picker("Category", selection: $viewModel.category) {
                    Text("All").tag(LogCategory?.none)
                    ForEach(LogCategory.allCases, id: \.self) { Text($0.rawValue).tag(LogCategory?.some($0)) }
                }
                .pickerStyle(.segmented)

                Picker("Level", selection: $viewModel.level) {
                    Text("All").tag(LogLevel?.none)
                    ForEach(LogLevel.allCases, id: \.self) { Text($0.rawValue).tag(LogLevel?.some($0)) }
                }
                .pickerStyle(.segmented)

                TextField("Search", text: $viewModel.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
            }

            Section {
                Button("Copy \(lines.count) lines") {
                    UIPasteboard.general.string = lines.map(\.line).joined(separator: "\n")
                }
                .disabled(lines.isEmpty)
                Button("Share log file") {
                    sharedFile = viewModel.exportFile().map { SharedLogFile(url: $0) }
                }
                Button("Clear log", role: .destructive) {
                    confirmClear = true
                }
            }

            Section {
                ForEach(Array(lines.suffix(shownLimit).reversed())) { entry in
                    Text(entry.line)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(color(entry.level))
                        .textSelection(.enabled)
                }
            } header: {
                Text("Newest first")
            } footer: {
                Text("Showing \(min(lines.count, shownLimit)) of \(lines.count). Web addresses are shortened and tokens removed; file names are included.")
            }
        }
        .refreshable { viewModel.reload() }
        .onAppear { viewModel.reload() }
        .confirmationDialog("Clear the log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear log", role: .destructive) { viewModel.clear() }
        }
        .sheet(item: $sharedFile) { file in
            LogShareSheet(url: file.url)
        }
    }

    private func color(_ level: LogLevel) -> Color {
        switch level {
        case .debug: Color.secondary
        case .info: Color.primary
        case .warning: Color.orange
        case .error: Color.red
        }
    }
}

private struct SharedLogFile: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct LogShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
