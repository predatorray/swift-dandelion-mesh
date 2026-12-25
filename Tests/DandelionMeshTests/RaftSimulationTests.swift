import Testing
@testable import DandelionMesh

/// SplitMix64. The same seed gives the same run.
struct SeededGenerator: RandomNumberGenerator, Sendable {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// A cluster with a clock and a network of its own.
struct Simulation {
    struct Packet {
        let from, to: Int
        let arrival: Duration
        let message: RaftMessage<Int>
    }

    static let step = Duration.milliseconds(20)

    let ids: [PeerID]
    var nodes: [RaftNode<Int>]
    var now = Duration.zero
    var random: SeededGenerator
    var lossRate = 0.0
    /// Nodes with different numbers do not reach each other.
    var zones: [Int]
    /// Like an app in the background: gets no time, and its messages wait.
    var suspended: Set<Int> = []
    private var network: [Packet] = []
    private(set) var committed: [[Int: Int]]
    private var leaders: [Int: PeerID] = [:]
    private(set) var violations: [String] = []

    init(size: Int, seed: UInt64) {
        random = SeededGenerator(state: seed)
        ids = (0..<size).map { PeerID(rawValue: "n\($0)") }
        zones = Array(repeating: 0, count: size)
        committed = Array(repeating: [:], count: size)
        nodes = []
        for i in 0..<size {
            nodes.append(RaftNode(
                id: ids[i], peers: Set(ids), electionTimeout: .seconds(2) ... .seconds(4),
                heartbeatInterval: .milliseconds(400), now: .zero,
                random: SeededGenerator(state: seed &* 31 &+ UInt64(i))))
        }
    }

    var leader: Int? { nodes.indices.filter { nodes[$0].role == .leader }.max { nodes[$0].term < nodes[$1].term } }

    mutating func propose(_ command: Int, at node: Int) -> Bool {
        defer { collect(node) }
        return nodes[node].propose(command, now)
    }

    mutating func remove(_ gone: Int, at node: Int) {
        nodes[node].remove(ids[gone], now)
        collect(node)
    }

    mutating func run(for duration: Duration) {
        let end = now + duration
        while now < end {
            now += Simulation.step
            let due = network.filter { $0.arrival <= now && !suspended.contains($0.to) }
            network.removeAll { $0.arrival <= now && !suspended.contains($0.to) }
            for packet in due where zones[packet.from] == zones[packet.to] {
                nodes[packet.to].receive(packet.message, from: ids[packet.from], now)
                collect(packet.to)
            }
            for i in nodes.indices where !suspended.contains(i) {
                nodes[i].tick(now)
                collect(i)
            }
        }
    }

    private mutating func collect(_ i: Int) {
        let output = nodes[i].drain()
        for (id, message) in output.messages {
            let to = ids.firstIndex(of: id)!
            guard Double.random(in: 0..<1, using: &random) >= lossRate, zones[i] == zones[to] else { continue }
            let delay = Duration.milliseconds(Int.random(in: 5...150, using: &random))
            // Messages between two nodes do not overtake each other
            let previous = network.last { $0.from == i && $0.to == to }?.arrival ?? .zero
            network.append(Packet(from: i, to: to, arrival: max(now + delay, previous), message: message))
        }
        for (index, command) in output.committed {
            if let other = committed.first(where: { $0[index] != nil && $0[index] != command }) {
                violations.append("entry \(index) is both \(other[index]!) and \(command)")
            }
            committed[i][index] = command
        }
        if nodes[i].role == .leader {
            if let other = leaders[nodes[i].term], other != ids[i] {
                violations.append("two leaders in term \(nodes[i].term)")
            }
            leaders[nodes[i].term] = ids[i]
        }
    }
}

@Suite struct RaftSimulationTests {
    @Test(arguments: 0..<40) func staysConsistentInABadNetwork(seed: Int) {
        var simulation = Simulation(size: 3 + seed % 3, seed: UInt64(seed))
        var dice = SeededGenerator(state: UInt64(seed) + 1_000_000)
        var command = 0
        for _ in 0..<40 {
            let nodes = simulation.nodes.indices
            simulation.lossRate = [0, 0, 0.1, 0.4].randomElement(using: &dice)!
            simulation.zones = nodes.map { _ in Double.random(in: 0..<1, using: &dice) < 0.2 ? 1 : 0 }
            simulation.suspended = Set(nodes.filter { _ in Double.random(in: 0..<1, using: &dice) < 0.15 })
            for _ in 0..<Int.random(in: 1...8, using: &dice) {
                // Also ask nodes that only think that they are the leader
                for node in nodes where !simulation.suspended.contains(node) {
                    command += 1
                    _ = simulation.propose(command, at: node)
                }
                simulation.run(for: .milliseconds(Int.random(in: 50...900, using: &dice)))
            }
        }
        #expect(simulation.violations.isEmpty)

        // When the network works again, so does the cluster
        simulation.lossRate = 0
        simulation.zones = simulation.nodes.map { _ in 0 }
        simulation.suspended = []
        simulation.run(for: .seconds(15))
        guard let leader = simulation.leader else {
            Issue.record("no leader")
            return
        }
        let isAccepted = simulation.propose(-1, at: leader)
        #expect(isAccepted)
        simulation.run(for: .seconds(2))
        #expect(simulation.violations.isEmpty)
        #expect(simulation.committed[0].values.contains(-1))
        #expect(simulation.committed.allSatisfy { $0 == simulation.committed[0] })
        #expect(simulation.nodes.allSatisfy { $0.log.count == simulation.nodes[0].log.count })
    }

