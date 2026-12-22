import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct PermissionStatus: Sendable, Equatable {
    public let accessibilityTrusted: Bool
    public let listenEventAccess: Bool

    public var isFullyGranted: Bool {
        accessibilityTrusted && listenEventAccess
    }

    public var summaryMessage: String {
        if isFullyGranted {
            return "All required macOS permissions are granted."
        }
        var missing: [String] = []
        if !accessibilityTrusted { missing.append("Accessibility") }
        if !listenEventAccess { missing.append("Input Monitoring (Listen Events)") }
        return "Missing permissions: \(missing.joined(separator: ", "))."
    }
}

@MainActor
public final class PermissionController: ObservableObject {
    @Published public private(set) var status: PermissionStatus

    public init() {
        self.status = Self.queryCurrentStatus()
    }

    public static func queryCurrentStatus() -> PermissionStatus {
        let ax = AXIsProcessTrusted()
        let listen = CGPreflightListenEventAccess()
        return PermissionStatus(
            accessibilityTrusted: ax,
            listenEventAccess: listen
        )
    }

    @discardableResult
    public func refresh() -> PermissionStatus {
        let current = Self.queryCurrentStatus()
        self.status = current
        return current
    }

    /// Prompts the user for Accessibility trust explicitly when they click Enable.
    public func requestAccessibilityPrompt() {
        let key = "AXTrustedCheckOptionPrompt" as CFString
        let options = [key: kCFBooleanTrue!] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        _ = refresh()
    }

    public func requestListenEventAccess() {
        _ = CGRequestListenEventAccess()
        _ = refresh()
    }

    public func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }
}
