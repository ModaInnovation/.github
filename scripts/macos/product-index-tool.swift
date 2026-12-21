import CryptoKit
import Darwin
import Foundation

// Standalone zero-dependency Swift CLI for Moda Hub product-index.json.
// 100% byte-compatible with ModaKit's SignedProductIndexEnvelope & ProductIndexVerifier.

enum Proto {
    static let schemaVersion = "1.0"
    static let majorVersion = 1

    static func encoder(pretty: Bool = false) -> JSONEncoder {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601
        e.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted] : [.sortedKeys]; return e
    }
    static func decoder() -> JSONDecoder { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }
    static func validateSchema(_ raw: String, exact: Bool = false) throws {
        let p = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard p.count == 2, let maj = Int(p[0]), let min = Int(p[1]), maj >= 0, min >= 0 else { throw ToolError.msg("malformed schemaVersion: \(raw)") }
        if exact {
            guard raw == schemaVersion else { throw ToolError.msg("unsupported schemaVersion for write: \(raw) (only \(schemaVersion) is writable)") }
        } else {
            guard maj == majorVersion else { throw ToolError.msg("incompatible schemaVersion: \(raw) (expected major \(majorVersion))") }
        }
    }
    static func signedMessage(payload: Data, schemaVersion: String, keyId: String) -> Data {
        var m = Data("ModaReleaseProtocol|".utf8)
        m.append(Data(schemaVersion.utf8)); m.append(0); m.append(Data(keyId.utf8)); m.append(0); m.append(payload); return m
    }
}

struct SignedProductIndexEnvelope: Codable { let schemaVersion, keyId: String; let payload: Data; let signature: String }
struct ProductDescriptor: Codable {
    let schemaVersion, productId, bundleId, displayName, summary: String
    let supportedArchitectures: [String]; let availability: String; let unavailableReason: String?
    let iconURL, websiteURL: URL?; let minimumMacOS: String?; let releaseChannel: String
}
struct Artifact: Codable { let schemaVersion, id, kind: String; let url: URL; let sha256: String; let sizeInBytes: Int64; let architecture, signatureStatus: String }
struct ReleaseManifest: Codable { let schemaVersion, id, productId, version, build: String; let publishedAt: Date; let releaseNotes, minimumMacOS: String?; let artifacts: [Artifact] }
struct EntitlementSnapshot: Codable { let schemaVersion, id, productId, status, source: String; let featureIds: [String]; let capturedAt: Date; let expiresAt: Date? }
struct SigningKeyRecord: Codable { let keyId: String?; let privateKeyBase64: String; let publicKeyBase64: String? }
struct ResultSummary: Encodable { let keyId: String; let sequence: UInt64; let generatedAt: String; let productsCount, releasesCount: Int }
enum ToolError: Error, CustomStringConvertible {
    case msg(String)
    case assertionMismatch(String)
    var description: String { switch self { case .msg(let s), .assertionMismatch(let s): return s } }
}

struct ProductIndexDocument: Codable {
    let schemaVersion: String
    let sequence: UInt64
    let generatedAt: Date
    let products: [ProductDescriptor]
    let releases: [ReleaseManifest]
    let entitlements: [EntitlementSnapshot]

    init(schemaVersion: String, sequence: UInt64, generatedAt: Date, products: [ProductDescriptor], releases: [ReleaseManifest], entitlements: [EntitlementSnapshot]) {
        self.schemaVersion = schemaVersion; self.sequence = sequence; self.generatedAt = generatedAt
        self.products = products; self.releases = releases; self.entitlements = entitlements
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decode(String.self, forKey: .schemaVersion)
        sequence = try c.decodeIfPresent(UInt64.self, forKey: .sequence) ?? 0
        generatedAt = try c.decode(Date.self, forKey: .generatedAt)
        products = try c.decode([ProductDescriptor].self, forKey: .products)
        releases = try c.decode([ReleaseManifest].self, forKey: .releases)
        entitlements = try c.decodeIfPresent([EntitlementSnapshot].self, forKey: .entitlements) ?? []
    }
}

