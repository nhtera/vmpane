import Foundation
import VMPaneRemote

/// The gateway as Settings shows it.
public struct GatewayStatus: Sendable, Equatable {
    public struct Phone: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var name: String
        public var added: Date
        public var lastSeen: Date?
        public var connected: Bool
    }

    /// An iPhone that scanned the code and waits for the person at the Mac.
    public struct PairingAsk: Sendable, Equatable, Identifiable {
        public var id: UUID
        public var name: String
        /// Shown on both screens.
        public var code: String
    }

    public var enabled = false
    public var port: UInt16?
    public var phones: [Phone] = []
    /// The QR code to show now.
    public var offer: PairingOffer?
    public var offerExpires: Date?
    public var asking: PairingAsk?
    /// Why phones cannot connect, if they cannot.
    public var problem: String?

    public init() {}
}
