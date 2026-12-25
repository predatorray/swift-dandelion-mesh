# swift-dandelion-mesh

Lets the devices of a multiplayer game agree on one order of all events, without a game server. For
iOS 17, Mac Catalyst 17 and macOS 14.

The devices elect a leader, which puts the messages of everybody in order. If the leader leaves,
another device takes over. This is the [Raft](https://raft.github.io) algorithm, as in
[dandelion-mesh](https://github.com/predatorray/dandelion-mesh) for the browser. Instead of WebRTC it
uses Game Center, or any other network that you connect to it. The two versions cannot talk to each
other.

## Installation

In Xcode, choose **File → Add Package Dependencies…** and enter
`https://github.com/predatorray/swift-dandelion-mesh`. In a package, add it to `Package.swift`:

```swift
dependencies: [
    .package(url: "https://github.com/predatorray/swift-dandelion-mesh.git", .upToNextMinor(from: "0.1.0")),
],
```

## Usage

```swift
import DandelionMesh

enum Move: Codable, Sendable {
    case discard(tile: Int)
    case secret(String)
}

// As soon as GameKit gives you the GKMatch
let mesh = Mesh<Move>(match: match)
await mesh.start()

for await event in mesh.events {
    switch event {
    case .ready(let peers): game.seat(peers)  // the same order on every device
    case .message(let message): game.apply(message.content, by: message.sender)
    default: break
    }
}
```

Elsewhere, for example when the player taps a tile:

```swift
try await mesh.send(.discard(tile: 12))        // to everybody
try await mesh.send(.secret("…"), to: peer)    // encrypted, for one peer
```

Every device gets the same messages in the same order, each exactly once, including its own. So change
the state of the game only when a message arrives, and all devices have the same state.

Players have a `PeerID`, which is the same on every device. The `gamePlayerID` of GameKit is not: it
can differ from device to device. `await mesh.gameCenterPlayer(for: peer)` returns the `GKPlayer`.

### When peers leave

`MeshConfiguration.quorum` decides what happens:

* `.allPeers` (default): the match goes on while more than half of all peers are connected, and waits
  otherwise. Two devices never disagree.
* `.remainingPeers`: the match goes on without whoever loses the connection, down to the last peer.
  Those who left cannot come back. If the network breaks so that the devices do not agree on who has
  left, groups of peers can go on separately.

GameKit reconnects lost players only in matches of two. The log is kept in memory, so whoever
restarts the app has left the match.

### What it protects against

Messages are signed, so nobody can write or change them in the name of someone else, not even the
leader. Private messages are encrypted for their recipient. The keys are made for one match.

Raft expects the devices to run the real app, though. With a modified one, a player can stop the match,
and as the leader hold back messages or show different players a different order. Games can notice the
last by comparing a hash of their state now and then. They also have to check themselves whether a move
follows the rules.

## Other networks

`Mesh` works with everything that implements the `Transport` protocol, which only has to carry bytes:

```swift
public protocol Transport: Sendable {
    var events: AsyncStream<TransportEvent> { get }  // connected, disconnected, received, failed
    var maximumMessageSize: Int { get }
    func send(_ data: Data, to peer: String) throws
    func close()
}

let mesh = Mesh<Move>(transport: MyTransport(), peerCount: 4)
```

There are two of them in the package: `GameKitTransport`, which `Mesh(match:)` uses, and
`InMemoryTransport`, which connects peers inside one process, for tests, previews and games against
bots:

```swift
let transports = InMemoryTransport.connected(count: 4)
```

## Development

```sh
swift test
```

This also works on Linux, except for `GameKitTransport`.
