import Foundation
import Darwin
import StudioKit

let args = Array(CommandLine.arguments.dropFirst())
let usage = """
\(Studio.name) \(Studio.version)
  \(Studio.cli) --version
  \(Studio.cli) demo --out sample.\(Studio.projectExtension)
  \(Studio.cli) inspect <project>
  \(Studio.cli) preview <project>
  \(Studio.cli) export <project> --out <file-or-folder>
\(Engine.help)
\(StudioBench.usage)
\(StudioLink.usage)
\(HistoryCommand.usage)
"""

func read(_ path: String) throws -> Project {
    try Project.read(Data(contentsOf: URL(fileURLWithPath: path)))
}

/// Compare the underlying files before reading or fitting a model. This also
/// protects inputs reached through a symlink, hard link or another spelling.
private func checkOutputPaths(_ arguments: [String]) throws {
    guard let command = arguments.first else { return }
    // These commands can replace an existing artifact. Project edit commands
    // always create fresh files and must still accept arbitrary layer labels.
    let flag: String
    switch command {
    case "sample", "probes", "train", "export": flag = "--out"
    case "compare-photo": flag = "--bench"
    default: return
    }
    for i in arguments.indices.dropLast() where arguments[i] == flag {
        let path = arguments[i + 1]
        guard URL(fileURLWithPath:path).pathExtension.lowercased() != Studio.projectExtension else {
            throw StudioError("Choose an output other than a lighting project.")
        }
        var destination = stat()
        if lstat(path,&destination) != 0, errno == ENOENT { continue }
        guard destination.st_mode & S_IFMT == S_IFREG, destination.st_nlink == 1 else {
            throw StudioError("Choose a regular output file without links.")
        }
        for j in arguments.indices.dropFirst() where j != i + 1 {
            var input = stat()
            if stat(arguments[j],&input) == 0, input.st_dev == destination.st_dev, input.st_ino == destination.st_ino {
                throw StudioError(verbatim: "Choose another output. \(path) is also an input of this command.")
            }
        }
    }
}

func execute() throws -> String {
    try checkOutputPaths(args)
    if args.first == "history" {
        return try HistoryCommand.run(Array(args.dropFirst()),tool:Studio.cli,
                                      extensions:[Studio.projectExtension]) { bytes,_ in
            _ = try Project.read(bytes)
        }
    }
    if args.first == "link" { return try StudioLink.run(Array(args.dropFirst()),tool:Studio.cli) }
    if args.first == "bench" { return try StudioBench.run(Array(args.dropFirst())) }
    switch args.first {
    case nil, "-h", "help", "--help":
        return usage
    case "--version" where args.count == 1:
        return "\(Studio.cli) \(Studio.version)"
    case "demo" where args.count == 3 && args[1] == "--out":
        try Project().encoded().write(to: URL(fileURLWithPath: args[2]), options: .withoutOverwriting)
        return args[2]
    case "inspect" where args.count == 2 && args[1].hasSuffix("." + Studio.projectExtension):
        let p = try read(args[1])
        var summary: [String:Any] = ["format":p.format, "version":p.version, "name":p.name, "values":p.values, "inputBytes":p.input?.count ?? 0]
        if let lights = p.lights { summary["lights"] = lights.map(\.name) }
        if let names = p.layerNames { summary["layerNames"] = names }
        let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys, .prettyPrinted])
        return String(decoding: data, as: UTF8.self)
    case "preview" where args.count == 2:
        let view = try Engine.preview(read(args[1]), mode: 0, time: 0.25)
        return (view.metrics + [("Triangles", String(view.mesh.vertices.count / 3))])
            .map { "\($0.0)\t\($0.1)" }.joined(separator: "\n")
    case "export" where args.count == 4 && args[2] == "--out":
        try Engine.export(read(args[1]), to: URL(fileURLWithPath: args[3]))
        return args[3]
    default:
        return try Engine.run(args)
    }
}

do { print(try execute()) }
catch {
    FileHandle.standardError.write(Data(("\(Studio.cli): \(error.localizedDescription)\n").utf8))
    exit(1)
}
