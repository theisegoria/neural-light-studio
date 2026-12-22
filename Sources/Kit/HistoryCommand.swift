import Foundation
import Darwin

public enum HistoryCommand {
    public static let usage = """
    history init <project> [--out new-project]
    history list|verify|undo|redo <project>
    history apply <project> --from other-project --op "Operation"
    history budget <project> --bytes N
    history link <project> --kind type --role name --file path
    history relink <project> --role name --file path
    history unlink <project> --role name
    history extract <project> [--original] --out clean-project
    history unpack <project> --out new-folder
    history pack <folder> --out new-project
    """

    private static func save(_ bytes:Data, to file:URL, replacing expected:Data? = nil) throws {
        let scratch = file.deletingLastPathComponent().appendingPathComponent(".studio-write-"+UUID().uuidString)
        let descriptor = open(scratch.path,O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,0o600)
        guard descriptor >= 0 else { throw HistoryError("Cannot stage a document beside the destination.") }
        let stream = FileHandle(fileDescriptor:descriptor,closeOnDealloc:false)
        defer { try? stream.close(); unlink(scratch.path) }
        try stream.write(contentsOf:bytes)
        try stream.synchronize()
        if let expected {
            guard try HistoryTimeline.file(file) == expected else {
                throw HistoryError("Document changed while editing. Reopen it and retry.")
            }
            guard rename(scratch.path,file.path) == 0 else { throw HistoryError("Could not replace the project.") }
        } else {
            guard renamex_np(scratch.path,file.path,UInt32(RENAME_EXCL)) == 0 else {
                throw HistoryError("Choose a new output path. Existing files are preserved.")
            }
        }
    }

