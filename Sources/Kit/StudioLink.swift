// Studio Link 1.0 · Offline development transport for Apple silicon.
import Foundation
import Darwin
import zlib

public struct LinkError: LocalizedError, Sendable {
    let message: String
    /// A literal is looked up in the app's string catalog. The command-line
    /// tool has no catalog and prints the English text. The fixed locale leaves
    /// numbers as 1234, not 1,234, in every region.
    public init(_ message: String.LocalizationValue) {
        self.message = String(localized:message,locale:Locale(identifier:"en_US_POSIX"))
    }
    public init(verbatim message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum StudioLink {
    public static let usage = """
    link send <asset> --channel <name> [--id <asset-id>] [--scatter]
    link status --channel <name> --seq <number>
    """

    public struct Ticket: Codable, Sendable, Equatable {
        public let format: String
        public let schemaVersion: Int
        public let seq: UInt64
        public let tool, toolVersion, assetKind, assetId, path: String
        public let bytes: Int
        public let crc32: UInt32
        public let formatVersion: Int
        public let authority: String
    }

    public struct Acknowledgement: Codable, Sendable, Equatable {
        public let format: String
        public let schemaVersion: Int
        public let seq: UInt64
        public let status, message: String
    }

    private struct Descriptor {
        let tool: String
        let maximum: Int
        let magic: String?
        init(_ tool: String, _ maximum: Int, _ magic: String? = nil) {
            self.tool = tool
            self.maximum = maximum
            self.magic = magic
        }
    }

    private static let formats: [String:Descriptor] = [
        "nmotion": .init("neural-motion",3,"NMOT"),
        "nskinmodel": .init("neural-skin",4,"NSKN"),
        "hapticrules": .init("haptic-composer",2),
        "nlight": .init("neural-light",3,"NLGT"),
        "nlightcurves": .init("neural-light",1),
        "terrain_bundle": .init("terrain-studio",1,"SLB1"),
        "terrain_scatter": .init("terrain-studio",1,"SLB1"),
        "svo": .init("svo-bake",2,"SVOB"),
        "svoedits": .init("svo-bake",2,"SVOE"),
        "facetrack": .init("face-animation",3,"FTRK"),
        "facestyle": .init("face-animation",3)
    ]
    static let sizeLimit = 1 << 30

    public static func validName(_ value: String) -> Bool {
        (1...64).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { buffer in
            UInt32(zlib.crc32_z(0,buffer.bindMemory(to:UInt8.self).baseAddress,buffer.count))
        }
    }

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys,.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private static func checkedFolder(_ url: URL, create: Bool) throws -> URL {
        let path = url.path
        if create && mkdir(path,0o700) != 0 && errno != EEXIST {
            throw LinkError("Could not create the local channel folder.")
        }
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            throw LinkError("Use a real folder owned by this account without group or public write access.")
        }
        return url
    }

    public static func channels() -> [String] {
        let fm = FileManager.default
        let base: URL
        if let path = ProcessInfo.processInfo.environment["STUDIO_LINK_ROOT"], path.hasPrefix("/") {
            base = URL(fileURLWithPath:path,isDirectory:true)
        } else if let support = fm.urls(for:.applicationSupportDirectory,in:.userDomainMask).first {
            base = support.appendingPathComponent("StudioLink")
        } else { return ["preview"] }
        var list = Set(["preview"])
        if (try? checkedFolder(base,create:false)) != nil {
            for name in (try? fm.contentsOfDirectory(atPath:base.path)) ?? [] where validName(name) {
                if (try? checkedFolder(base.appendingPathComponent(name),create:false)) != nil { list.insert(name) }
            }
        }
        return list.sorted()
    }

    public static func directory(_ channel: String, root: URL? = nil) throws -> URL {
        guard validName(channel) else { throw LinkError("Use 1–64 letters, digits, hyphens or underscores for the channel.") }
        let base: URL
        if let root {
            base = try checkedFolder(root,create:false)
        } else if let path = ProcessInfo.processInfo.environment["STUDIO_LINK_ROOT"] {
            guard path.hasPrefix("/") else { throw LinkError("STUDIO_LINK_ROOT must be an absolute directory.") }
            base = try checkedFolder(URL(fileURLWithPath:path,isDirectory:true),create:false)
        } else {
            let support = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                       appropriateFor:nil,create:true)
            base = try checkedFolder(support.appendingPathComponent("StudioLink"),create:true)
        }
        return try checkedFolder(base.appendingPathComponent(channel,isDirectory:true),create:true)
    }

