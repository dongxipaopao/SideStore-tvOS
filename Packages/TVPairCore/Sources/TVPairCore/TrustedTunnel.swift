import Foundation
import Darwin

public struct TunnelConfiguration: Sendable {
    public let clientAddress: String
    public let serverAddress: String
    public let rsdPort: UInt16
    public let mtu: Int
}

public struct TrustedTunnel: Sendable {
    public let transport: any ByteTransport
    public let configuration: TunnelConfiguration
    let router: TunnelPacketRouter
    public init(transport: any ByteTransport, configuration: TunnelConfiguration) {
        self.transport = transport; self.configuration = configuration
        router = TunnelPacketRouter(upstream: transport, configuration: configuration)
    }
    public static func establish(endpoint: ConnectionEndpoint, session: RemotePairingClient, report: PairingReporter = { _,_,_,_ in }) async throws -> TrustedTunnel {
        await report(.openingTunnel, .tunnel, .running, "Requesting the device's authenticated TCP tunnel listener.")
        let listener = try await session.createTunnelListener()
        let target = try ConnectionEndpoint(host: endpoint.host, port: String(listener.port))
        await report(.openingTunnel, .tunnel, .running, "The authenticated device supplied a tunnel listener. Negotiating TLS 1.2 PSK with the bundled OpenSSL engine.")
        let transport = try PSKTLSTransport(upstream: TCPTransport(endpoint: target), preSharedKey: listener.key)
        do {
            try await transport.connect(timeout: 12)
            let cipher = await transport.negotiatedCipher ?? 0
            await report(.openingTunnel, .tunnel, .running, String(format: "TLS 1.2 PSK Finished proofs verified; cipher 0x%04X. Testing CDTunnel.", Int(cipher)))
            try await transport.send(FramedJSON.encode(["type": "clientHandshakeRequest", "mtu": 16000], magic: "CDTunnel"), timeout: 10)
            let response = try await FramedJSON.receive(from: transport, magic: "CDTunnel")
            guard response["type"] as? String == "serverHandshakeResponse",
                  let client = nested(response, "clientParameters", "address") as? String,
                  let server = response["serverAddress"] as? String,
                  let port = response["serverRSDPort"] as? Int, let validPort = UInt16(exactly: port), validPort > 0,
                  let mtu = nested(response, "clientParameters", "mtu") as? Int, (1280...65535).contains(mtu),
                  IPv6TCPPacket.address(client) != nil, IPv6TCPPacket.address(server) != nil else { throw TVPairError.malformed("CDTunnel handshake configuration") }
            return TrustedTunnel(transport: transport, configuration: TunnelConfiguration(clientAddress: client, serverAddress: server, rsdPort: validPort, mtu: mtu))
        } catch { transport.cancel(); throw error }
    }
}

/// A deliberately bounded single-stream TCP client over CDTunnel's reliable IPv6 byte stream.
/// No TUN interface, kernel routes, VPN, entitlement, raw socket, or packet injection on the LAN.
/// It supports unfragmented IPv6/TCP, MSS and window-scale negotiation, checksums, ACKs,
/// duplicate segments and FIN. The CDTunnel carrier is a reliable byte stream, so this
/// deliberately has no retransmission machinery; stalls still fail at their deadline.
public final class TunnelTCPTransport: ByteTransport, @unchecked Sendable {
    private let upstream: any ByteTransport
    private let stream: TunnelTCPStream
    public init(tunnel: TrustedTunnel, port: UInt16? = nil) throws {
        upstream = tunnel.transport
        stream = try TunnelTCPStream(upstream: tunnel.transport, router: tunnel.router, configuration: tunnel.configuration, port: port ?? tunnel.configuration.rsdPort)
    }
    public func connect(timeout: TimeInterval) async throws { try await stream.connect(timeout: timeout) }
    public func send(_ data: Data, timeout: TimeInterval) async throws { try await stream.send(data, timeout: timeout) }
    public func readExactly(_ count: Int, timeout: TimeInterval) async throws -> Data { try await stream.readExactly(count, timeout: timeout) }
    public func cancel() { upstream.cancel() }
    /// Close only this service, retaining the authenticated carrier and RSD.
    public func finish() async { await stream.finish() }
}

