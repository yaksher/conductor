import SwiftUI

/// Freeze the displayed command and its authority together. A later poll may
/// invalidate this review, but must never retarget an open decision.
struct CommandReview: Identifiable {
    let id = UUID()
    let scope: UUID
    let project: String
    let thread: MobileThread
    let approval: MobileApproval

    init?(scope: UUID, snapshot: MobileSnapshot?, approval: MobileApproval) {
        guard let snapshot, let thread = snapshot.threads.first(where: { $0.id == approval.agentID }) else { return nil }
        self.scope = scope
        self.project = snapshot.project
        self.thread = thread
        self.approval = approval
        guard current(scope: scope, snapshot: snapshot) else { return nil }
    }

    func current(scope: UUID, snapshot: MobileSnapshot?) -> Bool {
        guard scope == self.scope, let snapshot, snapshot.ready, !snapshot.paused,
              snapshot.project.utf8.elementsEqual(project.utf8),
              !thread.id.isEmpty, !thread.revision.isEmpty, !approval.id.isEmpty, !approval.command.isEmpty,
              snapshot.threads.filter({ $0.id == thread.id }).count == 1,
              let agent = snapshot.threads.first(where: { $0.id == thread.id }),
              !agent.paused, agent.running, agent.revision == thread.revision,
              agent.actions.contains(.approve) == thread.actions.contains(.approve),
              agent.actions.contains(.decline) == thread.actions.contains(.decline),
              agent.name.utf8.elementsEqual(thread.name.utf8),
              snapshot.approvals.filter({ $0.id == approval.id }).count == 1,
              let item = snapshot.approvals.first(where: { $0.id == approval.id }),
              item.agentID == thread.id, item.command.utf8.elementsEqual(approval.command.utf8),
              item.cwd.map({ Data($0.utf8) }) == approval.cwd.map({ Data($0.utf8) }),
              item.reason.map({ Data($0.utf8) }) == approval.reason.map({ Data($0.utf8) })
        else { return false }
        return true
    }

    func allows(_ action: MobileRequest.Action, scope: UUID, snapshot: MobileSnapshot?) -> Bool {
        guard action == .approve || action == .decline,
              thread.actions.contains(action), current(scope: scope, snapshot: snapshot),
              let agent = snapshot?.threads.first(where: { $0.id == thread.id }),
              agent.actions.contains(action) else { return false }
        return [project, thread.name, thread.id, approval.command, approval.cwd, approval.reason].compactMap { $0 }.allSatisfy {
            $0.unicodeScalars.allSatisfy { !Self.unsafe($0) }
        }
    }

    private static func unsafe(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control: return scalar != "\n" && scalar != "\t"
        case .format, .lineSeparator, .paragraphSeparator: return true
        default: return false
        }
    }

    static func display(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if unsafe(scalar) { result += "\\u{\(String(scalar.value, radix: 16))}" }
            else { result.unicodeScalars.append(scalar) }
        }
        return result
    }
}

struct ReviewView: View {
    @Environment(MobileStore.self) private var store

    var body: some View {
        List {
            if let snapshot = store.snapshot {
                if !snapshot.approvals.isEmpty {
                    Section {
                        ForEach(snapshot.approvals, id: \.id) { approval in
                            ReviewCommandButton(approval: approval, showsContext: true)
                        }
                    } header: {
                        Text(verbatim: CommandReview.display(snapshot.project))
                    } footer: {
                        Text("Only eligible command requests appear here. Check your Mac for other requests.")
                    }
                } else if snapshot.ready && !snapshot.paused && !store.isOffline {
                    ContentUnavailableView("No pending commands", systemImage: "checkmark.shield",
                                           description: Text("Some requests can only be reviewed on your Mac."))
                } else {
                    ContentUnavailableView("Review unavailable", systemImage: "shield.slash",
                                           description: Text("Check the project on your Mac."))
                }
            } else if store.isRefreshing {
                ProgressView("Checking for requests…")
            } else {
                ContentUnavailableView("No project connected", systemImage: "folder",
                                       description: Text("Select a connected project to review commands."))
            }
        }
        .navigationTitle("Review")
        .refreshable { await store.refresh() }
    }
}

