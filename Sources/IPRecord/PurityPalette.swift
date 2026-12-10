import AppKit
import IPRecordCore
import SwiftUI

enum PurityPalette {
  private static func adaptive(
    light: (Double, Double, Double), dark: (Double, Double, Double)
  ) -> NSColor {
    NSColor(name: nil) { appearance in
      let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
      let c = isDark ? dark : light
      return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
    }
  }

  /// 翡翠绿（80–100）：浅色下沉稳通透，深色下柔和亮泽
  static let emeraldNS = adaptive(light: (0.102, 0.620, 0.361), dark: (0.239, 0.839, 0.541))
  /// 暖琥珀（50–79）：浅色下清晰不发白，深色下温润金黄
  static let amberNS = adaptive(light: (0.800, 0.502, 0.039), dark: (0.980, 0.761, 0.220))
  /// 珊瑚红（0–49）：克制的告警色调，不刺眼
  static let coralNS = adaptive(light: (0.820, 0.220, 0.239), dark: (0.980, 0.420, 0.420))
  /// 晴空蓝（移动网络）
  static let azureNS = adaptive(light: (0.118, 0.471, 0.839), dark: (0.361, 0.659, 1.000))
  /// 靛青（机房 IP）：避免与琥珀黄／珊瑚红评分撞色
  static let indigoNS = adaptive(light: (0.357, 0.373, 0.780), dark: (0.545, 0.561, 1.000))
  /// 紫晶（代理／VPN）
  static let plumNS = adaptive(light: (0.545, 0.275, 0.784), dark: (0.753, 0.518, 0.988))

  static func nsColor(for tier: PurityColorTier) -> NSColor {
    switch tier {
    case .green: emeraldNS
    case .yellow: amberNS
    case .red: coralNS
    }
  }

  static func swiftUIColor(for tier: PurityColorTier?) -> Color {
    guard let tier else { return .secondary }
    return Color(nsColor: nsColor(for: tier))
  }

  static func swiftUIColor(for type: IPNetworkType?) -> Color {
    switch type {
    case .residential: Color(nsColor: emeraldNS)
    case .mobile: Color(nsColor: azureNS)
    case .datacenter: Color(nsColor: indigoNS)
    case .proxy: Color(nsColor: plumNS)
    case .unknown, .none: .secondary
    }
  }
}