struct UpdateEntry: Decodable {
    let productId: String
    let bundleId, displayName, summary, websiteURL, iconURL, releaseChannel: String?
    let availability, unavailableReason, minimumMacOS, architecture: String?
    let version, build, publishedAt, releaseNotes: String?
    let artifactKind, artifactUrl, sha256, signatureStatus: String?
    let sizeInBytes: Int64?
}

let validSigStatuses: Set<String> = ["selfSigned", "developerID", "appStore", "unsigned", "invalid", "unknown"]
let validKinds: Set<String> = ["dmg", "zip", "appArchive", "sparkleArchive", "other"]
let validAvail: Set<String> = ["available", "unavailable"]

func nonEmpty(_ s: String?) -> String? {
    guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
    return t
}

func normalizeArch(_ raw: String) -> String {
    switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "arm64", "aarch64": return "arm64"
    case "x86_64", "x86-64", "x64": return "x86_64"
    case "universal", "fat": return "universal"
    default: return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

func parseISO8601(_ raw: String) throws -> Date {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let d = f.date(from: raw) { return d }
    f.formatOptions = [.withInternetDateTime]
    if let d = f.date(from: raw) { return d }
    throw ToolError.msg("invalid ISO-8601 timestamp: \(raw)")
}

func formatISO8601(_ d: Date) -> String {
    let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f.string(from: d)
}

func parseHTTPS(_ raw: String, _ field: String) throws -> URL {
    guard let u = URL(string: raw), u.scheme?.lowercased() == "https", let h = u.host, !h.isEmpty else {
        throw ToolError.msg("\(field) must be a valid https:// URL: \(raw)")
    }
    return u
}

func validateMinMacOS(_ raw: String) throws -> String {
    let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
    guard (2...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ ("0"..."9").contains($0) }) }) else {
        throw ToolError.msg("invalid minimumMacOS (expected X.Y or X.Y.Z): \(raw)")
    }
    return raw
}

func parsePublicKey(_ base64: String, label: String) throws -> Curve25519.Signing.PublicKey {
    guard let raw = Data(base64Encoded: base64), raw.count == 32 else { throw ToolError.msg("invalid \(label)") }
    return try Curve25519.Signing.PublicKey(rawRepresentation: raw)
}

func writeAtomic(_ data: Data, to url: URL, mode: mode_t) throws {
    let dir = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).tmp.\(UUID().uuidString)")
    let fd = Darwin.open(tmp.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, mode)
    guard fd >= 0 else { throw ToolError.msg("failed to create temp file: \(String(cString: strerror(errno)))") }
    var committed = false
    defer { if !committed { _ = Darwin.unlink(tmp.path) } }
    guard Darwin.fchmod(fd, mode) == 0 else {
        _ = Darwin.close(fd); throw ToolError.msg("fchmod failed: \(String(cString: strerror(errno)))")
    }
    let writeErr: Int32 = data.withUnsafeBytes { buf in
        guard let base = buf.baseAddress else { return 0 }
        var written = 0
        while written < data.count {
            let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
            if n < 0 { if errno == EINTR { continue }; return errno }
            written += n
        }
        return 0
    }
    let closeRC = Darwin.close(fd)
    guard writeErr == 0 && closeRC == 0 else { throw ToolError.msg("failed to write file") }
    guard Darwin.rename(tmp.path, url.path) == 0 else { throw ToolError.msg("failed to rename temp file: \(String(cString: strerror(errno)))") }
    committed = true
}