    @Test func aNodeThatWasAwayDoesNotDeposeTheLeader() throws {
        var simulation = Simulation(size: 4, seed: 1)
        simulation.run(for: .seconds(10))
        let leader = try #require(simulation.leader)
        let term = simulation.nodes[leader].term
        let away = (leader + 1) % 4

        simulation.zones[away] = 1
        simulation.run(for: .seconds(60))
        simulation.zones[away] = 0
        simulation.run(for: .seconds(10))
        simulation.suspended = [away]
        simulation.run(for: .seconds(60))
        simulation.suspended = []
        simulation.run(for: .seconds(10))

        #expect(simulation.leader == leader)
        #expect(simulation.nodes.allSatisfy { $0.term == term && $0.leader == simulation.ids[leader] })
    }

    @Test func aMinorityCommitsNothing() throws {
        var simulation = Simulation(size: 4, seed: 2)
        simulation.run(for: .seconds(10))
        let leader = try #require(simulation.leader)
        simulation.zones[leader] = 1
        let isAccepted = simulation.propose(1, at: leader) // it does not know yet
        #expect(isAccepted)
        simulation.run(for: .seconds(10))
        #expect(simulation.committed.allSatisfy { $0.isEmpty })

        let successor = try #require(simulation.leader)
        #expect(successor != leader)
        let isAcceptedBySuccessor = simulation.propose(2, at: successor)
        #expect(isAcceptedBySuccessor)
        simulation.zones[leader] = 0
        simulation.run(for: .seconds(10))
        #expect(simulation.committed.allSatisfy { Array($0.values) == [2] })
        #expect(simulation.violations.isEmpty)
    }

    @Test func goesOnWithoutRemovedNodesDownToTheLast() throws {
        var simulation = Simulation(size: 4, seed: 3)
        var remaining = Set(0..<4)
        for round in 1...4 {
            simulation.run(for: .seconds(10))
            let leader = try #require(remaining.first { simulation.nodes[$0].role == .leader })
            let isAccepted = simulation.propose(round, at: leader)
            #expect(isAccepted)
            simulation.run(for: .seconds(2))
            for node in remaining { #expect(simulation.committed[node].values.sorted() == Array(1...round)) }
            // The leader itself is the one who leaves
            guard remaining.count > 1 else { break }
            remaining.remove(leader)
            simulation.zones[leader] = round
            simulation.suspended.insert(leader)
            for node in remaining { simulation.remove(leader, at: node) }
        }
        #expect(simulation.violations.isEmpty)
    }

    @Test func aLonelyNodeLeadsAtOnce() {
        var simulation = Simulation(size: 1, seed: 4)
        simulation.run(for: Simulation.step)
        #expect(simulation.leader == 0)
        let isAccepted = simulation.propose(1, at: 0)
        #expect(isAccepted)
        #expect(simulation.committed[0].values.contains(1))
    }
}