    static func read(_ file: URL, limit: Int = sizeLimit, absent: Bool = false) throws -> Data? {
        let fd = open(file.path,O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        if fd < 0 && absent && errno == ENOENT { return nil }
        guard fd >= 0 else { throw LinkError("Cannot open \(file.lastPathComponent) as a regular file.") }
        let handle = FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0, info.st_size <= limit
        else { throw LinkError("Expected a regular file within the link size limit.") }
        let data = try handle.read(upToCount:Int(info.st_size)+1) ?? Data()
        guard data.count == info.st_size else { throw LinkError("Input changed while copying the asset.") }
        return data
    }

    // The channel's writer lock owns this single staging slot, even after a crash.
    private static func publish(_ data: Data, as name: String, in folder: URL) throws {
        let temporary = folder.appendingPathComponent(".sending")
        let target = folder.appendingPathComponent(name)
        if unlink(temporary.path) != 0 && errno != ENOENT { throw LinkError("Cannot clear the previous staging slot.") }
        let fd = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw LinkError("Could not stage the local update.") }
        let file = FileHandle(fileDescriptor:fd,closeOnDealloc:false)
        defer { try? file.close(); unlink(temporary.path) }
        try file.write(contentsOf:data)
        try file.synchronize()
        guard rename(temporary.path,target.path) == 0 else { throw LinkError("Could not publish the local update.") }
    }

    struct Slot: Codable, Equatable {
        let seq: UInt64
        let kind, id: String
        var file: String { "asset-\(seq).\(kind)" }
        var line: String { "\(seq) \(kind) \(id)\n" }
    }

    static func slots(_ folder: URL) throws -> [Slot] {
        guard let data = try read(folder.appendingPathComponent("head"), limit:4096*104, absent:true) else { return [] }
        guard data.last == 10 else { throw LinkError("Incomplete Studio Link index.") }
        var entries = [Slot]()
        for row in String(decoding:data,as:UTF8.self).dropLast().split(separator:"\n",omittingEmptySubsequences:false) {
            let parts = row.split(separator:" ",omittingEmptySubsequences:false)
            guard parts.count == 3, let seq = UInt64(parts[0]), String(seq) == parts[0],
                  seq > (entries.last?.seq ?? 0), formats[String(parts[1])] != nil,
                  validName(String(parts[2])), entries.count < 4096 else { throw LinkError("Invalid Studio Link index.") }
            entries.append(Slot(seq:seq,kind:String(parts[1]),id:String(parts[2])))
        }
        return entries
    }

    private struct Header: Decodable {
        let version, schemaVersion: Int?
        let format: String?
    }

    private static func version(_ bytes: Data, kind: String, descriptor: Descriptor) throws -> Int {
        let value: Int
        if let magic = descriptor.magic {
            guard bytes.count >= 8, bytes.starts(with:magic.utf8) else { throw LinkError("Unexpected \(kind) header.") }
            if magic == "SLB1" { return 1 }
            let raw = bytes.withUnsafeBytes { UInt32(littleEndian:$0.loadUnaligned(fromByteOffset:4,as:UInt32.self)) }
            value = Int(kind == "facetrack" ? raw & 65535 : raw)
        } else {
            let header = try JSONDecoder().decode(Header.self,from:bytes)
            if kind == "hapticrules", header.format != "io.github.theisegoria.hapticcomposer" { throw LinkError("Invalid haptic rules.") }
            if kind == "nlightcurves", header.format != "neurallight.curves" { throw LinkError("Invalid light curves.") }
            value = header.schemaVersion ?? header.version ?? 0
        }
        guard (1...descriptor.maximum).contains(value) else { throw LinkError("Unsupported \(kind) formatVersion.") }
        return value
    }

