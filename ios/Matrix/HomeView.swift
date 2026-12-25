import SwiftUI
import MatrixRemote

/// Where a Mac is chosen: the ones used before, the ones on this network, or an address.
struct HomeView: View {
    @Bindable var model: AppModel
    @State private var address = ""

    private var fresh: [NearbyMac] { model.nearby.macs.filter { n in !model.saved.macs.contains { $0.id == n.id } } }

    var body: some View {
        NavigationStack {
            List {
                if !model.saved.macs.isEmpty {
                    Section("Your Macs") {
                        ForEach(model.saved.macs) { mac in
                            let here = model.nearby.macs.contains { $0.id == mac.id }
                            row(mac.name, here ? "On this network" : "Used \(mac.lastUsed.formatted(.relative(presentation: .named)))", here ? Color.accentColor : .secondary) { model.connect(mac) }
                                .swipeActions { Button("Forget", role: .destructive) { model.saved.forget(mac.id) } }
                                .contextMenu { Button("Forget This Mac", systemImage: "trash", role: .destructive) { model.saved.forget(mac.id) } }
                        }
                    }
                }
                Section {
                    ForEach(fresh) { mac in row(mac.name, "Not paired yet", Color.accentColor) { model.connect(mac) } }
                    if fresh.isEmpty {
                        Label(model.nearby.blocked ? "Matrix may not look for Macs. Allow Local Network for it in Settings." : "Looking for other Macs…",
                              systemImage: model.nearby.blocked ? "wifi.exclamationmark" : "wifi").foregroundStyle(.secondary)
                    }
                } header: { Text("On This Network") } footer: { Text("Turn on sharing in Matrix on a Mac to see it here. The first time, you type in a code that Mac shows.") }
                Section("Address or Pairing Link") {
                    HStack {
                        TextField("mini.local or 192.168.1.20", text: $address)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.URL).submitLabel(.go).onSubmit(go)
                            .accessibilityIdentifier("address")
                        Button("Connect", action: go).buttonStyle(.borderless).disabled(address.isEmpty)
                    }
                }
            }
            .navigationTitle("Matrix")
            .alert("Cannot connect", isPresented: .init(get: { model.problem != nil }, set: { if !$0 { model.problem = nil } })) {} message: { Text(model.problem ?? "") }
        }
        .onAppear { model.nearby.start() }
    }

    private func go() { if model.connect(typed: address) { address = "" } }

    private func row(_ name: String, _ detail: String, _ tint: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: "desktopcomputer").font(.title2).foregroundStyle(tint).frame(width: 34)
                VStack(alignment: .leading) { Text(name).foregroundStyle(.primary); Text(detail).font(.subheadline).foregroundStyle(.secondary) }
                Spacer()
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(.tertiary)
            }.contentShape(.rect)
        }.tint(.primary)
    }
}
