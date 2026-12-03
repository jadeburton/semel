//
//  ConfinedServicesTests.swift
//  SemelCLITests
//
//  What a confined run may ask of the system's services (B-172,
//  2026-12-03-semel-test-leaves-design.md): nothing that keeps state between runs, and the
//  few a package's media and file code needs (`ToolSandbox.allowedServices`), each checked
//  here to still answer, in a real process under the profile a test bundle's run has.
//

import Foundation
import SemelNodeKit
import XCTest

final class ConfinedServicesTests: XCTestCase {

    private var folder: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("semel-services-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    /// A `UserDefaults` suite set in one confined run is not there in the next: the
    /// preferences daemon, which would keep it in the user's own Library, is not reached.
    func test_aPreferenceSetInOneRunIsGoneInTheNext() throws {
        let probe = try ConditionsProbe(source: Self.preferencesSource, in: folder)
        let suite = "semel-confined-probe-\(UUID().uuidString)"
        let preferences = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Preferences/\(suite).plist")
        defer { try? FileManager.default.removeItem(at: preferences) }

        let first  = try probe.values(["PROBE_SUITE": suite], confined: true)
        let second = try probe.values(["PROBE_SUITE": suite], confined: true)

        XCTAssertEqual(first["before"], "false")
        XCTAssertEqual(first["after"], "true")
        XCTAssertEqual(second["before"], "false", "the first run's preference reached the second")
        XCTAssertFalse(FileManager.default.fileExists(atPath: preferences.path))
    }

    /// Each allowed service answers a confined run as it does when every service may be
    /// looked up: a video is written and a frame read back, AAC audio is written, and a file
    /// is excluded from backups. Compared with the same confinement and every service
    /// allowed, not with fixed answers or an unconfined run: macOS 26 lets no sandboxed
    /// process exclude a file from backups, whatever it may look up (a probe on the hosted
    /// image, 2026-12-03), while 27 does with `backupd`'s sandbox endpoint.
    func test_theAllowedServicesAnswerAsWithEveryServiceAllowed() throws {
        let probe = try ConditionsProbe(source: Self.mediaSource, in: folder)
        let everyService = ToolSandbox.confinementProfile.replacingOccurrences(of: "(deny mach-lookup)",
                                                                                with: "(allow mach-lookup)")
        XCTAssertNotEqual(everyService, ToolSandbox.confinementProfile)

        let free     = try probe.values(["PROBE_FOLDER": folder.appendingPathComponent("free").path],
                                        confined: true, profile: everyService)
        let confined = try probe.values(["PROBE_FOLDER": folder.appendingPathComponent("confined").path], confined: true)

        for route in ["video", "frame", "aac", "backup"] {
            XCTAssertNotNil(free[route], "\(route): \(free)")
            XCTAssertEqual(confined[route], free[route], "\(route), six services: \(confined), every one: \(free)")
        }
        XCTAssertEqual(confined["video"], "written", "\(confined)")
        XCTAssertEqual(confined["frame"], "64x64", "\(confined)")
    }

    /// Reads the suite's flag, sets it, and reads it again.
    private static let preferencesSource = #"""
        import Foundation

        let defaults = UserDefaults(suiteName: ProcessInfo.processInfo.environment["PROBE_SUITE"]!)!
        print("before\t\(defaults.bool(forKey: "set"))")
        defaults.set(true, forKey: "set")
        print("after\t\(defaults.bool(forKey: "set"))")

        """#

    /// Writes two frames of H.264, reads the first back, writes a second of AAC, and marks a
    /// file to be left out of backups; prints what came of each.
    private static let mediaSource = #"""
        import AVFoundation
        import Foundation

        let folder = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PROBE_FOLDER"]!)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        let movie = folder.appendingPathComponent("probe.mov")
        let writer = try AVAssetWriter(outputURL: movie, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 64,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 64,
        ])
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for index in 0..<2 {
            while !input.isReadyForMoreMediaData { usleep(1_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, adaptor.pixelBufferPool!, &buffer)
            adaptor.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30))
        }
        input.markAsFinished()
        let written = DispatchSemaphore(value: 0)
        writer.finishWriting { written.signal() }
        written.wait()
        print("video\t\(writer.status == .completed ? "written" : "failed: \(String(describing: writer.error))")")

        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: movie))
        if let image = try? generator.copyCGImage(at: .zero, actualTime: nil) {
            print("frame\t\(image.width)x\(image.height)")
        } else {
            print("frame\tnone")
        }

        let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
        let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 44_100)!
        pcm.frameLength = 44_100
        do {
            let audio = try AVAudioFile(forWriting: folder.appendingPathComponent("probe.m4a"),
                                        settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44_100,
                                                   AVNumberOfChannelsKey: 1])
            try audio.write(from: pcm)
            print("aac\twritten")
        } catch {
            print("aac\tfailed: \(error)")
        }

        var kept = folder.appendingPathComponent("kept")
        try Data("x".utf8).write(to: kept)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try kept.setResourceValues(values)
        kept.removeAllCachedResourceValues()
        let excluded = try kept.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup
        print("backup\t\(excluded == true ? "excluded" : "kept")")

        """#
}
