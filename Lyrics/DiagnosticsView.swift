import SwiftUI

struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var lines: [String] = []
    @State private var problemsOnly = true

    private var visibleLines: [String] {
        problemsOnly ? lines.filter(Self.isProblem) : lines
    }

    static func isProblem(_ line: String) -> Bool {
        ["failed", "mismatch", "unavailable", "error="].contains { line.contains($0) }
    }

    var body: some View {
        NavigationStack {
            List {
                Toggle("Problems only", isOn: $problemsOnly)
                if visibleLines.isEmpty {
                    Text(problemsOnly ? "No problems logged." : "Nothing logged yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(Array(visibleLines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("Diagnostics")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    ShareLink(item: DiagnosticLog.shared.fileURL)
                        .disabled(lines.isEmpty)
                    Button("Clear", role: .destructive) {
                        DiagnosticLog.shared.clear()
                        reload()
                    }
                }
            }
            .onAppear(perform: reload)
        }
    }

    /// Newest first.
    private func reload() {
        lines = DiagnosticLog.shared.contents()
            .split(separator: "\n")
            .reversed()
            .map(String.init)
    }
}