actor TunnelTCPStream {
    let upstream: any ByteTransport
    let router: TunnelPacketRouter
    let source: Data
    let destination: Data
    var sourcePort: UInt16 = 0
    let destinationPort: UInt16
    var sequence: UInt32
    var acknowledgement: UInt32 = 0
    /// Peer's advertised send window after window scaling (the SYN-ACK window
    /// itself is unscaled, per RFC 7323).
    var window = 65_535
    var peerWindowScale: Int?
    var peerMaximumSegmentSize = 1024
    let segmentPayloadLimit: Int
    var highestAcknowledgement: UInt32?
    var sending = false
    var buffer = Data()
    var connected = false
    var ended = false

    func finish() async {
        if connected && !ended { try? await emit(flags: 0x11); sequence &+= 1 }
        ended = true; connected = false
        await router.unregister(localPort: sourcePort)
    }

    init(upstream: any ByteTransport, router: TunnelPacketRouter, configuration: TunnelConfiguration, port: UInt16) throws {
        guard let source = IPv6TCPPacket.address(configuration.clientAddress), let destination = IPv6TCPPacket.address(configuration.serverAddress), port > 0 else { throw TVPairError.invalidEndpoint }
        self.upstream = upstream; self.router = router; self.source = source; self.destination = destination
        destinationPort = port; sequence = UInt32.random(in: 0...UInt32.max)
        segmentPayloadLimit = min(16_384, max(256, configuration.mtu - 60))
    }
    func makePacket(flags: UInt8, payload: Data = Data(), sequence explicitSequence: UInt32? = nil) -> Data {
        // We offer window scale 8 in the SYN. 4096 << 8 is exactly the 1 MiB
        // receive-buffer bound enforced by consume(); if the peer does not
        // negotiate scaling, later ACKs advertise the plain 64 KiB window.
        let advertisedWindow: UInt16
        if flags & 2 != 0 {
            advertisedWindow = 4096
        } else {
            let available = max(0, 1_048_576 - buffer.count)
            let raw = peerWindowScale == nil ? available : available >> 8
            advertisedWindow = UInt16(min(65_535, raw))
        }
        // Advertise the full tunnel segment size as MSS, not the 1220-byte
        // IPv6-minimum default: the carrier is a reliable byte stream with
        // a ~16 KB MTU, so small segments only multiply per-packet work.
        return IPv6TCPPacket.make(source: source, destination: destination, sourcePort: sourcePort, destinationPort: destinationPort, sequence: explicitSequence ?? sequence, acknowledgement: acknowledgement, flags: flags, payload: payload, advertisedWindow: advertisedWindow, windowScale: flags & 2 != 0 ? 8 : nil, maximumSegmentSize: segmentPayloadLimit)
    }
    func emit(flags: UInt8, payload: Data = Data(), sequence explicitSequence: UInt32? = nil) async throws {
        try await upstream.send(makePacket(flags: flags, payload: payload, sequence: explicitSequence), timeout: 10)
    }
    private func updateWindow(_ segment: IPv6TCPPacket.Segment) {
        // Before connect() records the peer's shift this is the SYN-ACK,
        // whose window field is never scaled. Malformed/absent options leave
        // peerWindowScale nil and therefore retain the unscaled behaviour.
        if let peerWindowScale {
            window = Int(segment.window) << peerWindowScale
        } else {
            window = Int(segment.window)
        }
    }
    private func noteAcknowledgement(_ segment: IPv6TCPPacket.Segment) {
        guard segment.flags & 0x10 != 0 else { return }
        guard let highestAcknowledgement else {
            self.highestAcknowledgement = segment.acknowledgement; return
        }
        // Serial-number comparison: stale/duplicate ACKs do not move the
        // high-water mark backwards. send() validates it against its range.
        if segment.acknowledgement &- highestAcknowledgement < 0x8000_0000 {
            self.highestAcknowledgement = segment.acknowledgement
        }
    }
    func receive(deadline: Date) async throws -> IPv6TCPPacket.Segment {
        let segment = try await router.receive(localPort: sourcePort, remotePort: destinationPort, deadline: deadline)
        if segment.flags & 4 != 0 { ended = true; throw TVPairError.closed }
        updateWindow(segment); noteAcknowledgement(segment); return segment
    }
    func connect(timeout: TimeInterval) async throws {
        guard !connected && sourcePort == 0 else { throw TVPairError.malformed("TCP stream already used") }
        sourcePort = try await router.register(self, remotePort: destinationPort)
        let deadline = Date().addingTimeInterval(timeout), expected = sequence &+ 1
        try await emit(flags: 2)
        let segment = try await receive(deadline: deadline)
        guard segment.flags & 0x12 == 0x12, segment.acknowledgement == expected, segment.payload.isEmpty else { throw TVPairError.malformed("TCP SYN acknowledgement") }
        peerWindowScale = segment.windowScale
        if let maximumSegmentSize = segment.maximumSegmentSize {
            peerMaximumSegmentSize = min(segmentPayloadLimit, max(256, maximumSegmentSize))
        }
        window = Int(segment.window) // SYN-ACK window is not scaled.
        sequence = expected; acknowledgement = segment.sequence &+ 1
        highestAcknowledgement = sequence; connected = true
        try await emit(flags: 0x10)
    }
    func consume(_ segment: IPv6TCPPacket.Segment) async throws {
        let hasFin = segment.flags & 1 != 0
        if !segment.payload.isEmpty || hasFin {
            if segment.sequence == acknowledgement {
                guard buffer.count + segment.payload.count <= 1_048_576 else { throw TVPairError.malformed("TCP receive buffer limit") }
                buffer.append(segment.payload); acknowledgement &+= UInt32(segment.payload.count)
                if hasFin { acknowledgement &+= 1; ended = true }
            }
            // Duplicate/out-of-order payload is not delivered; cumulative ACK asks for expected bytes.
            try await emit(flags: 0x10)
        }
    }
    func receiveWhileIdle(_ segment: IPv6TCPPacket.Segment) async throws {
        guard connected else { throw TVPairError.malformed("idle TCP stream state") }
        updateWindow(segment); noteAcknowledgement(segment)
        if segment.flags & 4 != 0 { ended = true; return }
        try await consume(segment)
    }
    func send(_ data: Data, timeout: TimeInterval) async throws {
        guard connected && !ended else { throw TVPairError.closed }
        guard data.count <= 65535 else { throw TVPairError.malformed("diagnostic TCP write limit") }
        guard !sending else { throw TVPairError.malformed("concurrent TCP send") }
        sending = true; defer { sending = false }
        let deadline = Date().addingTimeInterval(timeout)
        var sent = 0
        var batch = Data()
        batch.reserveCapacity(262_144)
        // Sliding window with coalesced carrier writes, returning once the
        // bytes are on the wire instead of waiting for their ACKs: the old
        // loop paid a full round trip per write (measured ~2.2 MB/s on a
        // LAN), which also made the AFC pipelining above it useless.
        // Unacknowledged bytes are tracked stream-wide via
        // highestAcknowledgement, so back-to-back writes share one window;
        // we only wait for an ACK when that window is full. Segments are
        // batched into one carrier write (the CDTunnel stream frames IPv6
        // packets by their length fields, so concatenation is safe).
        // No retransmission: the carrier underneath is reliable.
        while sent < data.count {
            try Task.checkCancellation()
            guard deadline > Date() else { throw TVPairError.timeout }
            guard !ended else { throw TVPairError.closed }
            let unacknowledged = sequence &- (highestAcknowledgement ?? sequence)
            guard unacknowledged < 0x8000_0000 else {
                throw TVPairError.malformed("TCP acknowledgement outside send range")
            }
            let usable = max(0, window - Int(unacknowledged))
            if usable > 0 {
                let count = min(peerMaximumSegmentSize, usable, data.count - sent)
                let packetSequence = sequence
                // Reserve the sequence range before any suspension, so an
                // ACK routed in through receiveWhileIdle meanwhile is
                // accounted against the right in-flight total.
                sequence &+= UInt32(count); sent += count
                let fillsWindow = count == usable
                batch.append(makePacket(flags: sent == data.count || fillsWindow ? 0x18 : 0x10,
                                        payload: data.subdata(in: (sent - count)..<sent),
                                        sequence: packetSequence))
                if batch.count >= 262_144 {
                    try await upstream.send(batch, timeout: max(0.001, deadline.timeIntervalSinceNow))
                    batch.removeAll(keepingCapacity: true)
                }
                continue
            }
            if !batch.isEmpty {
                try await upstream.send(batch, timeout: max(0.001, deadline.timeIntervalSinceNow))
                batch.removeAll(keepingCapacity: true)
            }
            let segment = try await receive(deadline: deadline)
            try await consume(segment)
            guard !ended else { throw TVPairError.closed }
        }
        if !batch.isEmpty {
            try await upstream.send(batch, timeout: max(0.001, deadline.timeIntervalSinceNow))
        }
    }
    func readExactly(_ count: Int, timeout: TimeInterval) async throws -> Data {
        guard connected, count >= 0, count <= 1_048_576 else { throw TVPairError.malformed("diagnostic TCP read") }
        let deadline = Date().addingTimeInterval(timeout)
        var packets = 0
        while buffer.count < count {
            if ended { throw TVPairError.closed }
            guard packets < 4096 else { throw TVPairError.malformed("TCP packet limit") }
            try await consume(receive(deadline: deadline)); packets += 1
        }
        let output = buffer.prefix(count).zeroBased; buffer.removeFirst(count)
        // Reopen the advertised receive window promptly after draining.
        if connected && !ended && count > 0 { try? await emit(flags: 0x10) }
        return output
    }
}

