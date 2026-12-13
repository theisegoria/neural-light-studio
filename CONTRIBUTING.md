# Contributing

Build with Xcode 27 on macOS 27 and Apple silicon. The checked-in project is generated from `project.yml` with XcodeGen. Run `xcodegen generate` after adding, moving or deleting project files or changing target settings. Commit the updated project and its shared schemes. Building the existing checkout only requires Xcode.

The project uses the native static library `NeuralLightStudioKit`. The compiler maps `import StudioKit` to that target so the same sources also work in SwiftPM. This keeps the module name unique when several editors share a workspace. Keep target membership and `Package.swift` in sync.

To test the shared app scheme from Terminal, run

```sh
xcodebuild -project NeuralLightStudio.xcodeproj -scheme NeuralLightStudio \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath build test
```

Run `swift test` and `./script/test.sh`. Include a small original fixture and a regression test for format or algorithm changes. Document any schema change and maintain a test for reading earlier data. Describe the Mac, inputs and measurement procedure for performance claims.

Keep generated models, build products, personal project data and signing identities out of source control. Include license and attribution information for any proposed dependency. Contributions are under the repository's Apache-2.0 license.
