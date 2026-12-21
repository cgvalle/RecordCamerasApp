import AVFoundation

/// macOS records cameras into QuickTime files only. This repackages a finished .mov as .mp4, like
/// the recordings from Windows and Linux. Video and sound are copied as they are, not re-encoded.
enum MP4 {
    /// Calls `completion` on the main queue with the .mp4, or with the untouched .mov if the file
    /// can't be an .mp4 (ProRes) or something went wrong. The .mov is only deleted once the .mp4 is complete.
    static func repackage(_ mov: URL, completion: @escaping (URL) -> Void) {
        Task.detached {
            let result = await convert(mov) ?? mov
            DispatchQueue.main.async { completion(result) }
        }
    }

    private static func convert(_ mov: URL) async -> URL? {
        let files = FileManager.default
        let mp4 = mov.deletingPathExtension().appendingPathExtension("mp4")
        // Hidden until it's complete.
        let part = mov.deletingLastPathComponent().appendingPathComponent(".\(mp4.lastPathComponent).part.mp4")
        let asset = AVURLAsset(url: mov, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard !files.fileExists(atPath: mp4.path),
              let (duration, tracks) = try? await asset.load(.duration, .tracks), !tracks.isEmpty,
              await canHold(tracks),
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough),
              export.supportedFileTypes.contains(.mp4) else { return nil }
        try? files.removeItem(at: part)
        defer { try? files.removeItem(at: part) }  // already renamed if all went well
        export.outputURL = part
        export.outputFileType = .mp4
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            export.exportAsynchronously { done.resume() }
        }
        guard export.status == .completed,
              let (newDuration, newTracks) = try? await AVURLAsset(url: part).load(.duration, .tracks),
              newTracks.filter({ $0.mediaType == .video || $0.mediaType == .audio }).count
                == tracks.filter({ $0.mediaType == .video || $0.mediaType == .audio }).count,
              abs(newDuration.seconds - duration.seconds) < 0.1,
              (try? files.moveItem(at: part, to: mp4)) != nil else { return nil }
        try? files.removeItem(at: mov)
        return mp4
    }

    /// Whether every track uses a format that .mp4 players expect.
    private static func canHold(_ tracks: [AVAssetTrack]) async -> Bool {
        let formats: Set<FourCharCode> = [kCMVideoCodecType_H264, kCMVideoCodecType_HEVC, kAudioFormatMPEG4AAC]
        for track in tracks where track.mediaType == .video || track.mediaType == .audio {
            guard let descriptions = try? await track.load(.formatDescriptions),
                  descriptions.allSatisfy({ formats.contains(CMFormatDescriptionGetMediaSubType($0)) }) else { return false }
        }
        return true
    }
}
