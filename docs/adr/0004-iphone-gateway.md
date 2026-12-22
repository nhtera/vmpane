# ADR 0004: The iPhone app talks to a gateway inside the Mac app

- Status: accepted
- Date: 2026-12-22

## Context

The iPhone app shows a Mac's VMs and answers AI agents' requests. Helpers listen only on Unix sockets of the same
user and know their peers by code signature, so a phone needs something on the Mac that speaks for it. VMPane runs no
servers and sends nothing about its users anywhere, and that should stay true.

## Decision

- The gateway (`VMPaneGateway`) is a library that runs inside the Mac app. The app already is the `ui` identity to
  helpers, has the library's live state, and stays in the menu bar. It can move to a process of its own later: it
  knows nothing of the app but a state to show and a handler to ask.
- The phone connects directly to the Mac: over the local network (found by Bonjour) or the person's own VPN (the Mac
  tells the phone its addresses, a VPN's among them). There is no relay and no account.
- The connection is TLS with a pre-shared key per iPhone, through Network.framework. Certificates would need
  issuing, pinning and renewing for the same trust between two devices that already meet at pairing.
- Phones send a short list of named actions (`RemoteAction`), never control methods. Anything that deletes a VM or
  changes its settings or an agent's level is not on it.

## Consequences

- Phones see the Mac only while VMPane is open and the Mac is awake.
- No push notifications: Apple's service needs a sender with VMPane's key, which would be a server. Requests show
  while the iPhone app is open.
- Network.framework offers pre-shared keys with TLS 1.2 only, without forward secrecy: someone who records the
  traffic and later takes a phone's key from the Mac or the phone can read the recording. Re-pairing makes a new key.
- Live video and input (a later version) can use the same pairing and connection.