struct ReviewCommandButton: View {
    @Environment(MobileStore.self) private var store
    @State private var selection: CommandReview?
    let approval: MobileApproval
    var showsContext = false

    var body: some View {
        let review = CommandReview(scope: store.scopeID, snapshot: store.snapshot, approval: approval)
        Button {
            selection = review
        } label: {
            if showsContext {
                VStack(alignment: .leading, spacing: 6) {
                    Label {
                        Text(verbatim: CommandReview.display(review?.thread.name ?? approval.agentID))
                            .font(.headline)
                    } icon: {
                        Image(systemName: "terminal")
                    }
                    Text(verbatim: CommandReview.display(approval.command))
                        .font(.subheadline.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    Text("Review command").font(.subheadline.weight(.medium)).foregroundStyle(.tint)
                }
                .padding(.vertical, 4)
            } else {
                Label("Review command", systemImage: "terminal")
            }
        }
        .disabled(review == nil || !store.canWrite)
        .sheet(item: $selection) { review in
            CommandReviewSheet(review: review)
        }
    }
}

private struct CommandReviewSheet: View {
    @Environment(MobileStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var invalidated = false
    @State private var submitting = false
    @State private var failed = false
    let review: CommandReview

    private var current: Bool {
        store.canWrite && phase == .active && review.current(scope: store.scopeID, snapshot: store.snapshot)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    if submitting {
                        ProgressView("Sending decision…")
                    } else if failed {
                        ContentUnavailableView("Decision unconfirmed", systemImage: "exclamationmark.triangle",
                                               description: Text("Check the request on your Mac before trying again."))
                    } else if invalidated || !current {
                        ContentUnavailableView("Review expired", systemImage: "clock.badge.exclamationmark",
                                               description: Text("Close this review and reopen the latest request."))
                    } else {
                        field("Project", review.project)
                        field("Agent", review.thread.name)
                        field("Agent ID", review.thread.id)
                        field("Reason", review.approval.reason)
                        field("Working directory", review.approval.cwd)
                        field("Command", review.approval.command)
                        if allows(.approve) || allows(.decline) {
                            if allows(.approve) {
                                Text("Allow once lets this agent run the command above one time on your Mac.")
                                    .font(.callout).foregroundStyle(.secondary)
                            }
                            decision(.decline, "Decline")
                            decision(.approve, "Allow once")
                        } else {
                            Label("Review this request on your Mac. Hidden control characters are shown as Unicode escapes.",
                                  systemImage: "exclamationmark.shield")
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Review command")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
            }
            .onDisappear { invalidated = true }
            .onChange(of: current) { _, valid in
                if !valid { invalidated = true }
            }
        }
    }

    private func field(_ title: LocalizedStringKey, _ value: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if let value {
                Text(verbatim: CommandReview.display(value))
                    .font(.body.monospaced()).lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            } else {
                Text("Not provided").foregroundStyle(.secondary)
            }
        }
    }

    private func allows(_ action: MobileRequest.Action) -> Bool {
        review.allows(action, scope: store.scopeID, snapshot: store.snapshot)
    }

    @ViewBuilder
    private func decision(_ action: MobileRequest.Action, _ title: LocalizedStringKey) -> some View {
        if allows(action) {
            Button(role: action == .decline ? .destructive : nil) {
                guard !submitting, !failed, !invalidated, current, allows(action) else { return }
                submitting = true
                Task { @MainActor in
                    guard !invalidated, current, allows(action) else {
                        submitting = false
                        invalidated = true
                        return
                    }
                    let sent = await store.perform(action, thread: review.thread,
                                                   approvalID: review.approval.id, scopeID: review.scope)
                    if sent { dismiss() }
                    else { failed = true }
                    submitting = false
                }
            } label: {
                Text(title).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .controlSize(.large)
        }
    }
}
