# Centrifugo client protocol

`client.proto` is the client protocol of [Centrifugo](https://github.com/centrifugal/protocol)
(`definitions/client.proto` at tag `v0.23.1`), MIT-licensed — see `LICENSE`. SimTool's
proxy reads a Centrifugo WebSocket's `centrifuge-protobuf` frames through its descriptor
and writes the publications SimTool puts into a session with it.

`build-descriptor.sh` builds the descriptor into
`Tool/Sources/SimToolProxy/Centrifugo/CentrifugoDescriptor.swift`; it needs `buf`.
Run it again after updating `client.proto`.
