import AtlasCore
import Foundation
import NeutrinoCrypto
import XCTest
@testable import AtlasDrive

/// A new page is sealed to everyone its folder names: a folder link, a personal access token's
/// agent, a shared folder's owner (neutrino#363).
final class FolderRecipientsTests: XCTestCase {
    private struct Token: AccessTokenSource {
        func accessToken(forceRefresh: Bool) async throws -> String { "token" }
    }

    private final class Server: URLProtocol {
        static var answer: (String) -> (Int, String) = { _ in (404, "") }
        static var bodies: [String: Data] = [:]

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func stopLoading() {}
        override func startLoading() {
            let path = request.url!.path
            if let stream = request.httpBodyStream {
                stream.open()
                var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                while case let n = stream.read(&buffer, maxLength: buffer.count), n > 0 { data.append(buffer, count: n) }
                Self.bodies[path] = data
            }
            let (status, body) = Self.answer(path)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    private func keyPair(version: Int = 1) -> KeyringEntry {
        let secret = (0..<32).map { _ in UInt8.random(in: 0...255) }
        return KeyringEntry(version: version, publicKey: KeyringCoder.publicKey(fromSecret: secret)!, secretKey: secret, createdAt: "", retiredAt: nil)
    }

    private func remote() -> DriveVaultRemote {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Server.self]
        return DriveVaultRemote(baseURL: URL(string: "https://drive.test/")!, vaultFolderID: "vault",
                                keys: Keyring(userId: "u1", entries: [keyPair()]), tokens: Token(), session: URLSession(configuration: config))
    }

    override func setUp() async throws {
        await FolderKeyRecipients.clearCache()
        Server.bodies = [:]
    }

    private let created = #"{"id":"page-1","name":"Plan.md","folderId":"vault","contentVersion":1}"#

    func testAFoldersRecipientsCanOpenANewPage() async throws {
        let agent = keyPair()
        let recipients = "{\"recipients\":[{\"recipientId\":\"pat:t1\",\"kind\":\"agent\",\"publicKey\":\"\(Base64URL.encode(agent.publicKey))\",\"keyVersion\":1}]}"
        let created = created
        Server.answer = { path in
            if path.hasSuffix("/folders/vault/key-recipients") { return (200, recipients) }
            return (200, path.hasSuffix("/files/upload") ? created : "{}")
        }

        _ = try await remote().create(at: "Plan.md", data: Data("# Plan".utf8))

        let share = try XCTUnwrap(Server.bodies["/api/v1/drive/files/page-1/key/share"])
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: share) as? [String: Any])
        XCTAssertEqual(sent["recipientId"] as? String, "pat:t1")
        let dek = try DriveFileCrypto.openDEK(try XCTUnwrap(sent["encryptedFileKey"] as? String), publicKey: agent.publicKey, secretKey: agent.secretKey)
        let upload = try XCTUnwrap(Server.bodies["/api/v1/drive/files/upload"])
        let start = try XCTUnwrap(upload.range(of: Data(DriveFileCrypto.neb1Magic)))
        let end = try XCTUnwrap(upload.range(of: Data("\r\n--".utf8), options: .backwards))
        XCTAssertEqual(try DriveFileCrypto.decrypt(upload.subdata(in: start.lowerBound..<end.lowerBound), dek: dek, chunkSize: nil), Data("# Plan".utf8))
    }

    /// The page is already stored and its author can open it, so this must not fail the save.
    func testAPageIsStillCreatedWhenTheRecipientsCannotBeRead() async throws {
        let created = created
        Server.answer = { path in path.hasSuffix("/files/upload") ? (200, created) : (500, "") }
        let file = try await remote().create(at: "Plan.md", data: Data("# Plan".utf8))
        XCTAssertEqual(file.id, "page-1")
    }
}
