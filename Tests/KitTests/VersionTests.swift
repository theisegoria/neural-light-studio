import Foundation
import Testing
@testable import StudioKit

/// `Studio.version` is typed once. The app, Xcode project and new documents must all agree with it.
/// `script/test.sh` checks the command-line tool, and LinkTests checks the ticket.
@Test func versionAgreesInTheAppAndProject() throws {
    #expect(Studio.version.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+/) != nil)
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let plist = try #require(try PropertyListSerialization.propertyList(
        from: Data(contentsOf: root.appendingPathComponent("App/Info.plist")), format: nil) as? [String: Any])
    #expect(plist["CFBundleShortVersionString"] as? String == "$(MARKETING_VERSION)")
    let scheme = Studio.name.replacingOccurrences(of: " ", with: "")
    for file in ["project.yml", "\(scheme).xcodeproj/project.pbxproj"] {
        let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
        let versions = text.matches(of: /MARKETING_VERSION(?::| =) "?([^";\n]+)/).map { String($0.1) }
        #expect(!versions.isEmpty && versions.allSatisfy { $0 == Studio.version }, "\(file): \(versions)")
    }
}

@Test func versionIsRecordedInNewHistories() throws {
    let history = try HistoryTimeline(data: Project().encoded(), tool: Studio.cli)
    #expect(history.createdWith == Studio.version)
}
