import CompanionFormat
import SwiftUI

struct RoomScreen: View {
    @Environment(AppModel.self) private var model
    @State private var placing: UUID?
    @State private var lampHeight = 1.8

    private var canScan: Bool { model.source.isReplay || model.source.capabilities.lidar }

    private func place(_ position: SIMD3<Float>) {
        guard let placing, let index = model.lamps.firstIndex(where: { $0.id == placing }) else { return }
        model.lamps[index].position = position
        self.placing = nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if !canScan {
                    Section {
                        Text("This iPhone has no LiDAR scanner, so it cannot scan a room. Shots still record the camera position. Build the room glTF on the Mac and align it there.")
                    }
                }
                Section("Scan") {
                    if let session = model.source.roomSession {
                        RoomARView(session: session) { position in place(position) }
                            .aspectRatio(4.0 / 3.0, contentMode: .fit)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                    }
                    Button(model.draft.room.isEmpty ? "Scan Room" : "Update Mesh") { Task { await model.scanRoom() } }
                        .disabled(!canScan || model.busy)
                        .accessibilityIdentifier("scan-room")
                    MessageLine()
                }
                if !model.draft.room.isEmpty {
                    Section("Plan") {
                        PlanView(surfaces: model.draft.room, lamps: model.placedLamps, cameras: model.draft.shots.map(\.camera)) { x, z in
                            place(SIMD3(x, Float(lampHeight), z))
                        }
                        if model.source.roomSession == nil {
                            Stepper("Lamp height: \(lampHeight, specifier: "%.1f") m", value: $lampHeight, in: 0...4, step: 0.1)
                        }
                    }
                    Section("Surfaces") {
                        ForEach(model.draft.room, id: \.name) { surface in
                            HStack {
                                RoundedRectangle(cornerRadius: 4)
                                    .fill(Color(red: Double(surface.baseColor.x), green: Double(surface.baseColor.y), blue: Double(surface.baseColor.z)))
                                    .frame(width: 24, height: 24)
                                Text(surface.name)
                                Spacer()
                                Text("\(surface.triangleCount) triangles").foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                            .accessibilityIdentifier("surface-" + surface.name)
                        }
                        Text("Base colours start at 0.5 grey. Set them from a gray card in Review.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Lamps") {
                    if model.lamps.isEmpty { Text("Add lamps in Shoot, then place them here.").foregroundStyle(.secondary) }
                    ForEach(model.lamps) { lamp in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(lamp.name)
                                Text(lamp.position.map { String(format: "%.2f, %.2f, %.2f m", $0.x, $0.y, $0.z) } ?? "not placed")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button(placing == lamp.id ? "Tap its position" : "Place") { placing = lamp.id }
                                .buttonStyle(.bordered)
                        }
                        .accessibilityIdentifier("room-lamp-" + lamp.name)
                    }
                    Text("Every lamp is saved as a point light. Tap Place, then tap the lamp in the room view or its position on the plan.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Room")
        }
    }
}