func loadPrivateKey(filePath: String?, envVar: String, requestedKeyId: String?) throws -> (Curve25519.Signing.PrivateKey, String) {
    let rawText: String
    if let filePath {
        guard let d = FileManager.default.contents(atPath: filePath), let t = String(data: d, encoding: .utf8) else {
            throw ToolError.msg("failed to read signing key file")
        }
        rawText = t.trimmingCharacters(in: .whitespacesAndNewlines)
    } else if let e = ProcessInfo.processInfo.environment[envVar] {
        rawText = e.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
        throw ToolError.msg("missing signing key (provide --signing-key-file or \(envVar))")
    }
    guard !rawText.isEmpty else { throw ToolError.msg("signing key is empty") }

    var b64 = rawText; var expectedPub: String?; var fileKeyId: String?
    if rawText.hasPrefix("{") {
        guard let jd = rawText.data(using: .utf8), let rec = try? JSONDecoder().decode(SigningKeyRecord.self, from: jd) else {
            throw ToolError.msg("invalid signing key JSON (expected privateKeyBase64)")
        }
        b64 = rec.privateKeyBase64.trimmingCharacters(in: .whitespacesAndNewlines)
        expectedPub = nonEmpty(rec.publicKeyBase64); fileKeyId = nonEmpty(rec.keyId)
    }
    guard let seed = Data(base64Encoded: b64), seed.count == 32 else { throw ToolError.msg("Ed25519 private key must decode to 32 raw bytes") }
    let key = try Curve25519.Signing.PrivateKey(rawRepresentation: seed)
    if let ep = expectedPub, key.publicKey.rawRepresentation.base64EncodedString() != ep { throw ToolError.msg("publicKeyBase64 does not match privateKeyBase64") }
    if let req = nonEmpty(requestedKeyId), let fk = fileKeyId, req != fk { throw ToolError.msg("keyId mismatch between flag (\(req)) and key JSON (\(fk))") }
    return (key, nonEmpty(requestedKeyId) ?? fileKeyId ?? "moda-hub-v1")
}

func verifyAndDecode(_ data: Data, publicKey: Curve25519.Signing.PublicKey, expectedKeyId: String?, exactSchema: Bool = false) throws -> (SignedProductIndexEnvelope, ProductIndexDocument) {
    let dec = Proto.decoder()
    let env = try dec.decode(SignedProductIndexEnvelope.self, from: data)
    try Proto.validateSchema(env.schemaVersion, exact: exactSchema)
    if let ek = expectedKeyId, env.keyId != ek {
        throw ToolError.msg("keyId mismatch: expected \(ek), got \(env.keyId)")
    }
    guard let sig = Data(base64Encoded: env.signature),
          publicKey.isValidSignature(sig, for: Proto.signedMessage(payload: env.payload, schemaVersion: env.schemaVersion, keyId: env.keyId)) else {
        throw ToolError.msg("Ed25519 signature invalid for keyId=\(env.keyId)")
    }
    let doc = try dec.decode(ProductIndexDocument.self, from: env.payload)
    guard env.schemaVersion == doc.schemaVersion else {
        throw ToolError.msg("schemaVersion mismatch (envelope=\(env.schemaVersion), document=\(doc.schemaVersion))")
    }
    try Proto.validateSchema(doc.schemaVersion, exact: exactSchema)
    for p in doc.products { try Proto.validateSchema(p.schemaVersion, exact: exactSchema) }
    for r in doc.releases { try Proto.validateSchema(r.schemaVersion, exact: exactSchema); for a in r.artifacts { try Proto.validateSchema(a.schemaVersion, exact: exactSchema) } }
    for e in doc.entitlements { try Proto.validateSchema(e.schemaVersion, exact: exactSchema) }
    return (env, doc)
}

func signDocument(_ doc: ProductIndexDocument, keyId: String, key: Curve25519.Signing.PrivateKey) throws -> SignedProductIndexEnvelope {
    let payload = try Proto.encoder(pretty: false).encode(doc)
    let sig = try key.signature(for: Proto.signedMessage(payload: payload, schemaVersion: doc.schemaVersion, keyId: keyId)).base64EncodedString()
    return SignedProductIndexEnvelope(schemaVersion: doc.schemaVersion, keyId: keyId, payload: payload, signature: sig)
}

func assertUpdatesPresent(_ entries: [UpdateEntry], in doc: ProductIndexDocument) throws {
    for e in entries {
        guard let pid = nonEmpty(e.productId) else { throw ToolError.msg("assert-updates entry missing productId") }
        guard let prod = doc.products.first(where: { $0.productId == pid }) else {
            throw ToolError.assertionMismatch("missing product \(pid) in read-back index")
        }
        if let bid = nonEmpty(e.bundleId), prod.bundleId != bid {
            throw ToolError.assertionMismatch("bundleId mismatch for \(pid) in read-back index")
        }
        if nonEmpty(e.version) != nil || nonEmpty(e.artifactUrl) != nil {
            guard let ver = nonEmpty(e.version), let bld = nonEmpty(e.build),
                  let rawUrl = nonEmpty(e.artifactUrl), let sha = nonEmpty(e.sha256)?.lowercased() else {
                throw ToolError.msg("assert-updates release entry incomplete for \(pid)")
            }
            let expectedURL = try parseHTTPS(rawUrl, "artifactUrl").absoluteString
            let arch = nonEmpty(e.architecture).map(normalizeArch) ?? "arm64"
            let kind = nonEmpty(e.artifactKind) ?? "dmg"
            let matched = doc.releases.contains { r in
                r.productId == pid && r.version == ver && r.build == bld && r.artifacts.contains { a in
                    a.url.absoluteString == expectedURL && a.sha256.lowercased() == sha && a.architecture == arch && a.kind == kind &&
                    (e.sizeInBytes == nil || a.sizeInBytes == e.sizeInBytes)
                }
            }
            guard matched else { throw ToolError.assertionMismatch("missing release \(pid)@\(ver) (\(bld)) in read-back index") }
        }
    }
}

