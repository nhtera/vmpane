import Foundation
import Testing
import VMPaneControl
import VMPaneCore

@testable import VMPaneHost

/// QEMU started again under a guest that carried on from saved memory (a resumed suspend, a restored live snapshot):
/// its agent keeps the old session and sends heartbeats, not `hello`. On a QEMU port the host asks it to start over
/// (an answer to no request, which every agent takes as the end of its session) and then takes its `hello`. Other
/// transports, where a guest sees the close, still close on anything before `hello`.
@Test func aStaleSessionOnAQEMUPortIsAskedToSayHelloAgain() async throws {
    let heartbeat = RPCMessage.request(RPCRequest(id: nil, method: AgentMethod.agentHeartbeat, params: [:]))
    let (agent, hostFD) = try FakeAgent.pair()
    let connection = AgentConnection(socket: AgentSocket(fd: hostFD), hostVersion: "h", portOutlivesConnections: true)
    let peer = Task { try await connection.open(helloTimeout: nil) }
    let started = ContinuousClock.now
    try agent.send(heartbeat)
    guard case .response(let reset)? = await agent.nextMessage() else { Issue.record("no reset"); return }
    #expect(reset.id == .int(0))
    try agent.send(heartbeat)  // within two seconds: not asked again
    try agent.send(.response(RPCResponse(id: .int(9), result: [:])))  // an answer to the earlier host
    try agent.hello()
    _ = try await peer.value
    // The host had the two stale messages within this span of its first reset: under two seconds, it must not
    // have asked again; longer (the Mac running the suite under ASan took 2 s here once, 2026-11-06), one more
    // reset may precede the welcome.
    let span = ContinuousClock.now - started
    var resets = 0
    var welcome: RPCResponse?
    while welcome == nil, case .response(let response)? = await agent.nextMessage() {
        if response.id == .int(0) { resets += 1 } else { welcome = response }
    }
    #expect(welcome?.id == .int(1), "no hello answer")
    #expect(resets == 0 || span >= .seconds(2), "asked again within \(span)")
    #expect(resets <= 1, "asked \(resets) more times in \(span)")
    #expect(await connection.isOpen)

    let (other, otherFD) = try FakeAgent.pair()
    let vsock = AgentConnection(socket: AgentSocket(fd: otherFD), hostVersion: "h")
    let closed = Task { try? await vsock.open(helloTimeout: nil) }
    try other.send(heartbeat)
    #expect(await other.sawClose(within: 3))
    #expect(await closed.value == nil)
}

/// A guest that resumed from saved memory is asked to start over at once, before its agent's next heartbeat; a
/// nudge after its `hello` (or on another transport) sends nothing.
@Test func aNudgeAsksAResumedGuestToSayHelloWithoutWaitingForItsHeartbeat() async throws {
    let (agent, hostFD) = try FakeAgent.pair()
    let connection = AgentConnection(socket: AgentSocket(fd: hostFD), hostVersion: "h", portOutlivesConnections: true)
    let peer = Task { try await connection.open(helloTimeout: nil) }
    await connection.nudgeStaleSession()
    guard case .response(let reset)? = await agent.nextMessage() else { Issue.record("no reset"); return }
    #expect(reset.id == .int(0))
    try agent.hello()
    _ = try await peer.value
    guard case .response(let welcome)? = await agent.nextMessage() else { Issue.record("no welcome"); return }
    #expect(welcome.id == .int(1))
    await connection.nudgeStaleSession()  // said hello already: nothing more
    try agent.send(.request(RPCRequest(id: nil, method: AgentMethod.agentHeartbeat, params: [:])))
    #expect(await connection.isOpen)

    let (other, otherFD) = try FakeAgent.pair()
    let vsock = AgentConnection(socket: AgentSocket(fd: otherFD), hostVersion: "h")
    let opened = Task { try await vsock.open(helloTimeout: nil) }
    await vsock.nudgeStaleSession()
    try other.hello()
    _ = try await opened.value
    guard case .response(let first)? = await other.nextMessage() else { Issue.record("no welcome"); return }
    #expect(first.id == .int(1), "a vsock connection is never nudged")
}
