import Darwin
import Foundation
import IOSurface

/// The Mach side of a Windows app's Mac process (seamless mode): how the helper hands it the shared frames
/// (IOSurfaces) without making them readable by any other process. The helper registers a port of its own
/// (`mach_ports_register`) just while it spawns the process, so that process alone inherits a send right to it; the
/// process sends back a right to a port of its own; the helper then sends the surfaces there, as Mach ports.
enum HostPorts {
    /// A message carrying up to three ports (`MOVE_SEND` or `MAKE_SEND` rights) and a number.
    struct Message {
        var header = mach_msg_header_t()
        var body = mach_msg_body_t()
        var ports = (mach_msg_port_descriptor_t(), mach_msg_port_descriptor_t(), mach_msg_port_descriptor_t())
        var count: UInt32 = 0
        var value: UInt64 = 0
    }

    struct Received {
        var message = Message()
        var trailer = mach_msg_trailer_t()
    }

    /// A new receive port (with a send right of its own).
    static func makePort() -> mach_port_t? {
        var port = mach_port_t(MACH_PORT_NULL)
        guard mach_port_allocate(mach_task_self_, MACH_PORT_RIGHT_RECEIVE, &port) == KERN_SUCCESS,
            mach_port_insert_right(mach_task_self_, port, port, mach_msg_type_name_t(MACH_MSG_TYPE_MAKE_SEND)) == KERN_SUCCESS
        else { return nil }
        return port
    }

    /// Sends `ports` (each with `disposition`) and `value` to `remote`.
    @discardableResult
    static func send(_ ports: [mach_port_t], disposition: Int32, value: UInt64, to remote: mach_port_t) -> Bool {
        var message = Message()
        message.header.msgh_bits = mach_msg_bits_t(MACH_MSG_TYPE_COPY_SEND) | mach_msg_bits_t(MACH_MSGH_BITS_COMPLEX)
        message.header.msgh_size = mach_msg_size_t(MemoryLayout<Message>.size)
        message.header.msgh_remote_port = remote
        message.body.msgh_descriptor_count = 3
        func descriptor(_ index: Int) -> mach_msg_port_descriptor_t {
            var d = mach_msg_port_descriptor_t()
            d.name = index < ports.count ? ports[index] : mach_port_t(MACH_PORT_NULL)
            d.disposition = mach_msg_type_name_t(index < ports.count ? disposition : MACH_MSG_TYPE_COPY_SEND)
            d.type = mach_msg_descriptor_type_t(MACH_MSG_PORT_DESCRIPTOR)
            return d
        }
        message.ports = (descriptor(0), descriptor(1), descriptor(2))
        message.count = UInt32(min(ports.count, 3))
        message.value = value
        let result = withUnsafeMutablePointer(to: &message) {
            $0.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) {
                mach_msg(
                    $0, MACH_SEND_MSG | MACH_SEND_TIMEOUT, $0.pointee.msgh_size, 0, mach_port_t(MACH_PORT_NULL), 1000,
                    mach_port_t(MACH_PORT_NULL))
            }
        }
        return result == KERN_SUCCESS
    }

    /// Receives one message on `port` (blocking): its ports (the receiver owns their rights) and number.
    static func receive(on port: mach_port_t) -> (ports: [mach_port_t], value: UInt64)? {
        var received = Received()
        let result = withUnsafeMutablePointer(to: &received) {
            $0.withMemoryRebound(to: mach_msg_header_t.self, capacity: 1) {
                mach_msg($0, MACH_RCV_MSG, 0, mach_msg_size_t(MemoryLayout<Received>.size), port, 0, mach_port_t(MACH_PORT_NULL))
            }
        }
        guard result == KERN_SUCCESS, received.message.header.msgh_bits & mach_msg_bits_t(MACH_MSGH_BITS_COMPLEX) != 0 else {
            return nil
        }
        let all = [received.message.ports.0.name, received.message.ports.1.name, received.message.ports.2.name]
        return (Array(all.prefix(Int(min(received.message.count, 3)))), received.message.value)
    }

    /// The process side: the helper's port, inherited at spawn.
    static func inheritedPort() -> mach_port_t? {
        var ports: mach_port_array_t?
        var count: mach_msg_type_number_t = 0
        guard mach_ports_lookup(mach_task_self_, &ports, &count) == KERN_SUCCESS, let ports, count > 0, ports[0] != MACH_PORT_NULL
        else { return nil }
        return ports[0]
    }
}
