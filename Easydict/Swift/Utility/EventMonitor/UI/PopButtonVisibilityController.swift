//
//  PopButtonVisibilityController.swift
//  Easydict
//
//  Created by tisfeng on 2025/xx/xx.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Carbon
import Foundation

// MARK: - PopButtonVisibilityController

/// Controls the visibility lifecycle for the pop button.
final class PopButtonVisibilityController {
    // MARK: Internal

    var dismissHandler: (() -> ())?

    var isPopButtonVisible: Bool = false
    var lastEvent: NSEvent?

    func resetScrollState() {
        movedY = 0
    }

    func resetState() {
        movedY = 0
        lastScrollWheelEventTimestamp = 0
        lastMouseMovedEventTimestamp = 0
        lastEvent = nil
    }

    func handleScrollWheel(_ event: NSEvent) {
        guard isPopButtonVisible else { return }
        guard shouldHandleEvent(
            timestamp: event.timestamp,
            lastTimestamp: &lastScrollWheelEventTimestamp,
            minimumInterval: Constants.scrollWheelThrottleInterval
        ) else { return }

        movedY += event.scrollingDeltaY
        if abs(movedY) > Constants.maxScrollDelta {
            dismissHandler?()
        }
    }

    func handleMouseMoved(_ event: NSEvent, isMouseInExpandedFrame: Bool) {
        guard isPopButtonVisible else { return }
        guard shouldHandleEvent(
            timestamp: event.timestamp,
            lastTimestamp: &lastMouseMovedEventTimestamp,
            minimumInterval: Constants.mouseMovedThrottleInterval
        ) else { return }

        if !isMouseInExpandedFrame {
            dismissHandler?()
        }
    }

    func shouldIgnoreDismiss() -> Bool {
        guard let event = lastEvent else { return false }
        return isCmdCEvent(event)
    }

    // MARK: Private

    private enum Constants {
        static let maxScrollDelta: CGFloat = 80
        static let scrollWheelThrottleInterval: TimeInterval = 0.05
        static let mouseMovedThrottleInterval: TimeInterval = 0.1
    }

    private var movedY: CGFloat = 0
    private var lastScrollWheelEventTimestamp: TimeInterval = 0
    private var lastMouseMovedEventTimestamp: TimeInterval = 0

    private func shouldHandleEvent(
        timestamp: TimeInterval,
        lastTimestamp: inout TimeInterval,
        minimumInterval: TimeInterval
    )
        -> Bool {
        if lastTimestamp == 0 || timestamp - lastTimestamp >= minimumInterval {
            lastTimestamp = timestamp
            return true
        }

        return false
    }

    private func isCmdCEvent(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown || event.type == .keyUp else {
            return false
        }
        let isCmdPressed = event.modifierFlags.contains(.command)
        let isCPressed = event.keyCode == kVK_ANSI_C
        return isCmdPressed && isCPressed
    }
}
