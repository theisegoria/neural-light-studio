# Contributing

Build with Xcode 27 on macOS 27 and Apple silicon. The checked-in project is generated from `project.yml` with XcodeGen. Regenerate it after adding app files or changing target settings. Swift package sources use directory discovery.

Run `swift test` and `./script/test.sh`. Include a small original fixture and a regression test for format or algorithm changes. Document any schema change and maintain a test for reading earlier data. Describe the Mac, inputs and measurement procedure for performance claims.

Keep generated models, build products, personal project data and signing identities out of source control. Include license and attribution information for any proposed dependency. Contributions are under the repository's Apache-2.0 license.
