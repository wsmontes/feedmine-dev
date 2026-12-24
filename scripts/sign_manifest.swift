#!/usr/bin/env swift

import CryptoKit
import Foundation
import Security

// MARK: - Types

struct UnsignedManifest: Codable {
    let schemaVersion: Int
    let revision: Int
    let generatedAt: String
    let sourceCount: Int
    let fileCount: Int
    let files: [CatalogFile]

    struct CatalogFile: Codable {
        let path: String
        let sha256: String
        let bytes: Int
    }
}

struct SignedManifest: Codable {
    let schemaVersion: Int
    let revision: Int
    let generatedAt: String
    let sourceCount: Int
    let fileCount: Int
    let files: [CatalogFile]
    let signature: String

    struct CatalogFile: Codable {
        let path: String
        let sha256: String
        let bytes: Int
    }
}

// MARK: - Helpers

/// Canonical form of the signed payload: compact JSON with lexicographically
/// sorted keys and unescaped slashes. Signing and verification must use exactly
/// these bytes — the same encoder on the same `UnsignedManifest` shape — or a
/// valid signature can be rejected in another process or build. Any other
/// verifier (the app's CatalogUpdateService) must reproduce this canonical form.
let canonicalEncoder: JSONEncoder = {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return encoder
}()

func printUsage() {
    let name = (CommandLine.arguments.first as NSString?)?.lastPathComponent ?? "sign_manifest.swift"
    print("Usage:")
    print("  \(name) --create-key                         Create the key in this Mac's keychain; prints the public half")
    print("  \(name) --public-key                         Print the public half of the key in the keychain")
    print("  \(name) --sign <manifest.json> [-]            Sign with the key in the keychain, or with a hex key read from stdin")
    print("  \(name) --verify <manifest.json> <public.hex>  Verify a signed manifest")
}

/// The private half lives in this Mac's keychain and is never printed, written to a file or passed as an argument.
enum KeychainKey {
    private static let item: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "Feedmine catalogue signing key",
        kSecAttrAccount as String: "feedmine-catalogue",
    ]

    static func read() throws -> Curve25519.Signing.PrivateKey? {
        var query = item
        query[kSecReturnData as String] = true
        var found: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &found)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = found as? Data else { throw AppError.keychain(status) }
        return try Curve25519.Signing.PrivateKey(rawRepresentation: data)
    }

    /// Never replaces a key: every app already out there trusts only the one it was built with.
    static func create() throws -> Curve25519.Signing.PrivateKey {
        guard try read() == nil else { throw AppError.keyExists }
        let key = Curve25519.Signing.PrivateKey()
        var query = item
        query[kSecValueData as String] = key.rawRepresentation
        let status = SecItemAdd(query as CFDictionary, nil)
        guard status == errSecSuccess else { throw AppError.keychain(status) }
        return key
    }
}