    public static func run(_ arguments:[String], tool:String, extensions:Set<String>,
                           validate:(Data,String) throws -> Void) throws -> String {
        guard arguments.count >= 2 else { throw HistoryError(verbatim:usage) }
        let cmd = arguments[0]
        func path(_ s:String) -> URL { URL(fileURLWithPath:s).absoluteURL.standardizedFileURL }
        let url = path(arguments[1])
        let accepted: Set<String>
        let required: Set<String>
        switch cmd {
        case "init": accepted = ["--out"]; required = []
        case "apply": accepted = ["--from","--op"]; required = accepted
        case "budget": accepted = ["--bytes"]; required = accepted
        case "link": accepted = ["--kind","--role","--file"]; required = accepted
        case "relink": accepted = ["--role","--file"]; required = accepted
        case "unlink": accepted = ["--role"]; required = accepted
        case "extract": accepted = ["--out","--original"]; required = ["--out"]
        case "pack","unpack": accepted = ["--out"]; required = accepted
        case "list","verify","undo","redo": accepted = []; required = []
        default: throw HistoryError(verbatim:usage)
        }
        var values = [String:String]()
        var args = arguments.dropFirst(2)
        while let key = args.popFirst() {
            guard accepted.contains(key), values[key] == nil else { throw HistoryError(verbatim:usage) }
            if key == "--original" { values[key] = "1"; continue }
            guard let value = args.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { throw HistoryError(verbatim:usage) }
            values[key] = value
        }
        guard required.isSubset(of:values.keys) else { throw HistoryError(verbatim:usage) }

        let output = values["--out"].map(path)
        var st = stat()
        guard lstat(url.path,&st) == 0 else { throw HistoryError("Cannot find the source project.") }
        let folder = st.st_mode & S_IFMT == S_IFDIR
        let srcExt = folder ? output?.pathExtension ?? "" : url.pathExtension
        if folder {
            guard cmd == "pack" || cmd == "verify" || cmd == "list" else {
                throw HistoryError("Use pack to make an editable document from an inspection folder.")
            }
        } else {
            guard cmd != "pack", st.st_mode & S_IFMT == S_IFREG, extensions.contains(srcExt) else {
                throw HistoryError("Choose a regular project file for this tool.")
            }
        }
        if let output, cmd != "unpack" {
            guard extensions.contains(output.pathExtension), folder || output.pathExtension == srcExt else {
                throw HistoryError("Use the correct document extension for the output.")
            }
        }

        let mutating = !["list","verify","unpack","pack","extract"].contains(cmd)
        var locked:Int32 = -1
        defer { if locked >= 0 { close(locked) } }
        if mutating && output == nil {
            locked = open(url.path,O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
            var actual = stat()
            guard locked >= 0, flock(locked,LOCK_EX | LOCK_NB) == 0, fstat(locked,&actual) == 0,
                  actual.st_nlink == 1, actual.st_ino == st.st_ino, actual.st_dev == st.st_dev else {
                throw HistoryError("Project is locked, linked or read-only. Use a writable independent copy.")
            }
        }

        let original = folder ? Data() : try HistoryTimeline.file(url)
        var history = try folder ? HistoryTimeline.loadArchive(url,tool:tool) : HistoryTimeline(data:original,tool:tool)
        try validate(history.current,srcExt)
        for warning in history.warnings {
            FileHandle.standardError.write(Data((warning+"\n").utf8))
        }
        if !history.warnings.isEmpty && mutating && output == nil {
            throw HistoryError("Preserve the damaged input. Use init --out to write a recovered copy.")
        }
        guard history.enrolled || cmd == "init" || cmd == "verify" || cmd == "list" || cmd == "extract" else {
            throw HistoryError("Enable history with history init before editing.")
        }

        switch cmd {
        case "init": history.enable()
        case "undo": try history.undo()
        case "redo": try history.redo()
        case "apply":
            let source = path(values["--from"]!)
            guard source.pathExtension == srcExt else { throw HistoryError("Choose a matching source document.") }
            let incoming = try HistoryTimeline(data:HistoryTimeline.file(source),tool:tool)
            try validate(incoming.current,srcExt)
            try history.record(incoming.current,op:values["--op"]!)
        case "budget":
            guard let n = Int(values["--bytes"]!) else { throw HistoryError(verbatim:usage) }
            try history.setBudget(n)
        case "link":
            let role = values["--role"]!
            guard !history.references.contains(where:{ $0.role == role }) else {
                throw HistoryError("This role is already in use. Choose relink to change its target.")
            }
            try history.link(HistoryReference.make(file:path(values["--file"]!),relativeTo:url,
                                                   kind:values["--kind"]!,role:role))
        case "relink":
            guard let old = history.references.first(where:{ $0.role == values["--role"] }) else {
                throw HistoryError("Choose an existing role.")
            }
            try history.link(old.relink(file:path(values["--file"]!),relativeTo:url))
        case "unlink": try history.unlink(role:values["--role"]!)
        case "verify","pack":
            try history.verifyPayloads { try validate($0,srcExt) }
        case "unpack": try history.unpack(to:output!); return output!.path
        case "extract":
            let bytes = values["--original"] == nil ? history.current : try history.originalData()
            try validate(bytes,srcExt)
            try save(bytes,to:output!)
            return output!.path
        default: break
        }

        try validate(history.current,srcExt)
        if mutating || cmd == "pack" {
            let bytes = try history.encoded()
            let check = try HistoryTimeline(data:bytes,tool:tool)
            guard check.current == history.current, check.cursor == history.cursor,
                  check.projectId == history.projectId, check.steps == history.steps else {
                throw HistoryError("The written archive would not restore the same edits.")
            }
            try validate(bytes,srcExt)
            if let output { try save(bytes,to:output) }
            else if original != bytes { try save(bytes,to:url,replacing:original) }
        }
        let refs = history.references.map { ref in
            ["kind":ref.kind,"role":ref.role,"path":ref.path,"sha256":ref.sha256,
             "status":folder && output == nil ? "unresolved" : ref.status(relativeTo:output ?? url)]
        }
        var result:[String:Any] = ["tool":tool, "enabled":history.enrolled, "cursor":history.cursor,
            "count":history.steps.count,"references":refs,"warnings":history.warnings,
            "budget":history.budget,"storedBytes":history.storedBytes]
        if history.enrolled { result["projectId"] = history.projectId.uuidString }
        if cmd == "list" {
            result["steps"] = history.steps.enumerated().map { index,step -> [String:Any] in
                ["seq":step.seq,"op":step.op,"params":step.params,"applied":index < history.cursor,
                 "before":step.beforeHash,"after":step.afterHash]
            }
        }
        if cmd == "verify" { result["verified"] = true }
        return String(decoding:try JSONSerialization.data(withJSONObject:result,options:[.sortedKeys,.prettyPrinted,.withoutEscapingSlashes]),as:UTF8.self)
    }
}
