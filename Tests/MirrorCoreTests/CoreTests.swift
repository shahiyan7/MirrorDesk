import CoreMedia
import XCTest
@testable import MirrorCore

final class CoreTests: XCTestCase {
    func testDeviceList() {
        let list = ADBDevice.parseList("""
        R5CT1234567            device usb:1-1 product:o1s model:SM_G991B device:o1s transport_id:1
        emulator-5554\tunauthorized transport_id:2
        192.168.1.5:5555       offline
        """)
        XCTAssertEqual(list, [
            ADBDevice(serial: "R5CT1234567", state: "device", model: "SM G991B"),
            ADBDevice(serial: "emulator-5554", state: "unauthorized", model: nil),
            ADBDevice(serial: "192.168.1.5:5555", state: "offline", model: nil),
        ])
        XCTAssertEqual(ADBDevice.parseList(""), [])
    }

    func testVideoHeaders() {
        XCTAssertEqual(Wire.VideoHeader(Data([0x80, 0, 0, 0, 0, 0, 4, 56, 0, 0, 9, 96])),
                       .session(width: 1080, height: 2400))
        XCTAssertEqual(Wire.VideoHeader(Data([0x40, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 30])),
                       .media(config: true, keyFrame: false, pts: 0, size: 30))
        XCTAssertEqual(Wire.VideoHeader(Data([0x20, 0, 0, 0, 0, 0, 1, 2, 0, 1, 0, 0])),
                       .media(config: false, keyFrame: true, pts: 258, size: 65536))
    }

    // Layouts below follow scrcpy 5.1's app/tests/test_control_msg_serialize.c
    func testControlMessages() {
        let p = VideoPoint(x: 260, y: 1026, width: 1080, height: 1920)
        let position: [UInt8] = [0, 0, 1, 4, 0, 0, 4, 2, 4, 56, 7, 128]
        XCTAssertEqual([UInt8](ControlMessage.key(.enter, .up, repeatCount: 5).encoded()),
                       [0, 1, 0, 0, 0, 66, 0, 0, 0, 5, 0, 0, 0, 0])
        XCTAssertEqual([UInt8](ControlMessage.touch(.down, p).encoded()),
                       [2, 0] + [UInt8](repeating: 0xff, count: 7) + [0xfe] + position + [0xff, 0xff] + [UInt8](repeating: 0, count: 8))
        XCTAssertEqual([UInt8](ControlMessage.scroll(p, dx: 16, dy: -16).encoded()),
                       [3] + position + [0x7f, 0xff, 0x80, 0] + [0, 0, 0, 0])
        XCTAssertEqual([UInt8](ControlMessage.text("hi").encoded()), [1, 0, 0, 0, 2, 104, 105])
        XCTAssertEqual([UInt8](ControlMessage.paste("a").encoded()), [9, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 1, 97])
        XCTAssertEqual([UInt8](ControlMessage.rotate.encoded()), [11])
    }

    func testTextTruncationKeepsCharactersWhole() {
        XCTAssertEqual(ControlMessage.truncate("aé", to: 2), Data("a".utf8))
        XCTAssertEqual(ControlMessage.truncate("aé", to: 3), Data("aé".utf8))
    }

    func testSplitMixedStartCodes() {
        let bytes: [UInt8] = [0, 0, 0, 1, 0x67, 9, 0, 0, 1, 0x68, 8, 0, 0, 0, 1, 0x65, 7, 7]
        XCTAssertEqual(VideoAssembler.split(bytes, bytes.count), [
            .init(prefix: 0, start: 4, end: 6), .init(prefix: 6, start: 9, end: 11), .init(prefix: 11, start: 15, end: 18),
        ])
        XCTAssertEqual(VideoAssembler.split([1, 2], 2), [])
    }

    private let sps: [UInt8] = [0x67, 0x42, 0x00, 0x0A, 0xF8, 0x41, 0xA2] // 128x96 baseline
    private let pps: [UInt8] = [0x68, 0xCE, 0x38, 0x80]

    private func assemble(_ a: VideoAssembler, _ bytes: [UInt8]) throws -> [UInt8]? {
        let memory = malloc(bytes.count)!
        memcpy(memory, bytes, bytes.count)
        guard let sample = try a.assemble(memory, count: bytes.count) else { return nil }
        return [UInt8](try CMSampleBufferGetDataBuffer(sample)!.dataBytes())
    }

    func testAssemblerStripsConfigAndRewritesLengths() throws {
        let a = VideoAssembler(codec: .h264)
        let start: [UInt8] = [0, 0, 0, 1]
        XCTAssertNil(try assemble(a, start + sps + start + pps))
        XCTAssertNotNil(a.format)
        // In place (4-byte start codes), with in-band parameter sets
        XCTAssertEqual(try assemble(a, start + sps + start + pps + start + [0x65, 1, 2]), [0, 0, 0, 3, 0x65, 1, 2])
        // Copy path (3-byte start codes)
        XCTAssertEqual(try assemble(a, [0, 0, 1, 0x41, 5, 0, 0, 1, 0x41, 6]), [0, 0, 0, 2, 0x41, 5, 0, 0, 0, 2, 0x41, 6])
    }

    func testServerErrorExtraction() {
        XCTAssertEqual(AndroidSession.errorLine(in: "[server] INFO: Device\n[server] ERROR: No encoder\n"), "No encoder")
        XCTAssertNil(AndroidSession.errorLine(in: "[server] INFO: ok"))
    }

    func testLayoutFitsWithoutOverlap() {
        let phone = CGSize(width: 1080, height: 2400), landscape = CGSize(width: 2400, height: 1080)
        let bounds = CGRect(x: 20, y: 20, width: 1200, height: 700)
        for sizes in [[phone], [phone, phone], [phone, landscape], [landscape, landscape, landscape], Array(repeating: phone, count: 7)] {
            let frames = StageLayout.frames(sizes: sizes, in: bounds, gap: 30, footer: 40)
            XCTAssertEqual(frames.count, sizes.count)
            for (i, f) in frames.enumerated() {
                XCTAssertTrue(bounds.insetBy(dx: -0.5, dy: -0.5).contains(f), "\(f)")
                XCTAssertEqual(f.width / f.height, sizes[i].width / sizes[i].height, accuracy: 0.01)
                for other in frames[(i + 1)...] { XCTAssertFalse(f.intersects(other)) }
            }
        }
        XCTAssertEqual(StageLayout.frames(sizes: [phone], in: CGRect(x: 0, y: 0, width: 10, height: 10), gap: 5, footer: 40), [.zero])
    }

    func testOnePerPhone() {
        let mdns = ADBDevice(serial: "adb-ZA222-LKcQ._adb-tls-connect._tcp", state: "device", model: "moto")
        let ip = ADBDevice(serial: "192.168.1.142:43441", state: "device", model: "moto")
        let usb = ADBDevice(serial: "ZA222", state: "device", model: "moto")
        let other = ADBDevice(serial: "R5CT", state: "unauthorized", model: nil)
        let pixel = ADBDevice(serial: "10.0.0.9:5555", state: "device", model: "Pixel")
        let ids = [mdns.serial: "ZA222", ip.serial: "ZA222", usb.serial: "ZA222", pixel.serial: "P1"]
        XCTAssertEqual(ADBDevice.onePerPhone([ip, mdns, other, pixel], hardware: ids), [mdns, other, pixel])
        XCTAssertEqual(ADBDevice.onePerPhone([ip, mdns, usb], hardware: ids), [usb])
        XCTAssertEqual(ADBDevice.onePerPhone([ip], hardware: [:]), [ip]) // not identified yet: still shown
    }
}
