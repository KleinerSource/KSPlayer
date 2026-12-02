@testable import KSPlayer
import XCTest

final class SeekRegressionTest: XCTestCase {
    private var delegate: SeekReadyDelegate?

    @MainActor
    func testSeekCompletionCanImmediatelyStartAnotherSeek() async throws {
        let (item, url) = try await openItem()
        defer { item.shutdown(); try? FileManager.default.removeItem(at: url) }
        let completed = expectation(description: "回调内再次定位完成")
        item.seek(time: 0.5) { firstFinished in
            XCTAssertTrue(firstFinished)
            item.seek(time: 1.5) { secondFinished in
                XCTAssertTrue(secondFinished)
                completed.fulfill()
            }
        }
        await fulfillment(of: [completed], timeout: 5)
    }

    @MainActor
    func testRapidSeeksCompleteSupersededRequestsAndReachLatestTarget() async throws {
        let (item, url) = try await openItem()
        defer { item.shutdown(); try? FileManager.default.removeItem(at: url) }
        let targets: [TimeInterval] = [0.2, 1.8, 0.4, 1.8, 1.8, 1.2]
        let completed = expectation(description: "每次定位都回复")
        completed.expectedFulfillmentCount = targets.count
        var replies = Set<Int>()
        for (index, target) in targets.enumerated() {
            item.seek(time: target) { finished in
                XCTAssertTrue(replies.insert(index).inserted, "同一请求不能重复回复")
                if index == targets.count - 1 { XCTAssertTrue(finished) }
                completed.fulfill()
            }
        }
        await fulfillment(of: [completed], timeout: 5)
        XCTAssertEqual(item.currentPlaybackTime, 1.2, accuracy: 0.01)
    }

    @MainActor
    private func openItem() async throws -> (MEPlayerItem, URL) {
        let url = try await DeterministicMediaFixture.videoURL()
        let options = KSOptions()
        options.hardwareDecode = false
        // 保持 reader 受背压等待，不依赖测试机的解码速度或远端片源。
        options.maxBufferSize = 1
        let ready = expectation(description: "读取器就绪")
        delegate = SeekReadyDelegate(ready: ready)
        let item = MEPlayerItem(url: url, options: options)
        item.delegate = delegate
        item.prepareToPlay()
        await fulfillment(of: [ready], timeout: 5)
        let deadline = Date(timeIntervalSinceNow: 5)
        while item.packetBufferSize == 0, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThan(item.packetBufferSize, 0)
        return (item, url)
    }
}

private final class SeekReadyDelegate: MEPlayerDelegate {
    private let ready: XCTestExpectation

    init(ready: XCTestExpectation) { self.ready = ready }

    func sourceDidOpened(source _: MEPlayerItem) { ready.fulfill() }
    func sourceDidChange(source _: MEPlayerItem, loadingState _: LoadingState) {}
    func sourceDidChange(source _: MEPlayerItem, oldBitRate _: Int64, newBitrate _: Int64) {}
    func sourceDidFinished(source _: MEPlayerItem) {}
    func sourceDidFailed(source _: MEPlayerItem, error: NSError?) {
        if let error { XCTFail("播放失败：\(error)") }
    }
}