func applyUpdates(to existing: ProductIndexDocument, entries: [UpdateEntry], generatedAt: Date) throws -> ProductIndexDocument {
    guard !entries.isEmpty else { throw ToolError.msg("updates list cannot be empty") }
    var products = existing.products, releases = existing.releases

    for e in entries {
        guard let pid = nonEmpty(e.productId) else { throw ToolError.msg("productId is required") }
        let arch = nonEmpty(e.architecture).map(normalizeArch)
        let web = try nonEmpty(e.websiteURL).map { try parseHTTPS($0, "websiteURL") }
        let icon = try nonEmpty(e.iconURL).map { try parseHTTPS($0, "iconURL") }
        let minOS = try nonEmpty(e.minimumMacOS).map(validateMinMacOS)
        if let av = nonEmpty(e.availability), !validAvail.contains(av) { throw ToolError.msg("invalid availability: \(av)") }

        if let i = products.firstIndex(where: { $0.productId == pid }) {
            let c = products[i]
            var archs = c.supportedArchitectures
            if let a = arch, !archs.contains(a) { archs.append(a) }
            if archs.isEmpty { archs = ["arm64"] }
            let av = nonEmpty(e.availability) ?? c.availability
            let reason = av == "available" ? nil : (e.unavailableReason != nil ? nonEmpty(e.unavailableReason) : c.unavailableReason)
            products[i] = ProductDescriptor(
                schemaVersion: Proto.schemaVersion, productId: c.productId,
                bundleId: nonEmpty(e.bundleId) ?? c.bundleId, displayName: nonEmpty(e.displayName) ?? c.displayName,
                summary: nonEmpty(e.summary) ?? c.summary, supportedArchitectures: archs,
                availability: av, unavailableReason: reason, iconURL: icon ?? c.iconURL,
                websiteURL: web ?? c.websiteURL, minimumMacOS: minOS ?? c.minimumMacOS,
                releaseChannel: nonEmpty(e.releaseChannel) ?? c.releaseChannel)
        } else {
            guard let bid = nonEmpty(e.bundleId) else { throw ToolError.msg("new product \(pid) requires bundleId") }
            guard let name = nonEmpty(e.displayName) else { throw ToolError.msg("new product \(pid) requires displayName") }
            let av = nonEmpty(e.availability) ?? "available"
            products.append(ProductDescriptor(
                schemaVersion: Proto.schemaVersion, productId: pid, bundleId: bid, displayName: name,
                summary: nonEmpty(e.summary) ?? "", supportedArchitectures: [arch ?? "arm64"],
                availability: av, unavailableReason: av == "available" ? nil : nonEmpty(e.unavailableReason),
                iconURL: icon, websiteURL: web, minimumMacOS: minOS,
                releaseChannel: nonEmpty(e.releaseChannel) ?? "stable"))
        }

        if nonEmpty(e.version) != nil || nonEmpty(e.artifactUrl) != nil {
            guard let ver = nonEmpty(e.version) else { throw ToolError.msg("release for \(pid) requires version") }
            guard let bld = nonEmpty(e.build) else { throw ToolError.msg("release for \(pid) \(ver) requires build") }
            guard let rawUrl = nonEmpty(e.artifactUrl) else { throw ToolError.msg("release for \(pid) \(ver) requires artifactUrl") }
            let url = try parseHTTPS(rawUrl, "artifactUrl")
            guard let sha = nonEmpty(e.sha256)?.lowercased(), sha.count == 64,
                  sha.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
                throw ToolError.msg("release for \(pid) \(ver) requires 64-char hex sha256")
            }
            guard let size = e.sizeInBytes, size > 0 else { throw ToolError.msg("release for \(pid) \(ver) requires positive sizeInBytes") }
            let kind = nonEmpty(e.artifactKind) ?? "dmg"
            guard validKinds.contains(kind) else { throw ToolError.msg("invalid artifactKind: \(kind)") }
            let sig = nonEmpty(e.signatureStatus) ?? "selfSigned"
            guard validSigStatuses.contains(sig) else { throw ToolError.msg("invalid signatureStatus: \(sig)") }
            let rArch = arch ?? "arm64"
            let pubAt = try nonEmpty(e.publishedAt).map(parseISO8601) ?? generatedAt
            let rid = "\(pid)-\(ver)", aid = "\(pid)-\(ver)-\(rArch)-\(kind)"
            let art = Artifact(schemaVersion: Proto.schemaVersion, id: aid, kind: kind, url: url, sha256: sha, sizeInBytes: size, architecture: rArch, signatureStatus: sig)

            if let ri = releases.firstIndex(where: { $0.id == rid || ($0.productId == pid && $0.version == ver) }) {
                let c = releases[ri]; var arts = c.artifacts
                if let ai = arts.firstIndex(where: { $0.id == aid || ($0.architecture == rArch && $0.kind == kind) }) { arts[ai] = art } else { arts.append(art) }
                releases[ri] = ReleaseManifest(schemaVersion: Proto.schemaVersion, id: rid, productId: pid, version: ver, build: bld,
                                               publishedAt: pubAt, releaseNotes: nonEmpty(e.releaseNotes) ?? c.releaseNotes,
                                               minimumMacOS: minOS ?? c.minimumMacOS, artifacts: arts)
            } else {
                let rel = ReleaseManifest(schemaVersion: Proto.schemaVersion, id: rid, productId: pid, version: ver, build: bld,
                                          publishedAt: pubAt, releaseNotes: nonEmpty(e.releaseNotes), minimumMacOS: minOS, artifacts: [art])
                if let fi = releases.firstIndex(where: { $0.productId == pid }) { releases.insert(rel, at: fi) } else { releases.append(rel) }
            }
        }
    }

    guard existing.sequence < UInt64.max else { throw ToolError.msg("sequence overflow") }
    return ProductIndexDocument(schemaVersion: Proto.schemaVersion, sequence: existing.sequence + 1,
                                generatedAt: generatedAt, products: products, releases: releases, entitlements: existing.entitlements)
}

