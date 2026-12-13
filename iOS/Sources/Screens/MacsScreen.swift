import SwiftUI

/// Pairing with a Mac needs the shared CompanionLink package, which this build does
/// not contain yet. Until it does, captures leave the phone through the share sheet.
struct MacsScreen: View {
    var body: some View {
        Form {
            Section("Paired Macs") {
                Text("No Mac is paired.").foregroundStyle(.secondary)
                    .accessibilityIdentifier("no-macs")
            }
            Section("Sending a capture") {
                Text("The local link to Neural Light Studio is not part of this build. Use Send in the Library to share a capture with AirDrop or Files, then choose File > Import Capture… on the Mac.")
                    .accessibilityIdentifier("link-unavailable")
            }
        }
        .navigationTitle("Macs")
    }
}