    private static let terrainFiles:Set<String> = [
        "manifest.json","rivers.json","lakes.json","scene.gltf","height.u16","soil.u16","sediment.u16",
        "bedrock.u16","wetness.u8","protected.u8","filled.u16","flow_direction.u8","flow_accumulation.u32"
    ]

    /// Validate the exact files named by Terrain 1.3. Both the sender and
    /// mesh-based importers operate on these same bytes after validation.
    struct VolumeAssets {
        struct Member: Decodable {
            let path: String
            let bytes: Int
            let crc32: UInt32
        }
        struct Summary: Decodable {
            let schemaVersion, brickSide, brickCount, denseBrickCount, vertices, triangles, meshBytes: Int
            let cellM: Double
            let meshCRC32, heightCRC32: UInt32
            let members: [Member]
        }
        struct Manifest: Decodable {
            let format, layout, byteOrder, mesh: String
            let version, versionMinor, width, height: Int
            let spacingMeters, verticalMetersPerUnit, meshStep: Double
            let volume: Summary
        }
        struct Index: Decodable {
            struct Brick: Decodable {
                let index: SIMD3<Int>
                let firstSample: Int?
                let constant: Int16?
                let material: UInt8?
            }
            let schemaVersion, brickSide, unitsPerCell, bandCells: Int
            let cellM: Double
            let bricks: [Brick]
        }

        let summary: Summary
        let files: [String:Data]
        static let paths = ["volume/bricks.json","volume/sdf.i16","volume/material.u8"]

        init(folder: URL, manifest: Data) throws {
            let invalid = LinkError("Incomplete or inconsistent Terrain 1.3 volume.")
            let decoder = JSONDecoder()
            let m = try decoder.decode(Manifest.self,from:manifest)
            let v = m.volume, n = m.width
            guard m.format == "terrain", m.version == 1, m.versionMinor == 3,
                  [65,129,257,513,1025,2049].contains(n), n == m.height,
                  m.layout == "row-major-zx", m.byteOrder == "little",
                  m.spacingMeters == 1, m.verticalMetersPerUnit == 0.01,
                  m.mesh == "scene.gltf", m.meshStep == v.cellM,
                  v.schemaVersion == 1, [0.25,0.5,1,2].contains(v.cellM), v.brickSide == 8,
                  (1...4096).contains(v.brickCount), (1...v.brickCount).contains(v.denseBrickCount),
                  (1...900_000).contains(v.vertices), (1...900_000).contains(v.triangles),
                  v.members.map(\.path) == Self.paths,
                  v.members[1].bytes == v.denseBrickCount * 1024,
                  v.members[2].bytes == v.denseBrickCount * 512 else { throw invalid }
            var info = stat()
            let volume = folder.appendingPathComponent("volume")
            guard lstat(volume.path,&info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw invalid }
            func checked(_ path: String, count: Int, crc: UInt32, max: Int) throws -> Data {
                guard (1...max).contains(count),
                      let data = try StudioLink.read(folder.appendingPathComponent(path),limit:count),
                      data.count == count, StudioLink.checksum(data) == crc else {
                    throw LinkError("Unexpected byte count or checksum in \(path).")
                }
                return data
            }
            var checkedFiles = [String:Data]()
            checkedFiles["height.u16"] = try checked("height.u16",count:n*n*2,crc:v.heightCRC32,max:10<<20)
            checkedFiles["scene.gltf"] = try checked("scene.gltf",count:v.meshBytes,crc:v.meshCRC32,max:48<<20)
            for member in v.members {
                checkedFiles[member.path] = try checked(member.path,count:member.bytes,crc:member.crc32,max:4<<20)
            }
            guard let indexData = checkedFiles[Self.paths[0]] else { throw invalid }
            let index = try decoder.decode(Index.self,from:indexData)
            guard index.schemaVersion == 1, index.brickSide == 8, index.bandCells == 3,
                  index.unitsPerCell == 8192, index.cellM == v.cellM,
                  index.bricks.count == v.brickCount else { throw invalid }
            var dense = 0
            var prior: SIMD3<Int>?
            for item in index.bricks {
                let key = item.index
                if let p = prior {
                    guard (p.z,p.y,p.x) < (key.z,key.y,key.x) else { throw invalid }
                }
                if let offset = item.firstSample {
                    guard offset == dense*512, item.constant == nil, item.material == nil else { throw invalid }
                    dense += 1
                } else {
                    guard let code = item.constant, code == 24576 || code == -24576,
                          item.material != nil else { throw invalid }
                }
                prior = key
            }
            guard dense == v.denseBrickCount else { throw invalid }
            files = checkedFiles
            summary = v
        }
    }

