//
//  SoundRecorderView.swift
//  reminedo
//
//  커스텀 알림음 녹음 컨트롤(§3.3 확장). 편집 시트의 사운드 세그먼트에서 "녹음"을 고르면 그 아래에
//  뜬다. 세 상태를 표현한다: 녹음 전(마이크) → 녹음 중(타이머·파형·정지) → 녹음 완료(재생·다시 녹음·삭제).
//  물리 파일 수명은 RecordingStore(녹음/삭제)와 호출부(ReminderEditSheet: 원본 보존·오펀 정리)가 나눠 갖고,
//  이 뷰는 표현 + 사용자 액션 위임만 한다. side-effect는 fileName 바인딩과 콜백으로 흘린다.
//

import SwiftUI
import AVFoundation

struct SoundRecorderView: View {
    @Environment(RecordingStore.self) private var store

    /// 현재 녹음 파일명(드래프트/원본). nil이면 아직 녹음 없음.
    @Binding var fileName: String?
    /// 시트 오픈 시점의 원본 파일명 — 임시 드래프트만 즉시 삭제하고 원본은 보존(취소 시 복구)하기 위함.
    let originalFileName: String?
    /// 마이크 권한 거부 시 호출(호출부가 설정 안내 알림).
    var onPermissionDenied: () -> Void

    var body: some View {
        VStack(spacing: Tokens.Spacing.row) {
            if store.isRecording {
                recordingState
            } else if fileName != nil {
                recordedState
            } else {
                idleState
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    // MARK: - 상태별 뷰

    private var idleState: some View {
        VStack(spacing: 10) {
            circleButton(icon: "mic.fill", tint: Tokens.Palette.destructive, action: startRecording)
            Text(Strings.Edit.recordHint)
                .font(.footnote)
                .foregroundStyle(Tokens.Palette.textSecondary)
        }
    }

    private var recordingState: some View {
        VStack(spacing: Tokens.Spacing.row) {
            HStack(spacing: 8) {
                Circle()
                    .fill(Tokens.Palette.destructive)
                    .frame(width: 10, height: 10)
                Text(Strings.Edit.recording)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Tokens.Palette.destructive)
                Text(Strings.Edit.recordTimer(Int(store.elapsed), max: Int(RecordingStore.maxDuration)))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Tokens.Palette.textSecondary)
            }
            WaveformView(level: CGFloat(store.level))
            circleButton(icon: "stop.fill", tint: Tokens.Palette.destructive, action: stopRecording)
        }
    }

    private var recordedState: some View {
        VStack(spacing: Tokens.Spacing.row) {
            HStack(spacing: Tokens.Spacing.row) {
                Button(action: togglePlay) {
                    Image(systemName: store.isPlaying ? "stop.fill" : "play.fill")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(Tokens.Palette.background)
                        .frame(width: 44, height: 44)
                        .background(Tokens.Palette.accent, in: Circle())
                }
                .buttonStyle(.plain)
                WaveformView(level: 0.55)
                Text(Strings.Edit.recordDuration(Int(store.isPlaying ? store.elapsed : RecordingStore.maxDuration.rounded(.down))))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Tokens.Palette.textSecondary)
                    .opacity(store.isPlaying ? 1 : 0)   // 재생 중에만 경과 표시(정지 상태 길이는 미보관).
            }
            HStack(spacing: 10) {
                pillButton(icon: "mic.fill", title: Strings.Edit.recordAgain, tint: Tokens.Palette.accent, action: reRecord)
                pillButton(icon: "trash", title: Strings.Edit.recordDelete, tint: Tokens.Palette.destructive, action: deleteRecording)
            }
        }
    }

    // MARK: - 재사용 버튼

    private func circleButton(icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 26, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 72, height: 72)
                .background(tint.opacity(0.12), in: Circle())
                .overlay(Circle().strokeBorder(tint, lineWidth: 2))
        }
        .buttonStyle(.plain)
    }

    private func pillButton(icon: String, title: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .background(tint.opacity(0.12))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(tint.opacity(0.6), lineWidth: 1.2)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - 액션

    private func startRecording() {
        Task {
            switch store.permission {
            case .granted:
                break
            case .undetermined:
                guard await store.requestPermission() else { onPermissionDenied(); return }
            default:
                onPermissionDenied(); return
            }
            try? store.startRecording()
        }
    }

    private func stopRecording() {
        fileName = store.stopRecording()
    }

    private func togglePlay() {
        if store.isPlaying {
            store.stopPlayback()
        } else if let fileName {
            store.play(named: fileName)
        }
    }

    /// 다시 녹음: 현재 드래프트(원본 아님)를 즉시 지워 오펀을 막고, idle로 되돌린 뒤 곧바로 녹음 시작.
    private func reRecord() {
        discardDraftIfTemporary()
        fileName = nil
        startRecording()
    }

    private func deleteRecording() {
        store.stopPlayback()
        discardDraftIfTemporary()
        fileName = nil
    }

    /// 현재 파일이 원본과 다르면(=이번 세션 임시 녹음) 물리 파일을 즉시 삭제한다. 원본이면 보존.
    private func discardDraftIfTemporary() {
        if let current = fileName, current != originalFileName {
            store.delete(named: current)
        }
    }
}

/// 녹음/재생 표시용 파형. 고정 패턴 막대를 입력 레벨로 스케일해 "살아있는" 느낌을 준다(순수 표현).
struct WaveformView: View {
    var level: CGFloat = 0.5

    private let bars: [CGFloat] = [
        0.30, 0.60, 0.90, 0.50, 1.00, 0.40, 0.72, 0.35, 0.85, 0.50,
        0.95, 0.45, 0.62, 0.80, 0.40, 0.70, 0.52, 0.90, 0.35, 0.60,
    ]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(bars.enumerated()), id: \.offset) { _, h in
                Capsule()
                    .fill(Tokens.Palette.accent)
                    .frame(width: 3, height: max(4, 34 * h * (0.5 + level)))
            }
        }
        .frame(height: 40)
        .animation(.easeOut(duration: 0.12), value: level)
    }
}
