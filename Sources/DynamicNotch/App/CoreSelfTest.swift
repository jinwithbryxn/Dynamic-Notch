import Foundation
import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// `--module-selftest=core`: 여러 기능이 함께 쓰는 부품 검사 (명령 봉투, AppleScript 큐, 전원 목록, 미디어 어댑터, HTTP 받기, 녹화 감지, 에이전트 세션 주소, 스크린샷 파일 판별, 캡처 자동 복사, 블루투스 중복 연결 신호).
/// 네트워크 확인은 DMN_SELFTEST_NETWORK=1 일 때만.
enum CoreSelfTest {
    static func run() -> [String] {
        var lines = CommandEnvelope.selfTest()
        lines.append(appleScriptQueue())
        lines.append(contentsOf: powerSources())
        lines.append(mediaRemoteFeed())
        lines.append(contentsOf: httpFetch())
        lines.append(contentsOf: recordingCheck())
        lines.append(islandScale())
        lines.append(agentSessionLinks())
        lines.append(screenshotMarker())
        lines.append(screenshotAutoCopy())
        lines.append(bluetoothRepeatConnects())
        return lines
    }

    /// 블루투스 '연결됨' 신호: 한 번 붙을 때 몇 밀리초~2초 안에 거듭 오는 신호는 처음 것만 새 연결로 보고,
    /// 끊김 신호 뒤나 1분이 지난 뒤에는 다시 새 연결로 보는지. 기기마다 따로 센다.
    private static func bluetoothRepeatConnects() -> String {
        var d = BluetoothMonitor.ConnectDeduper()
        let t0 = Date()
        let a = "aa:bb:cc:dd:ee:01", b = "aa:bb:cc:dd:ee:02"
        var results = [d.isNewConnection(a, at: t0),                   // 첫 신호
                       d.isNewConnection(a, at: t0 + 0.005),           // 같은 연결 (5 ms 뒤)
                       d.isNewConnection(a, at: t0 + 1.6),             // 같은 연결 (1.6 s 뒤)
                       d.isNewConnection(b, at: t0 + 0.01)]            // 다른 기기
        d.disconnected(a)
        results.append(d.isNewConnection(a, at: t0 + 2))               // 끊긴 뒤 다시 연결
        results.append(d.isNewConnection(a, at: t0 + 2 + BluetoothMonitor.ConnectDeduper.window + 1))  // 끊김 신호를 놓친 채 1분 뒤
        guard results == [true, false, false, true, true, true] else { return "FAIL bluetooth repeat connects: \(results)" }
        return "PASS bluetooth repeat connects (repeats within a connection ignored; other device, after disconnect and after 60 s shown)"
    }

