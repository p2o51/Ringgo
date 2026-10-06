import XCTest
@testable import C2SCore

/// F25 录制:输出尺寸、控制条摆位、GIF 帧时长、暂停时间轴、Motion Photo 封装。
final class RecordingMathTests: XCTestCase {

    // MARK: 输出尺寸

    func testOutputSizeIsRetinaPixelsAndEven() {
        let size = RecordingMath.outputPixelSize(regionPoints: CGSize(width: 401.3, height: 300.7),
                                                 scale: 2, maxDimension: 4096)
        XCTAssertEqual(size, CGSize(width: 802, height: 600))
    }

    func testOutputSizeCapsLongSideKeepingAspect() {
        // 5K 满屏 H.264:长边压到 4096,比例不变
        let size = RecordingMath.outputPixelSize(regionPoints: CGSize(width: 2560, height: 1440),
                                                 scale: 2, maxDimension: 4096)
        XCTAssertEqual(size.width, 4096)
        XCTAssertEqual(size.height, 2304)
    }

    func testOutputSizeNeverBelowTwo() {
        let size = RecordingMath.outputPixelSize(regionPoints: CGSize(width: 0.2, height: 0),
                                                 scale: 1, maxDimension: 4096)
        XCTAssertEqual(size, CGSize(width: 2, height: 2))
    }

    // MARK: 控制条摆位(AppKit 左下原点)

    private let visible = CGRect(x: 0, y: 0, width: 1440, height: 875)
    private let bar = CGSize(width: 400, height: 52)

    func testControlBarGoesBelowRegion() {
        let region = CGRect(x: 400, y: 300, width: 600, height: 400)
        let origin = RecordingMath.controlBarOrigin(barSize: bar, region: region, visible: visible)
        XCTAssertEqual(origin.y, 300 - 14 - 52)
        XCTAssertEqual(origin.x, 500) // 居中
    }

    func testControlBarFallsBackAboveWhenNoRoomBelow() {
        let region = CGRect(x: 400, y: 20, width: 600, height: 400)
        let origin = RecordingMath.controlBarOrigin(barSize: bar, region: region, visible: visible)
        XCTAssertEqual(origin.y, 420 + 14)
    }

    func testControlBarGoesInsideForFullScreenAndStaysOnScreen() {
        let origin = RecordingMath.controlBarOrigin(barSize: bar, region: visible, visible: visible)
        XCTAssertTrue(visible.contains(CGRect(origin: origin, size: bar)))
    }

    func testControlBarClampedHorizontally() {
        let region = CGRect(x: 1300, y: 400, width: 140, height: 100)
        let origin = RecordingMath.controlBarOrigin(barSize: bar, region: region, visible: visible)
        XCTAssertEqual(origin.x, 1440 - 8 - 400)
    }

    // MARK: GIF 帧时长

    func testGIFDelaysDoNotDrift() {
        // 15fps 连续 15 帧:逐帧取整会得到 15×7 = 105cs;按累计取整应正好 100cs
        let boundaries = (0...15).map { Double($0) / 15 }
        let delays = RecordingMath.gifCentisecondDelays(boundaries: boundaries)
        XCTAssertEqual(delays.count, 15)
        XCTAssertEqual(delays.reduce(0, +), 100)
    }

    func testGIFDelaysHaveTwoCentisecondFloor() {
        let delays = RecordingMath.gifCentisecondDelays(boundaries: [0, 0.001, 0.5])
        XCTAssertEqual(delays.first, 2)
        XCTAssertEqual(delays.reduce(0, +), 50)
    }

    // MARK: 暂停时间轴

    func testTimelineShiftsAfterPauseAndDropsInsidePause() {
        var timeline = RecordingTimeline()
        XCTAssertEqual(timeline.outputTime(for: 1), 1)
        timeline.pause(at: 2)
        XCTAssertNil(timeline.outputTime(for: 2.5))
        timeline.resume(at: 5)
        // 恢复后才迟到的、时间戳在暂停区间里的缓冲帧仍要丢
        XCTAssertNil(timeline.outputTime(for: 4.9))
        XCTAssertEqual(timeline.outputTime(for: 6), 3)
        // 暂停前的帧不受影响
        XCTAssertEqual(timeline.outputTime(for: 1.5), 1.5)
        XCTAssertEqual(timeline.pausedDuration(until: 10), 3)
    }

    func testTimelineAccumulatesMultiplePauses() {
        var timeline = RecordingTimeline()
        timeline.pause(at: 1); timeline.resume(at: 2)
        timeline.pause(at: 3); timeline.resume(at: 5)
        XCTAssertEqual(timeline.outputTime(for: 6), 3)
        timeline.pause(at: 7)
        XCTAssertTrue(timeline.isPaused)
        XCTAssertEqual(timeline.pausedDuration(until: 8), 4)
    }

    // MARK: Motion Photo

    /// 最小 JPEG 骨架:SOI + APP0(JFIF) + 伪数据 + EOI。
    private var sampleJPEG: Data {
        var d = Data([0xFF, 0xD8])
        let jfif: [UInt8] = [0x4A, 0x46, 0x49, 0x46, 0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00]
        d.append(contentsOf: [0xFF, 0xE0, 0x00, UInt8(jfif.count + 2)])
        d.append(contentsOf: jfif)
        d.append(contentsOf: [0xFF, 0xDB, 0x00, 0x04, 0x01, 0x02, 0xFF, 0xD9])
        return d
    }

    func testMotionPhotoInsertsXMPAfterAPP0AndAppendsVideo() throws {
        let video = Data(repeating: 0xAB, count: 1234)
        let file = try XCTUnwrap(MotionPhoto.assemble(jpeg: sampleJPEG, video: video,
                                                      presentationTimestampUs: 1_500_000))
        let bytes = [UInt8](file)
        // SOI 还在最前,APP0 原样保留,紧接着是 XMP APP1
        XCTAssertEqual(Array(bytes[0..<2]), [0xFF, 0xD8])
        XCTAssertEqual(Array(bytes[2..<4]), [0xFF, 0xE0])
        let app1 = 2 + 2 + 16
        XCTAssertEqual(Array(bytes[app1..<app1 + 2]), [0xFF, 0xE1])
        let header = Data(bytes[(app1 + 4)..<(app1 + 4 + 29)])
        XCTAssertEqual(header, MotionPhoto.xmpHeader)
        // 视频原样拼在末尾,XMP 里的长度与之相符
        XCTAssertEqual(file.suffix(video.count), video)
        let text = String(decoding: file, as: UTF8.self)
        XCTAssertTrue(text.contains("Item:Length=\"1234\""))
        XCTAssertTrue(text.contains("GCamera:MicroVideoOffset=\"1234\""))
        XCTAssertTrue(text.contains("MotionPhotoPresentationTimestampUs=\"1500000\""))
        // JPEG 部分以 EOI 结束,视频紧随其后
        let jpegEnd = file.count - video.count
        XCTAssertEqual(Array(bytes[(jpegEnd - 2)..<jpegEnd]), [0xFF, 0xD9])
    }

    func testMotionPhotoRejectsNonJPEG() {
        XCTAssertNil(MotionPhoto.assemble(jpeg: Data([0x89, 0x50, 0x4E, 0x47, 0, 0]),
                                          video: Data([1]), presentationTimestampUs: 0))
    }
}