/// Cooperatively route the RSD and Instruments TCP connections sharing one
/// CDTunnel. Idle connections still receive TCP acknowledgements; their data
/// remains buffered for the owning stream instead of being discarded.
actor TunnelPacketRouter {
    private final class Entry {
        weak var stream: TunnelTCPStream?
        let remotePort: UInt16
        init(_ stream: TunnelTCPStream, remotePort: UInt16) { self.stream = stream; self.remotePort = remotePort }
    }
    let upstream: any ByteTransport
    let configuration: TunnelConfiguration
    private var streams: [UInt16: Entry] = [:]
    private var reading = false
    init(upstream: any ByteTransport, configuration: TunnelConfiguration) { self.upstream = upstream; self.configuration = configuration }
    func unregister(localPort: UInt16) { streams.removeValue(forKey: localPort) }
    func register(_ stream: TunnelTCPStream, remotePort: UInt16) throws -> UInt16 {
        streams = streams.filter { $0.value.stream != nil }
        guard streams.count < 8 else { throw TVPairError.malformed("tunnel stream registration limit") }
        let initial = Int.random(in: 0..<16384)
        for offset in 0...8 {
            let port = UInt16(49152 + (initial + offset) % 16384)
            if streams[port] == nil { streams[port] = Entry(stream, remotePort: remotePort); return port }
        }
        throw TVPairError.malformed("tunnel local port allocation")
    }
    func receive(localPort: UInt16, remotePort: UInt16, deadline: Date) async throws -> IPv6TCPPacket.Segment {
        guard !reading else { throw TVPairError.malformed("concurrent tunnel readers") }
        reading = true; defer { reading = false }
        for _ in 0..<512 {
            try Task.checkCancellation()
            guard deadline.timeIntervalSinceNow > 0 else { throw TVPairError.timeout }
            let header = try await upstream.readExactly(40, timeout: deadline.timeIntervalSinceNow).zeroBased
            guard header[0] >> 4 == 6 else { throw TVPairError.malformed("CDTunnel IPv6 version") }
            let count = Int(header[4]) << 8 | Int(header[5])
            guard count > 0 else { throw TVPairError.malformed("IPv6 payload length") }
            let payload = try await upstream.readExactly(count, timeout: max(0.001, deadline.timeIntervalSinceNow))
            guard header.subdata(in: 8..<24) == IPv6TCPPacket.address(configuration.serverAddress),
                  header.subdata(in: 24..<40) == IPv6TCPPacket.address(configuration.clientAddress) else { continue }
            guard header[6] == 6 else {
                if header[6] == 58 { continue }
                throw TVPairError.unsupported("IPv6 extension headers on the diagnostic TCP stream")
            }
            let segment = try IPv6TCPPacket.parse(header + payload)
            if segment.destinationPort == localPort && segment.sourcePort == remotePort { return segment }
            if let entry = streams[segment.destinationPort], entry.remotePort == segment.sourcePort, let owner = entry.stream {
                try await owner.receiveWhileIdle(segment)
            }
        }
        throw TVPairError.malformed("too many unrelated tunnel packets")
    }
}

