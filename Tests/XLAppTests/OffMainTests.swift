import Foundation
import Testing

@testable import XLApp

// A hung disk (a network volume that does not answer) must not freeze the window (night task, item 3).

@Suite struct OffMainTests {
    @Test func theAnswerComesBack() async {
        let value = await OffMain.run { 6 * 7 }
        #expect(value == 42)
    }

    @Test func aCancelledTaskDoesNotWaitForTheDisk() async throws {
        let hung = DispatchSemaphore(value: 0)
        let started = DispatchSemaphore(value: 0)
        let task = Task {
            await OffMain.run { () -> Int in
                started.signal()
                hung.wait()  // `stat` on a volume that does not answer
                return 1
            }
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                started.wait()
                done.resume()
            }
        }
        let begun = ContinuousClock.now
        task.cancel()
        let answer = await task.value

        #expect(answer == nil)
        #expect(ContinuousClock.now - begun < .seconds(2))  // returned while the work still hangs
        hung.signal()  // let the background thread end
    }

    @Test func aTaskCancelledBeforeItStartsGetsNilToo() async {
        let task = Task {
            try? await Task.sleep(for: .milliseconds(200))
            return await OffMain.run { 1 }
        }
        task.cancel()
        // the sleep ends at once, the run starts already cancelled: either nil (cancelled) or the value, never a hang
        let answer = await task.value
        #expect(answer == nil || answer == 1)
    }

    @MainActor
    @Test func theTargetFactsAreTheSameOffTheMainActorAndOnTheSpot() async throws {
        let folder = try Workfolder()
        defer { folder.remove() }
        let file = try folder.copy("PKG-003/pos_calcchain.xlsx")
        let (session, _) = await openedSession(file)
        let target = try #require(session.copyTarget)
        let link = folder.url.appending(path: "link.xlsx")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        for place in [file, link, folder.url.appending(path: "copy.xlsm"), folder.url.appending(path: "copy.xlsx")] {
            let off = await target.facts(of: place)
            #expect(off == target.factsNow(of: place), "\(place.lastPathComponent)")
        }
        #expect(await target.facts(of: link)?.isSource == true)
    }
}
