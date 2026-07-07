//
//  RecordingStore.swift
//  reminedo
//
//  커스텀 알림음 녹음·영속 서비스(§3.3 확장). AVAudioRecorder로 <Library>/Sounds/ 아래에
//  CAF(LPCM 16-bit mono 44.1kHz)로 녹음한다 — UNNotificationSound(named:)가 참조하는 위치·포맷이라
//  변환 없이 그대로 알림음이 되고, 앱이 죽어 있어도 iOS가 발화 시 이 파일을 재생한다.
//
//  · 알림음 제약: 최대 30초, LPCM/IMA4/µLaw/aLaw in aiff/caf/wav. 여기선 CAF+LPCM로 통일.
//  · 미리듣기(AVAudioPlayer)·마이크 권한·미터 레벨(파형 애니메이션)·경과 시간을 함께 관리한다.
//  · 환경 주입 단일 객체(ImageStore와 동류) — 편집 시트가 녹음 UI를 그린다.
//

import AVFoundation
import Foundation
import UIKit

@MainActor
@Observable
final class RecordingStore {
    /// 알림음 최대 길이(초). UNNotificationSound는 30초까지만 재생하므로 하드 캡.
    static let maxDuration: TimeInterval = 30

    /// 녹음 진행 상태.
    private(set) var isRecording = false
    /// 미리듣기 재생 상태.
    private(set) var isPlaying = false
    /// 녹음/재생 경과 시간(초).
    private(set) var elapsed: TimeInterval = 0
    /// 마이크 입력 레벨(0...1, 파형 애니메이션용).
    private(set) var level: Float = 0

    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var meterTimer: Timer?
    /// 이번 세션에서 만든 녹음 파일명(stopRecording이 반환).
    private var draftFileName: String?

    private let fileManager = FileManager.default

    // MARK: - 경로 (nonisolated static — NotificationService/AlarmAudioService가 액터 밖에서 참조)

    /// <Library>/Sounds/ — UNNotificationSound(named:)가 앱 번들과 함께 참조하는 커스텀 사운드 위치.
    /// FileManager 경로/존재확인은 스레드 안전이라 nonisolated로 열어 비-MainActor 경로에서도 쓴다.
    nonisolated static var soundsDirectory: URL {
        let fm = FileManager.default
        let library = fm.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let dir = library.appendingPathComponent("Sounds", isDirectory: true)
        if !fm.fileExists(atPath: dir.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    nonisolated static func soundURL(for fileName: String) -> URL {
        soundsDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    nonisolated static func exists(_ fileName: String?) -> Bool {
        guard let fileName, !fileName.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: soundURL(for: fileName).path)
    }

    var directory: URL { Self.soundsDirectory }
    func url(for fileName: String) -> URL { Self.soundURL(for: fileName) }
    func fileExists(named fileName: String?) -> Bool { Self.exists(fileName) }

    // MARK: - 권한

    /// 마이크 권한 요청. 첫 녹음 시도 시 호출한다.
    func requestPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }

    var permission: AVAudioApplication.recordPermission {
        AVAudioApplication.shared.recordPermission
    }

    // MARK: - 녹음

    /// 새 녹음 시작. 새 파일명("rec-{uuid}.caf")으로 <Library>/Sounds/에 LPCM CAF를 기록한다.
    /// 재생 중이면 먼저 멈춘다. 미터 타이머가 경과/레벨을 갱신하고 maxDuration에서 자동 정지한다.
    @discardableResult
    func startRecording() throws -> String {
        stopPlayback()
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try session.setActive(true)

        let name = "rec-\(UUID().uuidString).caf"
        // 번들 base_sound.caf와 동일 포맷(LPCM 16-bit mono 44.1kHz) — 알림음 호환.
        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 44_100.0,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let newRecorder = try AVAudioRecorder(url: url(for: name), settings: settings)
        newRecorder.isMeteringEnabled = true
        newRecorder.record()

        recorder = newRecorder
        draftFileName = name
        isRecording = true
        elapsed = 0
        level = 0
        startMeterTimer()
        return name
    }

    /// 녹음 정지. 완성된 파일명을 반환(없으면 nil). 세션은 비활성화한다.
    @discardableResult
    func stopRecording() -> String? {
        guard isRecording else { return draftFileName }
        recorder?.stop()
        recorder = nil
        stopMeterTimer()
        isRecording = false
        level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        return draftFileName
    }

    // MARK: - 미리듣기

    /// 저장된 녹음을 미리 재생. 재생이 끝나면 폴링 타이머가 isPlaying을 내린다.
    func play(named fileName: String) {
        stopPlayback()
        guard fileExists(named: fileName) else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default)
        try? session.setActive(true)
        guard let newPlayer = try? AVAudioPlayer(contentsOf: url(for: fileName)) else { return }
        newPlayer.prepareToPlay()
        newPlayer.play()
        player = newPlayer
        isPlaying = true
        startPlaybackTimer()
    }

    func stopPlayback() {
        player?.stop()
        player = nil
        isPlaying = false
        stopMeterTimer()
    }

    // MARK: - 삭제

    /// 단일 녹음 파일 삭제(best-effort). 알람 삭제·다시 녹음·데이터 삭제에서 호출.
    func delete(named fileName: String?) {
        guard let fileName, !fileName.isEmpty else { return }
        try? fileManager.removeItem(at: url(for: fileName))
    }

    /// <Library>/Sounds/ 전체 삭제(데이터 삭제용, §3.6). 다음 접근 시 디렉터리를 재생성한다.
    func deleteAll() {
        stopPlayback()
        try? fileManager.removeItem(at: directory)
    }

    // MARK: - 내부 타이머

    private func startMeterTimer() {
        stopMeterTimer()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickRecording() }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func tickRecording() {
        guard let recorder, isRecording else { return }
        recorder.updateMeters()
        // dB(-160...0) → 0...1로 정규화(파형 표시용).
        let power = recorder.averagePower(forChannel: 0)
        level = max(0, min(1, (power + 50) / 50))
        elapsed = recorder.currentTime
        if elapsed >= Self.maxDuration {
            _ = stopRecording()
        }
    }

    private func startPlaybackTimer() {
        stopMeterTimer()
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tickPlayback() }
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func tickPlayback() {
        guard let player else { return }
        elapsed = player.currentTime
        if !player.isPlaying {
            stopPlayback()
        }
    }

    private func stopMeterTimer() {
        meterTimer?.invalidate()
        meterTimer = nil
    }
}