enum IPv6TCPPacket {
    struct Segment: Sendable {
        let sourcePort: UInt16, destinationPort: UInt16
        let sequence: UInt32, acknowledgement: UInt32
        let flags: UInt8, window: UInt16
        let maximumSegmentSize: Int?
        let windowScale: Int?
        let payload: Data
    }
    static func address(_ text: String) -> Data? {
        var value = in6_addr()
        guard inet_pton(AF_INET6, text, &value) == 1 else { return nil }
        return withUnsafeBytes(of: value) { Data($0) }
    }
    static func be(_ value: UInt32, count: Int = 4) -> Data { Data((0..<count).reversed().map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) }) }
    static func number(_ data: Data, _ offset: Int, count: Int) -> UInt32 { data.subdata(in: offset..<(offset + count)).reduce(0) { $0 << 8 | UInt32($1) } }
    static func checksum(_ data: Data) -> UInt16 {
        let bytes = Array(data); var sum: UInt32 = 0
        for i in stride(from: 0, to: bytes.count, by: 2) { sum += UInt32(bytes[i]) << 8 | (i + 1 < bytes.count ? UInt32(bytes[i + 1]) : 0) }
        while sum >> 16 != 0 { sum = (sum & 65535) + (sum >> 16) }
        return ~UInt16(sum)
    }
    static func make(source: Data, destination: Data, sourcePort: UInt16, destinationPort: UInt16, sequence: UInt32, acknowledgement: UInt32, flags: UInt8, payload: Data, advertisedWindow: UInt16 = 65535, windowScale: UInt8? = nil, maximumSegmentSize: Int = 1220) -> Data {
        let syn = flags & 2 != 0
        var options = Data()
        if syn {
            let mss = UInt16(min(max(maximumSegmentSize, 256), 65_535))
            options += Data([2, 4, UInt8(mss >> 8), UInt8(mss & 255)])
            if let windowScale {
                // Window Scale plus a NOP keeps options 4-byte aligned:
                // 8 option bytes, a 28-byte header, data offset 7 (0x70).
                options += Data([3, 3, min(windowScale, 14), 1])
            }
        }
        var tcp = be(UInt32(sourcePort), count: 2) + be(UInt32(destinationPort), count: 2) + be(sequence) + be(acknowledgement)
        tcp += Data([UInt8((20 + options.count) / 4) << 4, flags, UInt8(advertisedWindow >> 8), UInt8(advertisedWindow & 255), 0, 0, 0, 0])
        tcp += options
        tcp += payload
        let pseudo = source + destination + be(UInt32(tcp.count)) + Data([0, 0, 0, 6])
        let value = checksum(pseudo + tcp); tcp[16] = UInt8(value >> 8); tcp[17] = UInt8(value & 255)
        return Data([0x60, 0, 0, 0]) + be(UInt32(tcp.count), count: 2) + Data([6, 64]) + source + destination + tcp
    }
    static func parse(_ value: Data) throws -> Segment {
        let packet = value.zeroBased
        guard packet.count >= 60, packet[0] >> 4 == 6, packet[6] == 6 else { throw TVPairError.malformed("IPv6 TCP packet") }
        let tcp = packet.subdata(in: 40..<packet.count), headerSize = Int(tcp[12] >> 4) * 4
        guard headerSize >= 20, headerSize <= tcp.count,
              Int(number(packet, 4, count: 2)) == tcp.count,
              checksum(packet.subdata(in: 8..<40) + be(UInt32(tcp.count)) + Data([0, 0, 0, 6]) + tcp) == 0 else { throw TVPairError.malformed("TCP length or checksum") }
        // Parse MSS / Window Scale options defensively: a malformed option
        // stops option parsing and leaves the defaults in place instead of
        // failing the connection.
        var maximumSegmentSize: Int?, windowScale: Int?
        var offset = 20
        while offset < headerSize {
            let kind = tcp[offset]
            if kind == 0 { break } // End of options.
            if kind == 1 { offset += 1; continue } // NOP.
            guard offset + 1 < headerSize else { break }
            let length = Int(tcp[offset + 1])
            guard length >= 2, offset + length <= headerSize else { break }
            if kind == 2, length == 4, maximumSegmentSize == nil {
                let value = number(tcp, offset + 2, count: 2)
                if value > 0 { maximumSegmentSize = Int(value) }
            } else if kind == 3, length == 3, windowScale == nil {
                windowScale = min(Int(tcp[offset + 2]), 14)
            }
            offset += length
        }
        return Segment(sourcePort: UInt16(number(tcp, 0, count: 2)), destinationPort: UInt16(number(tcp, 2, count: 2)), sequence: number(tcp, 4, count: 4), acknowledgement: number(tcp, 8, count: 4), flags: tcp[13], window: UInt16(number(tcp, 14, count: 2)), maximumSegmentSize: maximumSegmentSize, windowScale: windowScale, payload: tcp.subdata(in: headerSize..<tcp.count))
    }
}