    static func bundle(_ folder: URL, scatter: Bool) throws -> Data {
        let fm = FileManager.default
        func children(_ path: URL) throws -> [String] {
            var s = stat()
            guard lstat(path.path,&s) == 0, s.st_mode & S_IFMT == S_IFDIR else {
                throw LinkError("Expected a terrain directory without links.")
            }
            return try fm.contentsOfDirectory(atPath:path.path)
        }
        let names = Set(try children(folder))
        guard names.isSuperset(of:terrainFiles),
              let json = try read(folder.appendingPathComponent("manifest.json"),limit:1<<20)
        else { throw LinkError("Incomplete terrain bundle.") }
        struct TerrainHeader: Decodable {
            struct Layer: Decodable { let id: String }
            let format: String
            let version: Int
            let versionMinor: Int?
            let volume: VolumeAssets.Summary?
            let scatter: [Layer]?
        }
        let header = try JSONDecoder().decode(TerrainHeader.self,from:json)
        guard header.format == "terrain", header.version == 1, (0...3).contains(header.versionMinor ?? 0),
              (header.versionMinor == 3) == (header.volume != nil)
        else { throw LinkError("Unsupported terrain version.") }
        var paths = scatter ? Set(["manifest.json"]) : terrainFiles
        var verified = [String:Data]()
        if !scatter, header.volume != nil {
            verified = try VolumeAssets(folder:folder,manifest:json).files
            paths.formUnion(VolumeAssets.paths)
        }
        if !scatter && names.contains("water_depth.u16") { paths.insert("water_depth.u16") }
        if let layers = header.scatter, !layers.isEmpty {
            guard layers.count <= 8 else { throw LinkError("Too many scatter layers.") }
            let members = try children(folder.appendingPathComponent("scatter"))
            for layer in layers {
                guard validName(layer.id) else { throw LinkError("Invalid scatter layer name.") }
                for suffix in [".json",".instances.f32",".class.u16",".cell.u32"] {
                    let name = layer.id+suffix
                    guard members.contains(name), paths.insert("scatter/"+name).inserted else {
                        throw LinkError("Missing or duplicate scatter member.")
                    }
                }
            }
        } else if scatter { throw LinkError("This terrain has no scatter layers.") }
        var data = Data("SLB1".utf8)
        func append<T:FixedWidthInteger>(_ n:T) {
            withUnsafeBytes(of:n.littleEndian) { data.append(contentsOf:$0) }
        }
        append(UInt32(paths.count))
        for relative in paths.sorted() {
            try Task.checkCancellation()
            let room = sizeLimit - data.count - 10 - relative.utf8.count
            guard room > 0 else { throw LinkError("Terrain exceeds the 1 GiB link limit.") }
            let entry: Data
            if relative == "manifest.json" { entry = json }
            else if let checked = verified[relative] {
                guard checked.count <= room else { throw LinkError("Terrain exceeds the 1 GiB link limit.") }
                entry = checked
            }
            else {
                guard let file = try read(folder.appendingPathComponent(relative),limit:room) else {
                    throw LinkError("Missing terrain member.")
                }
                entry = file
            }
            append(UInt16(relative.utf8.count)); append(UInt64(entry.count))
            data.append(contentsOf:relative.utf8); data.append(entry)
        }
        return data
    }

