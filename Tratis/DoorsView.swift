import SwiftUI

struct DoorsView: View {
    @Environment(AppModel.self) private var model
    @State private var query = ""
    @State private var showAccount = false

    var body: some View {
        let matches = model.doors.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        let pinned = model.pinned.compactMap { id in matches.first { $0.id == id } }
        let others = matches.filter { !model.pinned.contains($0.id) }

        NavigationStack {
            List {
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                if !pinned.isEmpty {
                    Section("Pinned") { ForEach(pinned, content: DoorRow.init) }
                }
                Section {
                    ForEach(others, content: DoorRow.init)
                } footer: {
                    if query.isEmpty, model.bluetoothOnly > 0 {
                        Text("\(model.bluetoothOnly) Bluetooth-only doors not shown.")
                    }
                }
            }
            .overlay {
                if model.doors.isEmpty {
                    if model.loading { ProgressView() } else { ContentUnavailableView("No Online Doors", systemImage: "door.left.hand.closed") }
                } else if matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .navigationTitle(model.property?.displayName ?? "Doors")
            .searchable(text: $query)
            .refreshable { await model.reload() }
            .toolbar {
                Button("Account", systemImage: "person.crop.circle") { showAccount = true }
            }
            .sheet(isPresented: $showAccount) { AccountView() }
        }
    }
}

struct DoorRow: View {
    @Environment(AppModel.self) private var model
    let door: Door

    var body: some View {
        let state = model.states[door.id] ?? .idle
        let isPinned = model.pinned.contains(door.id)

        Button {
            Task { await model.unlock(door) }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(door.name).foregroundStyle(.primary)
                    if case .failed(let message) = state {
                        Text(message).font(.caption).foregroundStyle(.red)
                    }
                }
                Spacer()
                switch state {
                case .idle: Image(systemName: "lock.fill").foregroundStyle(.tertiary)
                case .unlocking: ProgressView()
                case .unlocked: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
            }
            .font(.body)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .animation(.snappy, value: state)
        .sensoryFeedback(trigger: state) { _, new in
            switch new {
            case .unlocking: .impact(weight: .light)
            case .unlocked: .success
            case .failed: .error
            case .idle: nil
            }
        }
        .swipeActions(edge: .leading) {
            Button(isPinned ? "Unpin" : "Pin", systemImage: isPinned ? "star.slash" : "star") {
                withAnimation { model.togglePin(door) }
            }
            .tint(.yellow)
        }
        .contextMenu {
            Button(isPinned ? "Unpin" : "Pin to Top", systemImage: isPinned ? "star.slash" : "star") {
                withAnimation { model.togglePin(door) }
            }
        }
    }
}

struct AccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name", value: model.user?.name ?? "—")
                    if let email = model.user?.email { LabeledContent("Email", value: email) }
                }
                Section("Property") {
                    ForEach(model.properties) { property in
                        Button {
                            Task { await model.select(property.id) }
                        } label: {
                            LabeledContent(property.displayName) {
                                if property.id == model.propertyID { Image(systemName: "checkmark") }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
                Section {
                    Button("Refresh Doors") { Task { await model.reload() } }.disabled(model.loading)
                    Button("Sign Out", role: .destructive) {
                        dismiss()
                        Task { await model.signOut() }
                    }
                }
            }
            .navigationTitle("Account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}
