import Foundation
import Testing

@testable import PBoxProto

@Suite("NDJSON 分帧")
struct LineFramerTests {
    @Test func splitsAcrossChunks() {
        var f = LineFramer(maxBytes: 64)
        #expect(f.push(Data(#"{"a":"#.utf8)).isEmpty)
        let lines = f.push(Data("1}\n{\"b\":2}\n{\"c\"".utf8))
        #expect(lines.map { String(decoding: $0, as: UTF8.self) } == [#"{"a":1}"#, #"{"b":2}"#])
        #expect(f.push(Data(":3}\r\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == [#"{"c":3}"#])
    }

    @Test func skipsBlankLines() {
        var f = LineFramer()
        #expect(f.push(Data("\n  \n{}\n".utf8)).count == 1)
    }

    @Test func dropsOversizedFrameAndRecovers() {
        var f = LineFramer(maxBytes: 8)
        #expect(f.push(Data("0123456789".utf8)).isEmpty)
        #expect(f.push(Data("abcdef\n{}\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["{}"])
        #expect(f.dropped == 1)
        #expect(f.push(Data("0123456789abc\nok\n".utf8)).map { String(decoding: $0, as: UTF8.self) } == ["ok"])
        #expect(f.dropped == 2)
    }
}

@Suite("帧编解码")
struct FrameTests {
    @Test func omitsNilFields() throws {
        let line = String(decoding: try Frame.notification("mod.wake", params: [:]).encodedLine(), as: UTF8.self)
        #expect(!line.contains("\"id\""))
        #expect(!line.contains("\"result\""))
        #expect(line.contains(#""jsonrpc":"2.0""#))
    }

    @Test func decodesRustFrames() throws {
        // 0.4.x 模块发出的真实帧形状
        let hello = try Frame.decode(line: Data(#"{"jsonrpc":"2.0","id":0,"method":"host.hello","params":{"module":"battery","version":"0.3.3","proto":1}}"#.utf8))
        #expect(hello.isCall && hello.id == 0)
        let p = try hello.params!.decode(HelloParams.self)
        #expect(p.module == "battery")
        let err = try Frame.decode(line: Data(#"{"jsonrpc":"2.0","id":7,"error":{"code":-32001,"message":"denied"}}"#.utf8))
        #expect(err.isResponse && err.error?.code == RPC.capabilityDenied)
    }

    @Test func jsonValueKeepsIntegerness() throws {
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"a":2,"b":2.5,"c":true,"d":null,"e":"x","f":[1]}"#.utf8))
        #expect(v["a"] == .int(2))
        #expect(v["b"] == .double(2.5))
        #expect(v["c"] == .bool(true))
        #expect(v["d"] == .null)
        #expect(v["f"] == .array([.int(1)]))
        #expect(v.compactString() == #"{"a":2,"b":2.5,"c":true,"d":null,"e":"x","f":[1]}"#)
    }
}
