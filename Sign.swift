import Foundation
import CryptoKit

// swift Sign.swift private-key-path [version build package.dmg]
// swift Sign.swift private-key-path --notes ReleaseNotes.json build
struct Release: Decodable {
    let version: String
    let title: String
    let changes: [String]
}

struct LatestRelease: Decodable {
    let first: Release

    init(from decoder: Decoder) throws {
        var entries = try decoder.unkeyedContainer()
        guard !entries.isAtEnd else { throw SigningError.emptyNotes }
        first = try entries.decode(Release.self)
    }
}

struct SignedNotes: Encodable {
    let version: String
    let build: Int
    let title: String
    let changes: [String]
}

func notesPayload(file: URL, build: String) throws -> Data {
    guard let number = Int(build), number > 0 else {
        throw SigningError.invalidBuild
    }
    let first = try JSONDecoder().decode(LatestRelease.self, from: Data(contentsOf: file)).first
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(SignedNotes(version: first.version, build: number,
                                          title: first.title, changes: first.changes))
}

enum SigningError: Error { case invalidArguments, invalidBuild, emptyNotes }

let args = CommandLine.arguments
guard args.count == 2 || args.count == 5 else { throw SigningError.invalidArguments }
let path = args[1]
let key: Curve25519.Signing.PrivateKey
if args.count == 2 {
    key = Curve25519.Signing.PrivateKey()
    try key.rawRepresentation.write(to: URL(fileURLWithPath:path), options:.withoutOverwriting)
    try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:path)
    print(key.publicKey.rawRepresentation.base64EncodedString())
} else {
    let payload: Data
    if args[2] == "--notes" {
        payload = try notesPayload(file: URL(fileURLWithPath: args[3]), build: args[4])
    } else {
        let file = URL(fileURLWithPath:args[4])
        let bytes = try Data(contentsOf:file,options:.mappedIfSafe)
        let fields = [file.lastPathComponent,args[2],args[3],String(bytes.count),Data(SHA256.hash(data:bytes)).base64EncodedString()]
        payload = Data(fields.joined(separator:"\n").utf8)
    }
    key = try .init(rawRepresentation: Data(contentsOf:URL(fileURLWithPath:path)))
    let signature = try key.signature(for:payload)
    print(payload.base64EncodedString()+"."+signature.base64EncodedString())
}
