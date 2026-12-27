import ConductorCore
import SwiftUI

struct ProjectSetupSheet: View {
    let plan: ProjectSetup
    let onReady: @MainActor () -> Void
    @State private var files: [String]?
    @State private var selected = Set<String>()
    @State private var loading = false
    @State private var loadError: String?

    var body: some View {
        SheetForm(title: "Set up this folder for Conductor?", submit: "Initialize and Open", allowed: !loading) {
            let approved = selected
            let setup = plan
            try await Task.detached(priority: .userInitiated) {
                try setup.initialize(including: approved)
            }.value
            onReady()
        } content: {
            Label {
                Text(verbatim: plan.location.root.path).lineLimit(2).truncationMode(.middle)
                    .textSelection(.enabled).help(plan.location.root.path)
            } icon: {
                Image(systemName: "folder")
            }
            Text("Conductor uses Git to isolate workers and save tickets in .conductor/tasks.")
                .fixedSize(horizontal: false, vertical: true)
            if plan.createsRepository {
                Text("Conductor will create a local Git repository and a first commit on main. Nothing will be uploaded.")
                    .fixedSize(horizontal: false, vertical: true)
                fileSelection
            } else {
                Text("Conductor will create the first commit on \(plan.branch). Existing files and staged changes will stay as they are.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text(selected.isEmpty
                 ? "The first commit will be empty. Workers can use existing files once you commit them."
                 : "\(selected.count) \(selected.count == 1 ? "file" : "files") will go into Git history and be available to workers. Check for secrets before continuing.")
                .font(.callout).foregroundStyle(Color.mutedInk).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var fileSelection: some View {
        if let files {
            if files.isEmpty {
                Text("No files available to include. Git ignore rules apply.").font(.callout)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Include in first commit").fontWeight(.medium)
                        Spacer()
                        Button("Select all") { selected = Set(files) }
                        Button("Clear") { selected.removeAll() }.disabled(selected.isEmpty)
                    }
                    OverflowScrollView {
                        LazyVStack(alignment: .leading, spacing: 6) {
                            ForEach(files, id: \.self) { path in
                                Toggle(isOn: Binding(get: { selected.contains(path) }, set: { include in
                                    if include { selected.insert(path) } else { selected.remove(path) }
                                })) {
                                    Text(verbatim: path).lineLimit(1).truncationMode(.middle).help(path)
                                }.toggleStyle(.checkbox)
                            }
                        }.padding(8)
                    }
                    .frame(height: min(150, CGFloat(files.count) * 24 + 16))
                    .background(Color.tintPanel, in: RoundedRectangle(cornerRadius: 8))
                }
            }
        } else if loading {
            ProgressView("Checking Git ignore rules…").controlSize(.small)
        } else {
            Button("Choose files to include…") {
                loading = true
                loadError = nil
                let setup = plan
                Task {
                    defer { loading = false }
                    do { files = try await Task.detached { try setup.candidateFiles() }.value }
                    catch { loadError = error.localizedDescription }
                }
            }
            if let loadError { Text(loadError).font(.callout).foregroundStyle(Color.trouble) }
        }
    }
}