    private struct Transaction: Codable {
        let proposed: Slot
        let retiring: [Slot]
    }

    // A crash on either side of the head rename leaves this journal intact.
    // Derive owned paths from sequence and supported kinds, never from a supplied path.
    private static func recover(_ folder: URL, index: [Slot]) throws {
        let journal = folder.appendingPathComponent(".transaction")
        guard let data = try read(journal,limit:8192,absent:true) else { return }
        let transaction = try JSONDecoder().decode(Transaction.self,from:data)
        let next = transaction.proposed
        let last = index.last?.seq ?? 0
        guard next.seq > 0, formats[next.kind] != nil, validName(next.id), transaction.retiring.count <= 32,
              index.last == next || next.seq-1 == last else { throw LinkError("Inconsistent link transaction.") }
        let discard = index.last == next ? transaction.retiring : [next]
        for old in discard {
            guard old.seq > 0, old.seq <= next.seq, old.kind == next.kind, old.id == next.id,
                  !index.contains(where:{ $0.seq == old.seq }) else { throw LinkError("Invalid retirement entry.") }
            for name in [old.file,"ticket-\(old.seq).json","ack-\(old.seq).json"] {
                if unlink(folder.appendingPathComponent(name).path) != 0 && errno != ENOENT {
                    throw LinkError("Unable to retire an earlier transmission.")
                }
            }
        }
        guard unlink(journal.path) == 0 else { throw LinkError("Could not finish the link transaction.") }
    }