func parseFlags(_ args: [String]) throws -> [String: String] {
    var out: [String: String] = [:]; var i = 0
    while i < args.count {
        guard args[i].hasPrefix("--"), i + 1 < args.count else { throw ToolError.msg("invalid argument: \(args[i])") }
        out[args[i]] = args[i + 1]; i += 2
    }
    return out
}

func emitSummary(keyId: String, doc: ProductIndexDocument) throws {
    let s = ResultSummary(keyId: keyId, sequence: doc.sequence, generatedAt: formatISO8601(doc.generatedAt),
                          productsCount: doc.products.count, releasesCount: doc.releases.count)
    FileHandle.standardOutput.write(try Proto.encoder().encode(s) + Data([0x0A]))
}

@main
struct ProductIndexTool {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        do {
            guard let cmd = args.first else { throw ToolError.msg("usage: product-index-tool <update|verify|keygen> [options]") }
            let f = try parseFlags(Array(args.dropFirst()))
            switch cmd {
            case "keygen":
                let priv = Curve25519.Signing.PrivateKey()
                let rec = SigningKeyRecord(keyId: nonEmpty(f["--key-id"]) ?? "moda-hub-v1",
                                           privateKeyBase64: priv.rawRepresentation.base64EncodedString(),
                                           publicKeyBase64: priv.publicKey.rawRepresentation.base64EncodedString())
                let d = try Proto.encoder(pretty: true).encode(rec) + Data([0x0A])
                if let out = f["--output"] { try writeAtomic(d, to: URL(fileURLWithPath: out), mode: 0o600) } else { FileHandle.standardOutput.write(d) }
            case "verify":
                guard let inp = f["--input"] else { throw ToolError.msg("verify requires --input") }
                let pub: Curve25519.Signing.PublicKey; let kid: String?
                if let pb = nonEmpty(f["--public-key-base64"]) {
                    pub = try parsePublicKey(pb, label: "--public-key-base64"); kid = nonEmpty(f["--key-id"])
                } else {
                    let (priv, rk) = try loadPrivateKey(filePath: f["--signing-key-file"], envVar: nonEmpty(f["--signing-key-env"]) ?? "MODA_PRODUCT_INDEX_SIGNING_KEY", requestedKeyId: f["--key-id"])
                    pub = priv.publicKey; kid = rk
                }
                let (env, doc) = try verifyAndDecode(try Data(contentsOf: URL(fileURLWithPath: inp)), publicKey: pub, expectedKeyId: kid, exactSchema: false)
                if let rawSeq = nonEmpty(f["--expected-sequence"]) {
                    guard let seq = UInt64(rawSeq), doc.sequence == seq else { throw ToolError.msg("sequence mismatch (expected \(rawSeq), got \(doc.sequence))") }
                }
                if let rawMin = nonEmpty(f["--min-sequence"]) {
                    guard let minSeq = UInt64(rawMin), doc.sequence >= minSeq else { throw ToolError.msg("sequence \(doc.sequence) below min-sequence \(rawMin)") }
                }
                if let assertPath = nonEmpty(f["--assert-updates-json"]) {
                    let expected = try JSONDecoder().decode([UpdateEntry].self, from: try Data(contentsOf: URL(fileURLWithPath: assertPath)))
                    try assertUpdatesPresent(expected, in: doc)
                }
                try emitSummary(keyId: env.keyId, doc: doc)
            case "update":
                guard let inp = f["--input"], let upd = f["--updates-json"], let out = f["--output"] else {
                    throw ToolError.msg("update requires --input, --updates-json, --output")
                }
                let (priv, kid) = try loadPrivateKey(filePath: f["--signing-key-file"], envVar: nonEmpty(f["--signing-key-env"]) ?? "MODA_PRODUCT_INDEX_SIGNING_KEY", requestedKeyId: f["--key-id"])
                let verifyPub: Curve25519.Signing.PublicKey; let verifyKeyId: String?
                if let prevPub = nonEmpty(f["--previous-public-key-base64"]) {
                    verifyPub = try parsePublicKey(prevPub, label: "--previous-public-key-base64")
                    verifyKeyId = nonEmpty(f["--previous-key-id"])
                } else {
                    guard nonEmpty(f["--previous-key-id"]) == nil else { throw ToolError.msg("--previous-key-id requires --previous-public-key-base64") }
                    verifyPub = priv.publicKey; verifyKeyId = kid
                }
                let (_, existing) = try verifyAndDecode(try Data(contentsOf: URL(fileURLWithPath: inp)), publicKey: verifyPub, expectedKeyId: verifyKeyId, exactSchema: true)
                let entries = try JSONDecoder().decode([UpdateEntry].self, from: try Data(contentsOf: URL(fileURLWithPath: upd)))
                let genAt = try nonEmpty(f["--generated-at"]).map(parseISO8601) ?? Date()
                let updated = try applyUpdates(to: existing, entries: entries, generatedAt: genAt)
                let encoded = try Proto.encoder(pretty: true).encode(try signDocument(updated, keyId: kid, key: priv)) + Data([0x0A])
                let (_, verified) = try verifyAndDecode(encoded, publicKey: priv.publicKey, expectedKeyId: kid, exactSchema: true)
                guard verified.sequence == existing.sequence + 1 else { throw ToolError.msg("self-verification sequence check failed") }
                try writeAtomic(encoded, to: URL(fileURLWithPath: out), mode: 0o644)
                try emitSummary(keyId: kid, doc: verified)
            default:
                throw ToolError.msg("unknown command: \(cmd)")
            }
        } catch let err as ToolError {
            FileHandle.standardError.write(Data("error: \(err)\n".utf8))
            if case .assertionMismatch = err { exit(42) }
            exit(1)
        } catch {
            FileHandle.standardError.write(Data("error: \(error)\n".utf8))
            exit(1)
        }
    }
}
