import AVFoundation

/// 映像と音声を1つのファイルに書き続ける。途中でカメラが替わっても止まらない。
/// すべて同じキュー（frameQueue）から呼ぶこと。
final class Recorder {
    let url: URL
    private let writer: AVAssetWriter
    private let videoSettings: [String: Any]
    private let audioInput: AVAssetWriterInput?
    private var videoInput: AVAssetWriterInput?
    private var width = 0
    private var height = 0
    private var lastTime = CMTime.invalid
    /// 手ブレ補正を使うと映像は音より遅れて届く。音は同じ時刻の映像が届くまで待たせる。
    private var waitingAudio: [CMSampleBuffer] = []
    private(set) var dropped = 0
    /// レンズを替えている間は映像だけ止める。再生時は直前のコマが続く。
    var paused = false

    init(url: URL, videoSettings: [String: Any], audioSettings: [String: Any]?) throws {
        self.url = url
        self.videoSettings = videoSettings
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        // 途中で落ちても、そこまでの映像が残るようにする
        writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) { writer.add(input); audioInput = input } else { audioInput = nil }
        } else {
            audioInput = nil
        }
    }

    var error: Error? { writer.status == .failed ? writer.error : nil }

    /// 最初のコマを書いたときだけ true
    func appendVideo(_ sample: CMSampleBuffer) -> Bool {
        guard !paused, let pixels = CMSampleBufferGetImageBuffer(sample) else { return false }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        let time = CMSampleBufferGetPresentationTimeStamp(sample)
        var first = false
        if videoInput == nil {
            guard writer.status == .unknown else { return false }
            width = w
            height = h
            var settings = videoSettings
            settings[AVVideoWidthKey] = w
            settings[AVVideoHeightKey] = h
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { return false }
            writer.add(input)
            videoInput = input
            guard writer.startWriting() else { return false }
            writer.startSession(atSourceTime: time)
            first = true
        }
        guard writer.status == .writing, w == width, h == height, let videoInput else { return false }
        if lastTime.isValid, time <= lastTime { return false }
        if videoInput.isReadyForMoreMediaData, videoInput.append(sample) { lastTime = time } else { dropped += 1 }
        drainAudio()
        return first
    }

    func appendAudio(_ sample: CMSampleBuffer) {
        guard audioInput != nil else { return }
        waitingAudio.append(sample)
        if waitingAudio.count > 500 { waitingAudio.removeFirst() }
        drainAudio()
    }

    private func drainAudio() {
        guard writer.status == .writing, lastTime.isValid, let audioInput else { return }
        while let next = waitingAudio.first, CMSampleBufferGetPresentationTimeStamp(next) <= lastTime, audioInput.isReadyForMoreMediaData {
            audioInput.append(next)
            waitingAudio.removeFirst()
        }
    }

    func noteDrop() { if !paused { dropped += 1 } }

    /// 保存できたら true
    func finish(_ done: @escaping (Bool, Error?) -> Void) {
        guard writer.status == .writing, lastTime.isValid else {
            let error = writer.error
            if writer.status == .writing { writer.cancelWriting() }
            done(false, error)
            return
        }
        drainAudio()
        videoInput?.markAsFinished()
        audioInput?.markAsFinished()
        let writer = self.writer
        writer.finishWriting { done(writer.status == .completed, writer.error) }
    }
}
