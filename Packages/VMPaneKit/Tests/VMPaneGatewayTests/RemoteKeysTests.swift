import CryptoKit
import Foundation
import Testing
import VMPaneRemote

@Test func bothEndsDeriveTheSameKeyAndCode() throws {
    let secret = SymmetricKey(size: .bits256)
    let mac = Curve25519.KeyAgreement.PrivateKey()
    let phone = Curve25519.KeyAgreement.PrivateKey()
    let (macKey, phoneKey) = (mac.publicKey.rawRepresentation, phone.publicKey.rawRepresentation)
    let atMac = try RemoteKeys.deviceKey(secret: secret, mine: mac, theirs: phoneKey, macKey: macKey, phoneKey: phoneKey)
    let atPhone = try RemoteKeys.deviceKey(secret: secret, mine: phone, theirs: macKey, macKey: macKey, phoneKey: phoneKey)
    #expect(atMac == atPhone)
    #expect(RemoteKeys.checkCode(atMac) == RemoteKeys.checkCode(atPhone))
    #expect(RemoteKeys.checkCode(atMac).count == 7)
    let other = try RemoteKeys.deviceKey(
        secret: SymmetricKey(size: .bits256), mine: mac, theirs: phoneKey, macKey: macKey, phoneKey: phoneKey)
    #expect(other != atMac)
}

@Test func aProofIsForOneConnectionAndOnePhone() {
    let (key, nonce, phone) = (SymmetricKey(size: .bits256), Data([1, 2, 3]), UUID())
    let proof = RemoteKeys.proof(key, nonce: nonce, deviceID: phone)
    #expect(RemoteKeys.isValid(proof, key, nonce: nonce, deviceID: phone))
    #expect(!RemoteKeys.isValid(proof, key, nonce: Data([1, 2, 4]), deviceID: phone))
    #expect(!RemoteKeys.isValid(proof, key, nonce: nonce, deviceID: UUID()))
    #expect(!RemoteKeys.isValid(proof, SymmetricKey(size: .bits256), nonce: nonce, deviceID: phone))
}

@Test func thePairingCodeRoundTrips() throws {
    let offer = PairingOffer(
        macID: UUID(), macName: "Tên & Mac=1?", hosts: ["192.168.1.5", "100.101.102.103"], port: 50123,
        secret: Data((0..<32).map { UInt8($0) }))
    #expect(PairingOffer(try #require(offer.url).absoluteString) == offer)
}

@Test(arguments: ["", "https://vmpane.example", "vmpane-pair://mac?v=1", "vmpane-pair://mac?v=2&id=\(UUID())&port=1&key=00"])
func otherCodesAreRefused(_ text: String) { #expect(PairingOffer(text) == nil) }

@Test func aStateFromALaterVersionStillReads() throws {
    let json = #"{"id":"\#(UUID())","name":"VM","state":"teleporting"}"#
    #expect(try JSONDecoder().decode(RemoteMachine.self, from: Data(json.utf8)).state == .unknown)
}
