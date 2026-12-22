# Remote protocol

What the Mac app and the iPhone app say to each other. The messages are `RemoteMessages.swift` in
`Packages/VMPaneRemote`; both apps are built from it. Why it is this way: `adr/0004-iphone-gateway.md`.

## Transport

TCP on a port the Mac picks once and keeps (`phones.json`), announced as the Bonjour service `_vmpane._tcp` under the
Mac's random id. The port is open only while the person lets iPhones connect and at least one is paired or being
paired.

TLS 1.2, `TLS_PSK_WITH_AES_128_GCM_SHA256`. The PSK identity is the phone's id, or `pairing`; the PSK is derived from
the phone's key, or the QR code's secret (HKDF-SHA256, info `vmpane remote tls`).

Each message is a 4-byte big-endian length and that many bytes of JSON: at most 16 KiB from a phone, 4 MiB from the
Mac. Dates are milliseconds since 1970 on the Mac's clock (`welcome.now` lets the phone convert).

## Pairing

1. The Mac shows a QR code: `vmpane-pair://mac?v=1&id=…&name=…&hosts=…&port=…&key=…`. `key` is a random 32-byte
   secret, good for one iPhone and five minutes.
2. The phone connects with it. The Mac sends `challenge` (its version, a nonce, an X25519 key made for this connection).
3. The phone sends `pair` with its id, name, X25519 key and an HMAC of nonce, id and key under the secret.
4. Both derive the phone's key from the exchange (HKDF-SHA256, salted with the secret, bound to both public keys) and
   show six digits made from it. The person compares them and allows the phone at the Mac.
5. The Mac sends `paired`. The key itself was never sent. It is kept in the phone's keychain (this device only) and in
   `phones.json` (0600) on the Mac.

## A connection

The Mac sends `challenge`; the phone answers `hello` with its id and an HMAC of the nonce under its key; the Mac sends
`welcome` (its name, addresses, port and time) or `refused` (why, for the person). Then the Mac sends `state` whenever
it changes, whole, and the phone sends `request`s, each answered by one `reply` with its id. Actions: `start`,
`suspend`, `shutDown`, `snapshot`, `picture`, `answer`, `takeOver`, `resumeAgents`, `stopAgents`, `stopAllAgents`,
`letAgentsAct`, `unpair`.

## Versions

Both ends send a version and refuse another one with a message that says which side to update. New fields are optional
and an unknown VM state reads as `unknown`; anything else that an older app would misread raises the version.
