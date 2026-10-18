import MapKit
import SwiftUI

/// The layer list: a toggle per computed map, grouped by city, each with the
/// legend wording of its rendered map and a source / date line.
struct LayerPanel: View {
    @Bindable var store: LayerStore
    /// Called when a layer is switched on, so the map can move to it.
    var onEnable: (MapLayer) -> Void

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            Form {
                if store.layers.isEmpty {
                    Section {
                        Text("还没有图层")
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(store.groups, id: \.name) { group in
                    Section(group.name) {
                        ForEach(group.layers) { layer in
                            row(layer).id(layer.id)
                        }
                    }
                }
                Section {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        if store.isRefreshing {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在检查更新…")
                            }
                        } else {
                            Text("检查更新")
                        }
                    }
                    .disabled(store.isRefreshing)
                } footer: {
                    if let status = store.status {
                        Text(status)
                    }
                }
            }
            .formStyle(.grouped)
            #if DEBUG
            // -scrollToLayer <id>: open the list at that layer (screenshots).
            .task {
                guard let id = UserDefaults.standard.string(forKey: "scrollToLayer") else { return }
                try? await Task.sleep(for: .seconds(1))
                proxy.scrollTo(id, anchor: .top)
            }
            #endif
            }
            .navigationTitle("图层")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
        }
        .task { await store.refreshIfStale() }
    }

    private func row(_ layer: MapLayer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: Binding(
                get: { store.isOn(layer.id) },
                set: { on in
                    store.set(layer.id, on: on)
                    if on { onEnable(layer) }
                }
            )) {
                Text(layer.title)
                    .font(.body)
            }
            ForEach(layer.legend, id: \.self) { item in
                Label {
                    Text(item.text)
                } icon: {
                    Image(systemName: "square.fill")
                        .foregroundStyle(LayerGeometry.color(item.color))
                }
                .font(.callout)
            }
            ForEach(layer.notes, id: \.self) { note in
                Text(note)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(layer.source)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}
