//
//  AppBundleFingerprint.swift
//  SideStore
//
//  Created by Magesh K on 14/9/26.
//  Copyright © 2026 SideStore. All rights reserved.
//

import Foundation
import CryptoKit

public enum AppBundleFingerprint {
    public static func compute(for bundleURL: URL) -> String? {
        func merkleNode(for url: URL) -> Data? {
            autoreleasepool {
                guard let contents = try? FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                    options: [.skipsHiddenFiles]
                ) else { return nil }

                var childEntries: [(name: String, hash: Data)] = []

                for itemURL in contents {
                    let name = itemURL.lastPathComponent

                    if name == "__MACOSX" || name == ".DS_Store" ||
                       name == "_CodeSignature" || name == "embedded.mobileprovision" {
                        continue
                    }

                    let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
                    if isDir {
                        if let subfolderHash = merkleNode(for: itemURL) {
                            childEntries.append((name: name, hash: subfolderHash))
                        }
                    } else if name == "Info.plist" {
                        // Identity-bearing file: hash its contents, not
                        // just name+size. Two different apps whose files
                        // happen to share names/sizes (e.g. game exports
                        // with same-sized plists) must not collide into
                        // one cached payload.
                        let contentHash = Self.contentHash(of: itemURL)
                            ?? Data(SHA256.hash(data: "\(name)|unreadable\n".data(using: .utf8)!))
                        var hasher = SHA256()
                        hasher.update(data: "\(name)|plist|".data(using: .utf8)!)
                        hasher.update(data: contentHash)
                        childEntries.append((name: name, hash: Data(hasher.finalize())))
                    } else {
                        let size = (try? itemURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                        let leafHash = SHA256.hash(data: "\(name)|\(size)\n".data(using: .utf8)!)
                        childEntries.append((name: name, hash: Data(leafHash)))
                    }
                }

                childEntries.sort { $0.name < $1.name }

                var nodeHasher = SHA256()
                for child in childEntries {
                    nodeHasher.update(data: child.name.data(using: .utf8)!)
                    nodeHasher.update(data: child.hash)
                }
                return Data(nodeHasher.finalize())
            }
        }

        guard let rootDigest = merkleNode(for: bundleURL) else { return nil }
        // Mix the bundle identifier in explicitly as well, so the
        // signature is bound to the app identity even if every file
        // name/size (and a coincidentally identical plist layout)
        // matches another app.
        var hasher = SHA256()
        hasher.update(data: "bundle|\(bundleIdentifier(of: bundleURL) ?? "")\n".data(using: .utf8)!)
        hasher.update(data: rootDigest)
        return Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    /// CFBundleIdentifier from a bundle's Info.plist, Foundation-only.
    public static func bundleIdentifier(of bundleURL: URL) -> String? {
        let plistURL = bundleURL.appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plistURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = plist as? [String: Any],
              let identifier = dictionary["CFBundleIdentifier"] as? String,
              !identifier.isEmpty
        else { return nil }
        return identifier
    }

    private static func contentHash(of fileURL: URL) -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data?
            do {
                chunk = try autoreleasepool { try handle.read(upToCount: 262_144) }
            } catch {
                return nil
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize())
    }
}