    /// 캡처하면 바로 복사: 파일로 저장된 실제 캡처만 대상이고, 클립보드에는 파일 주소와 PNG가 한 항목으로 들어가는지.
    /// 사용자의 클립보드 대신 이름을 붙인 임시 클립보드에 쓴다.
    private static func screenshotAutoCopy() -> String {
        let file = URL(fileURLWithPath: "/tmp/selftest-capture.png")
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        func shot(_ file: URL?, preview: Bool = false) -> ScreenshotMonitor.Shot {
            ScreenshotMonitor.Shot(data: png, date: Date(), fileURL: file, pasteboardCount: nil, isPreview: preview)
        }
        let decisions = [ScreenshotMonitor.shouldAutoCopy(shot(file), enabled: true),
                         ScreenshotMonitor.shouldAutoCopy(shot(file), enabled: false),
                         ScreenshotMonitor.shouldAutoCopy(shot(nil), enabled: true),
                         ScreenshotMonitor.shouldAutoCopy(shot(file, preview: true), enabled: true)]
        guard decisions == [true, false, false, false] else { return "FAIL screenshot auto copy: \(decisions)" }
        let pb = NSPasteboard(name: NSPasteboard.Name("com.dynamicnotch.selftest.\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        ScreenshotMonitor.write(png: png, fileURL: file, to: pb)
        let items = pb.pasteboardItems?.map { Set($0.types.map(\.rawValue)) } ?? []
        guard items == [["public.file-url", "public.png"]], pb.data(forType: .png) == png,
              pb.string(forType: .string) == nil else { return "FAIL screenshot auto copy: \(items)" }
        return "PASS screenshot auto copy (file captures only; file link and PNG in one item, no text)"
    }

    /// 스크린샷 파일 판별: 확장 속성이 없어도 이미지 안의 EXIF 사용자 설명 "Screenshot"으로 알아보고, 다른 이미지는 거르는지
    private static func screenshotMarker() -> String {
        func png(comment: String?) -> Data? {
            guard let context = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
                  let image = context.makeImage() else { return nil }
            let out = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
            var properties: [CFString: Any] = [:]
            if let comment { properties[kCGImagePropertyExifDictionary] = [kCGImagePropertyExifUserComment: comment] }
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            return CGImageDestinationFinalize(destination) ? out as Data : nil
        }
        guard let shot = png(comment: "Screenshot"), let plain = png(comment: nil), let other = png(comment: "Holiday") else {
            return "FAIL screenshot marker: could not make test images"
        }
        let results = [ScreenshotMonitor.hasScreenshotMarker(shot), ScreenshotMonitor.hasScreenshotMarker(plain),
                        ScreenshotMonitor.hasScreenshotMarker(other), ScreenshotMonitor.hasScreenshotMarker(Data("not an image".utf8))]
        guard results == [true, false, false, false] else { return "FAIL screenshot marker: \(results)" }
        return "PASS screenshot marker (EXIF comment found, plain, other comment and non-image refused)"
    }

    /// 완료 알림을 누르면 여는 세션 주소: 에이전트 앱이 받는 두 형식만 통과하고, 훅 쪽은 자기 데스크톱 앱 안에서 돌 때만 만드는지
    private static func agentSessionLinks() -> String {
        let accepted = ["claude://code/continue?session=local_0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0",
                        "codex://threads/019a2b3c-4d5e-7f60-8a1b-2c3d4e5f6a7b"]
        let refused = ["claude://code/continue?session=last", "claude://code/new?folder=/tmp",
                       "claude://code/continue?session=local_x&q=hi", "codex://threads/new",
                       "codex://threads/019a2b3c-4d5e-7f60-8a1b-2c3d4e5f6a7b?prompt=hi", "https://example.com",
                       "file:///Applications/Calculator.app", "claude://code/continue?session=local_a\nb",
                       "codex://threads/019a2b3c-4d5e-7f60-8a1b-2c3d4e5f6a7b\n"]
        let wrongIn = accepted.filter { AgentNotify.sessionLink($0) == nil }
        let wrongOut = refused.filter { AgentNotify.sessionLink($0) != nil }
        let env = ["CLAUDE_CODE_HOST_SESSION_ID": "local_0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0"]
        let thread = ["thread-id": "019a2b3c-4d5e-7f60-8a1b-2c3d4e5f6a7b"]
        let hook = [
            AgentNotify.sessionLink(.claude, hostBundle: "com.anthropic.claudefordesktop", environment: env, payload: [:]) == accepted[0],
            AgentNotify.sessionLink(.claude, hostBundle: "com.apple.Terminal", environment: env, payload: [:]) == nil,
            AgentNotify.sessionLink(.codex, hostBundle: "com.openai.codex", environment: [:], payload: thread) == accepted[1],
            AgentNotify.sessionLink(.codex, hostBundle: "com.googlecode.iterm2", environment: [:], payload: thread) == nil,
        ]
        guard wrongIn.isEmpty, wrongOut.isEmpty, !hook.contains(false) else {
            return "FAIL agent session links: refused \(wrongIn), let through \(wrongOut), hook cases \(hook)"
        }
        return "PASS agent session links (\(accepted.count) accepted, \(refused.count) refused, \(hook.count) hook cases)"
    }

    /// 아일랜드 글자 단계가 iOS 글자 크기 × 환산 비율(0.5pt 단위)과 같고, 작은 것부터 커지는지
    private static func islandScale() -> String {
        let cases = IslandText.allCases
        let off = cases.filter { abs($0.rawValue - ($0.iosSize * Island.scale * 2).rounded() / 2) > 0.01 }
        let ordered = zip(cases, cases.dropFirst()).allSatisfy { $0.rawValue < $1.rawValue }
        guard off.isEmpty, ordered else {
            return "FAIL island type scale: off \(off.map { "\($0)" }), ordered \(ordered)"
        }
        return "PASS island type scale (\(cases.count) steps, iOS sizes x \(String(format: "%.3f", Island.scale)))"
    }

    /// 녹화 도구 이름 거르기가 ps와 같은지, 평소 확인(화면 캡처 여부)이 프로세스 목록 읽기보다 가벼운지
    private static func recordingCheck() -> [String] {
        guard let watcher = RecordingMonitor.screenWatcherPresent else {
            return ["WARN screen watcher call missing: the recording check reads the process list every time"]
        }
        func ms(_ count: Int, _ body: () -> Void) -> Double {
            let start = DispatchTime.now().uptimeNanoseconds
            for _ in 0..<count { body() }
            return Double(DispatchTime.now().uptimeNanoseconds - start) / Double(count) / 1_000_000
        }
        var procs = (ui: false, cliVideo: false)
        let listMs = ms(50) { procs = RecordingMonitor.recorderProcesses() }
        var watched = false
        let watcherMs = ms(200) { watched = watcher() }
        let uid = String(getuid())
        let names = (ps("uid=,comm=") ?? "").split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, parts[0] == uid else { return nil }
            return (String(parts[1]) as NSString).lastPathComponent
        }
        let tool = names.contains("screencaptureui") || names.contains("QuickTime Player")
        return [
            String(format: "recording check: screen watched %@, watcher call %.3f ms, process list %.3f ms",
                   watched ? "yes" : "no", watcherMs, listMs),
            procs.ui == tool ? "PASS recorder process filter agrees with ps (capture tool \(tool ? "running" : "not running"))"
                             : "FAIL recorder process filter says \(procs.ui), ps says \(tool)",
            watcherMs < listMs ? "PASS the screen watcher check is cheaper than reading the process list"
                               : "WARN the screen watcher check is not cheaper than reading the process list",
        ]
    }

    /// 권한이 필요 없는 스크립트로, 큐 안에서 다시 불러도 멈추지 않는지 본다
    private static func appleScriptQueue() -> String {
        let sem = DispatchSemaphore(value: 0)
        var value: Int32?
        DispatchQueue.global().async {
            value = AppleScriptQueue.queue.sync { AppleScriptQueue.run("return 6 * 7").result?.int32Value }
            sem.signal()
        }
        let finished = sem.wait(timeout: .now() + 10) == .success
        return finished && value == 42 ? "PASS AppleScript queue runs scripts and does not deadlock when called from inside itself"
                                       : "FAIL AppleScript queue (finished \(finished), result \(String(describing: value)))"
    }

    private static func powerSources() -> [String] {
        let system = PowerSources.system()
        let hasBattery = system.contains { $0["Type"] as? String == "InternalBattery" }
        let battery = BatteryMonitor.read()
        return [
            "power sources: \(system.count) system (internal battery \(hasBattery ? "found" : "not found")), \(PowerSources.accessories().count) accessories",
            hasBattery == (battery != nil) ? "PASS battery reading agrees with the shared power source list (\(battery.map { "\($0.percent)%" } ?? "no battery"))"
                                           : "FAIL battery reading and power source list disagree",
        ]
    }

    /// 두 곳이 구독해도 어댑터 프로세스는 하나이고, 둘 다 놓으면 끝나는지
    private static func mediaRemoteFeed() -> String {
        guard MediaRemoteFeed.available else { return "WARN media adapter resources missing (run from the built app)" }
        let feed = MediaRemoteFeed.shared
        var started = ["a": 0, "b": 0]
        feed.subscribe("selftest-a") { if case .started = $0 { started["a", default: 0] += 1 } }
        feed.subscribe("selftest-b") { if case .started = $0 { started["b", default: 0] += 1 } }
        spin(1)
        let together = adapterChildren()
        feed.unsubscribe("selftest-a")
        let keptForB = feed.running
        feed.unsubscribe("selftest-b")
        spin(1)
        let after = adapterChildren()
        let ok = together == 1 && started["a"] == 1 && started["b"] == 1 && keptForB && !feed.running && after == 0
        return ok ? "PASS two subscribers share one adapter process, which ends when both leave"
                  : "FAIL adapter sharing: processes \(together) → \(after), started \(started), kept for second \(keptForB)"
    }

    private static func httpFetch() -> [String] {
        var lines: [String] = []
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("dmn-http-\(UUID().uuidString).txt")
        try? Data("hello".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        lines.append(HTTPFetch.data(file, timeout: 2, maxBytes: 100) == nil ? "PASS HTTP fetch refuses non-HTTP responses"
                                                                             : "FAIL HTTP fetch accepted a file URL")
        guard ProcessInfo.processInfo.environment["DMN_SELFTEST_NETWORK"] == "1",
              let url = URL(string: "https://api.github.com/repos/jinwithbryxn/Dynamic-Notch") else {
            lines.append("network fetch skipped (set DMN_SELFTEST_NETWORK=1)")
            return lines
        }
        let headers = ["User-Agent": "DynamicNotch-selftest"]
        let full = HTTPFetch.data(url, timeout: 10, maxBytes: 1_000_000, headers: headers)
        let small = HTTPFetch.data(url, timeout: 10, maxBytes: 10, headers: headers)
        lines.append(full != nil && small == nil ? "PASS HTTP fetch returns the body (\(full!.count) bytes) and drops it above the size limit"
                                                 : "FAIL HTTP fetch: full \(full?.count ?? -1), small \(small?.count ?? -1)")
        return lines
    }

    private static func spin(_ seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    }

    /// 이 프로세스가 띄운 mr_run.pl 개수
    private static func adapterChildren() -> Int {
        guard let out = ps("ppid=,command=") else { return -1 }
        let me = String(getpid())
        return out.split(separator: "\n").filter { line in
            let parts = line.split(separator: " ", maxSplits: 1)
            return parts.first.map(String.init) == me && line.contains("mr_run.pl")
        }.count
    }

    /// 모든 프로세스의 `ps -axo <fields>` 출력 (앞 공백은 지운다)
    private static func ps(_ fields: String) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", fields]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self).split(separator: "\n")
            .map { $0.drop(while: { $0 == " " }) }.joined(separator: "\n")
    }
}