    public static func send(_ asset: URL, channel: String, id: String, tool: String,
                            scatter: Bool = false, root: URL? = nil) throws -> Ticket {
        guard validName(id) else { throw LinkError("Use 1–64 letters, digits, hyphens or underscores for the asset ID.") }
        let terrain = asset.pathExtension == "terrain"
        let kind = terrain ? (scatter ? "terrain_scatter" : "terrain_bundle") : asset.pathExtension
        guard let descriptor = formats[kind], descriptor.tool == tool, terrain || !scatter,
              terrain || descriptor.magic != "SLB1" else { throw LinkError("This tool cannot send that asset kind.") }
        let payload: Data
        if terrain { payload = try bundle(asset,scatter:scatter) }
        else if let data = try read(asset) {
            // These two authoring formats also double as game assets. A manually
            // selected project may contain discarded edits and private references.
            if (kind == "hapticrules" || kind == "facestyle"),
               var object = try JSONSerialization.jsonObject(with:data) as? [String:Any],
               object.removeValue(forKey:"suite") != nil {
                payload = try JSONSerialization.data(withJSONObject:object,options:[.sortedKeys,.withoutEscapingSlashes])
            } else {
                payload = data
            }
        }
        else { throw LinkError("Missing asset.") }
        let major = try version(payload,kind:kind,descriptor:descriptor)
        let crc = checksum(payload)
        let folder = try directory(channel,root:root)
        let lock = open(folder.appendingPathComponent(".writer").path,
                        O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK,0o600)
        guard lock >= 0 else { throw LinkError("Cannot lock the local channel.") }
        defer { close(lock) }
        var info = stat()
        guard fstat(lock,&info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              flock(lock,LOCK_EX) == 0 else { throw LinkError("Invalid link lock.") }
        var index = try slots(folder)
        try recover(folder,index:index)
        let last = index.last?.seq ?? 0
        guard last < UInt64.max else { throw LinkError("Sequence exhausted. Choose a new channel.") }
        let slot = Slot(seq:last+1,kind:kind,id:id)
        let ticket = Ticket(format:"studiolink.ticket",schemaVersion:1,seq:slot.seq,tool:tool,toolVersion:Studio.version,
                            assetKind:kind,assetId:id,path:slot.file,bytes:payload.count,crc32:crc,
                            formatVersion:major,authority:kind == "terrain_bundle" ? "simulation" : "presentation")
        let expired = index.filter { $0.kind == kind && $0.id == id }.dropLast(31)
        let remove = Set(expired.map(\.seq))
        index.removeAll { remove.contains($0.seq) }
        guard index.count < 4096 else { throw LinkError("This channel is full. Use a new channel.") }
        index.append(slot)
        try Task.checkCancellation()
        // The marker is the transaction boundary. Until it changes the previous queue stays readable.
        let journal = Transaction(proposed:slot,retiring:Array(expired))
        try publish(try encode(journal),as:".transaction",in:folder)
        try publish(payload,as:slot.file,in:folder)
        try publish(try encode(ticket),as:"ticket-\(slot.seq).json",in:folder)
        try Task.checkCancellation()
        try publish(Data(index.map(\.line).joined().utf8),as:"head",in:folder)
        // The send already succeeded. If cleanup fails it is retried under the next writer lock.
        try? recover(folder,index:index)
        return ticket
    }

    public static func status(channel: String, sequence: UInt64, root: URL? = nil) throws -> Acknowledgement? {
        let folder = try directory(channel,root:root)
        guard sequence > 0, try slots(folder).contains(where:{ $0.seq == sequence }) else {
            throw LinkError("Unknown or expired sequence.")
        }
        guard let bytes = try read(folder.appendingPathComponent("ack-\(sequence).json"),limit:2048,absent:true) else { return nil }
        let a = try JSONDecoder().decode(Acknowledgement.self,from:bytes)
        guard a.format == "studiolink.ack", a.schemaVersion == 1, a.seq == sequence,
              a.status == "applied" || a.status == "rejected", a.message.utf8.count <= 256,
              a.message.utf8.allSatisfy({ (32...126).contains($0) }) else { throw LinkError("Invalid acknowledgement.") }
        return a
    }

    public static func run(_ arguments: [String], tool: String? = nil) throws -> String {
        var args = arguments
        guard let command = args.first, ["send","status"].contains(command) else { throw LinkError(verbatim:usage) }
        args.removeFirst()
        var input: URL?
        if command == "send" {
            guard let path = args.first, !path.hasPrefix("--") else { throw LinkError(verbatim:usage) }
            input = URL(fileURLWithPath:path)
            args.removeFirst()
        }
        var options = [String:String](), scatter = false
        while !args.isEmpty {
            let key = args.removeFirst()
            if key == "--scatter", input != nil, !scatter { scatter = true; continue }
            guard key == "--channel" || key == (input == nil ? "--seq" : "--id"), options[key] == nil,
                  let value = args.first, !value.hasPrefix("--") else { throw LinkError(verbatim:usage) }
            options[key] = value
            args.removeFirst()
        }
        guard let channel = options["--channel"] else { throw LinkError(verbatim:usage) }
        if let asset = input {
            let kind = asset.pathExtension == "terrain" ? "terrain_bundle" : asset.pathExtension
            guard let sender = tool ?? formats[kind]?.tool else { throw LinkError("Unsupported asset.") }
            let ticket = try send(asset,channel:channel,id:options["--id"] ?? asset.deletingPathExtension().lastPathComponent,
                                  tool:sender,scatter:scatter)
            if ticket.authority == "simulation" {
                FileHandle.standardError.write(Data("Simulation change. Apply on an authoritative host only.\n".utf8))
            }
            return String(decoding:try encode(ticket),as:UTF8.self)
        }
        guard let value = options["--seq"], let seq = UInt64(value) else { throw LinkError(verbatim:usage) }
        guard let ack = try status(channel:channel,sequence:seq) else { return "pending" }
        return String(decoding:try encode(ack),as:UTF8.self)
    }
}
