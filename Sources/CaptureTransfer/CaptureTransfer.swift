import CompanionFormat
import CompanionLink
import Foundation

/// A checked, manifest-only transfer. A capture folder can also contain private
/// scratch files, so never enumerate it to build the outgoing list.
public struct CaptureTransfer: Sendable {
    public static let studio = "neural-light"
    public static let format = CaptureBundle.format
    public static let fileExtension = CaptureBundle.fileExtension
    public static let accepts = [format: fileExtension]

    public let bundle: URL
    public let captureId: String
    public let files: [LinkFile]

    public init(bundle: URL) throws {
        let manifestURL = bundle.appendingPathComponent(CaptureBundle.manifestName)
        let manifest = try CaptureBundle(url: bundle).manifest
        let data = try Data(contentsOf: manifestURL)
        let listing = [LinkFile(path: CaptureBundle.manifestName, bytes: Int64(data.count),
                                sha256: CompanionLink.sha256(data))]
            + manifest.files.map { LinkFile(path: $0.path, bytes: Int64($0.bytes), sha256: $0.sha256) }
        try LinkHeader(bundle: Self.format, token: "", captureId: manifest.captureId, files: listing).validate()
        self.bundle = bundle
        captureId = manifest.captureId
        files = listing
    }

    /// Only an instance from this studio may be remembered as a target.
    public static func pairingCode(_ text: String, now: Date = Date()) throws -> PairingCode {
        let code = try PairingCode.decode(Data(text.utf8))
        try code.validate(now: now)
        guard code.studio == studio, let instance = code.instance, UUID(uuidString: instance) != nil else {
            throw LinkError("Choose File → Pair iPhone in Neural Light Studio and scan the code shown there.")
        }
        return code
    }

    /// Check the offer against the studio manifest before showing a receipt.
    public func verify(_ offer: LinkOffer) throws {
        guard offer.kind == .bundle, offer.format == Self.format, offer.captureId == captureId,
              offer.files.sorted(by: { $0.path < $1.path }) == files.sorted(by: { $0.path < $1.path }) else {
            throw LinkError("The capture manifest does not match the transfer request.")
        }
    }
}
