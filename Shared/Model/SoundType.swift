//
//  SoundType.swift
//  reminedo
//
//  알림 사운드(기본/무음). 볼륨 제어는 불가(§3.6).
//

import Foundation

enum SoundType: String, Codable, Sendable {
    case defaultSound
    case silent
    /// 사용자가 직접 녹음한 커스텀 알림음(§3.3 확장). 실제 파일명은 Reminder.customSoundFileName에 둔다
    /// (raw-value 열거형이라 연관값을 못 담으므로 파일명은 모델 필드로 분리). 파일은 <Library>/Sounds/에
    /// CAF(LPCM)로 저장돼 UNNotificationSound(named:)가 앱 사망 시에도 참조한다.
    case custom
}