func signManifest(_ url: URL, fromStandardInput: Bool) throws {
    let privateKey: Curve25519.Signing.PrivateKey
    if fromStandardInput {
        guard let hex = readLine(strippingNewline: true), let data = Data(hexString: hex) else {
            throw AppError.invalidHex("private key")
        }
        privateKey = try Curve25519.Signing.PrivateKey(rawRepresentation: data)
    } else {
        guard let stored = try KeychainKey.read() else { throw AppError.noKey }
        privateKey = stored
    }

    let data = try Data(contentsOf: url)
    let unsigned = try JSONDecoder().decode(UnsignedManifest.self, from: data)

    // Sign the unsigned payload (excludes signature field)
    let payload = try canonicalEncoder.encode(unsigned)
    let signature = try privateKey.signature(for: payload)
    // Self-check: the canonical bytes must verify with the matching public key,
    // otherwise the manifest is signed over a payload nobody can reproduce.
    guard privateKey.publicKey.isValidSignature(signature, for: payload) else {
        throw AppError.verificationFailed("self-check failed for the canonical payload")
    }

    let signed = SignedManifest(
        schemaVersion: unsigned.schemaVersion,
        revision: unsigned.revision,
        generatedAt: unsigned.generatedAt,
        sourceCount: unsigned.sourceCount,
        fileCount: unsigned.fileCount,
        files: unsigned.files.map {
            SignedManifest.CatalogFile(path: $0.path, sha256: $0.sha256, bytes: $0.bytes)
        },
        signature: signature.hexString
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    let signedJSON = try encoder.encode(signed)
    print(String(data: signedJSON, encoding: .utf8)!)
}

func verifyManifest(_ url: URL, publicKeyHex: String) throws {
    guard let publicKeyData = Data(hexString: publicKeyHex) else {
        throw AppError.invalidHex("public key")
    }
    let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)

    let data = try Data(contentsOf: url)
    let signed = try JSONDecoder().decode(SignedManifest.self, from: data)

    guard signed.signature.count == 128 else {
        throw AppError.verificationFailed("missing or invalid signature")
    }
    guard let sigData = Data(hexString: signed.signature) else {
        throw AppError.verificationFailed("invalid signature hex")
    }

    // Re-encode unsigned fields for verification
    let unsigned = UnsignedManifest(
        schemaVersion: signed.schemaVersion,
        revision: signed.revision,
        generatedAt: signed.generatedAt,
        sourceCount: signed.sourceCount,
        fileCount: signed.fileCount,
        files: signed.files.map {
            UnsignedManifest.CatalogFile(path: $0.path, sha256: $0.sha256, bytes: $0.bytes)
        }
    )
    let payload = try canonicalEncoder.encode(unsigned)

    guard publicKey.isValidSignature(sigData, for: payload) else {
        throw AppError.verificationFailed("signature is INVALID — manifest may be tampered")
    }
    print("✅ Signature valid — manifest is authentic.")
}

// MARK: - Data helpers

extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2) else { return nil }
        let chars = Array(hexString)
        var bytes = Data(capacity: hexString.count / 2)
        for i in stride(from: 0, to: chars.count, by: 2) {
            guard let hi = chars[i].hexDigitValue, let lo = chars[i + 1].hexDigitValue else {
                return nil
            }
            bytes.append(UInt8(hi << 4 | lo))
        }
        self = bytes
    }

    var hexString: String {
        map { String(format: "%02x", $0) }.joined()
    }
}

enum AppError: LocalizedError {
    case invalidHex(String)
    case verificationFailed(String)
    case keychain(OSStatus)
    case keyExists
    case noKey

    var errorDescription: String? {
        switch self {
        case .invalidHex(let what): return "Invalid hex string: \(what)"
        case .verificationFailed(let reason): return "Verification failed: \(reason)"
        case .keychain(let status):
            return "Keychain: \(SecCopyErrorMessageString(status, nil) as String? ?? String(status))"
        case .keyExists: return "The keychain already holds the key; it was left as it is."
        case .noKey: return "The keychain holds no key: run --create-key."
        }
    }
}

// MARK: - Entry point

let args = CommandLine.arguments
guard args.count >= 2 else { printUsage(); exit(1) }

do {
    switch args[1] {
    case "--create-key":
        print(try KeychainKey.create().publicKey.rawRepresentation.hexString)

    case "--public-key":
        guard let key = try KeychainKey.read() else { throw AppError.noKey }
        print(key.publicKey.rawRepresentation.hexString)

    case "--sign":
        guard args.count == 3 || (args.count == 4 && args[3] == "-") else { printUsage(); exit(1) }
        try signManifest(URL(fileURLWithPath: args[2]), fromStandardInput: args.count == 4)

    case "--verify":
        guard args.count == 4 else { printUsage(); exit(1) }
        try verifyManifest(URL(fileURLWithPath: args[2]), publicKeyHex: args[3])

    default:
        printUsage()
        exit(1)
    }
} catch {
    print("Error: \(error.localizedDescription)")
    exit(1)
}
