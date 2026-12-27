# swift-dandelion-mesh

Lets the devices of a multiplayer game agree on one order of all events, without a game server. For
iOS 17, Mac Catalyst 17 and macOS 14.

The devices elect a leader, which puts the messages of everybody in order. If the leader leaves,
another device takes over. This is the [Raft](https://raft.github.io) algorithm, as in
[dandelion-mesh](https://github.com/predatorray/dandelion-mesh) for the browser. Instead of WebRTC it
uses the local network, Game Center, or any other network that you connect to it. The two versions
cannot talk to each other.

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

let mesh = Mesh<Move>(transport: transport, peerCount: 4)  // see below for the transports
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

Players have a `PeerID`, which is the same on every device.

## Transports

### Local network

`LocalNetworkTransport` connects devices that are near each other, without a server, an account or the
internet: over the Wi-Fi or Ethernet network they are in, or directly from device to device if there is
none. The devices find each other with Bonjour, connect again after an interruption, and check that
nobody uses the `PeerID` of someone else.

```swift
let identity = MeshIdentity()
let transport = LocalNetworkTransport(serviceType: "_mygame._tcp", identity: identity, group: "table 1")
let mesh = Mesh<Move>(transport: transport, identity: identity, peers: peers)
```

All devices with the same group are connected. `peers` are the IDs of those who play, which your game
has to find out first, for example in a lobby that uses the events of the transport. If it does not
matter who they are, `Mesh(transport:peerCount:)` takes the first who come.

`LocalNetworkTransport.nearbyPeers(serviceType:)` lists the devices nearby and what they tell about
themselves (`attributes`), to choose from. Looking for others can slow down the Wi-Fi, so end that with
the list, and call `setSearching(false)` once everybody is connected.

The app needs two keys in its Info.plist. iOS asks the user for permission the first time, and macOS
does since version 15:

```xml
<key>NSBonjourServices</key>
<array><string>_mygame._tcp</string></array>
<key>NSLocalNetworkUsageDescription</key>
<string>Finds players near you.</string>
```

If the user declines, `TransportEvent.failed(LocalNetworkError.accessDenied)` comes.

### Game Center

For players who are not in the same place:

```swift
// As soon as GameKit gives you the GKMatch
let mesh = Mesh<Move>(match: match)
```

The `gamePlayerID` of GameKit can differ from device to device, so it is no replacement for the
`PeerID`. `await mesh.gameCenterPlayer(for: peer)` returns the `GKPlayer`.

GameKit reconnects lost players only in matches of two.

### In memory

`InMemoryTransport` connects peers inside one process, for tests, previews and games against bots:

```swift
let transports = InMemoryTransport.connected(count: 4)
```

### Your own

`Mesh` works with everything that implements the `Transport` protocol, which only has to carry bytes:

```swift
public protocol Transport: Sendable {
    var events: AsyncStream<TransportEvent> { get }  // connected, disconnected, received, failed
    var maximumMessageSize: Int { get }
    func send(_ data: Data, to peer: String) throws
    func close()
}
```

## When peers leave

`MeshConfiguration.quorum` decides what happens:

* `.allPeers` (default): the match goes on while more than half of all peers are connected, and waits
  otherwise. Two devices never disagree.
* `.remainingPeers`: the match goes on without whoever loses the connection, down to the last peer.
  Those who left cannot come back. If the network breaks so that the devices do not agree on who has
  left, groups of peers can go on separately.

The log is kept in memory, so whoever restarts the app has left the match.

## What it protects against

Messages are signed, so nobody can write or change them in the name of someone else, not even the
leader. Private messages are encrypted for their recipient. The keys are made for one match.

Every message also says what its sender had received before. So if a leader with a modified app shows
different players different messages, or another order, they notice it with the next message of each
other: `MeshEvent.disagreement(with:)`. The match goes on, and your game decides what to do.

Raft expects the devices to run the real app, though. With a modified one, a player can still stop the
match, or as the leader hold back messages. Games also have to check themselves whether a move follows
the rules.

## Development

```sh
swift test
```

This also works on Linux, except for `GameKitTransport` and `LocalNetworkTransport`.
