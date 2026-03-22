//
//  SelectionWorkflow.swift
//  Easydict
//
//  Created by tisfeng on 2025/xx/xx.
//  Copyright © 2025 izual. All rights reserved.
//

import AppKit
import Foundation

// MARK: - SelectionWorkflow

/// Orchestrates strategies for obtaining selected text.
final class SelectionWorkflow {
    // MARK: Internal

    var contextProvider: AppContextProvider?
    var systemUtility: SystemUtility?

    var isSelectedTextEditable: Bool = false

    var onStartMonitoringKeyboard: (() -> ())?
    var onBrowserURLUpdated: ((String?) -> ())?

    func cancelPendingWork() {
        if Thread.isMainThread {
            cancelPendingWorkOnMainThread()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.cancelPendingWorkOnMainThread()
            }
        }
    }

    func getSelectedTextSnapshot(completion: @escaping (SelectedTextSnapshot?) -> ()) {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.getSelectedTextSnapshot(completion: completion)
            }
            return
        }

        activeSnapshotRequestID &+= 1
        let requestID = activeSnapshotRequestID

        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil

        let frontmostApp = contextProvider?.frontmostApplication
        let frontmostBundleID = frontmostApp?.bundleIdentifier ?? ""

        logInfo("getSelectedText in App: \(String(describing: frontmostApp))")

        isSelectedTextEditable = false
        updateEndPoint()
        recordSelectTextInfoIfNeeded(bundleID: frontmostBundleID)

        guard let systemUtility else {
            completion(nil)
            return
        }

        let isFocusedTextField = systemUtility.isFocusedTextField()
        logInfo("Is focused text field: \(isFocusedTextField ? "YES" : "NO")")

        let finish: (SelectedTextSnapshot?, Bool) -> () = { [weak self] snapshot, editable in
            DispatchQueue.main.async {
                guard let self else { return }
                guard self.activeSnapshotRequestID == requestID else { return }

                self.activeSnapshotTask = nil
                self.isSelectedTextEditable = snapshot?.isEditable ?? editable
                completion(snapshot)
            }
        }

        activeSnapshotTask = Task { [weak self] in
            guard let self else { return }

            do {
                let text = try await systemUtility.getSelectedText(strategy: .accessibility)?.trim() ?? ""
                try Task.checkCancellation()

                let editable = systemUtility.isFocusedTextField()
                let isBrowser = AppleScriptTask.isBrowserSupportingAppleScript(frontmostBundleID)
                let preferAppleScript = MyConfiguration.shared.preferAppleScriptAPI

                if !text.isEmpty {
                    if MyConfiguration.shared.autoSelectText {
                        onStartMonitoringKeyboard?()
                    }

                    if !isBrowser || !preferAppleScript {
                        finish(
                            .init(
                                text: text,
                                selectTextType: .accessibility,
                                isEditable: editable
                            ),
                            editable
                        )
                        return
                    }
                }

                if contextProvider?.useAccessibilityForFirstTime() == true {
                    if AXIsProcessTrustedWithOptions([
                        kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true,
                    ] as CFDictionary) == false {
                        finish(nil, editable)
                        return
                    }
                }

                if isBrowser {
                    let snapshot = await getSelectedTextFromBrowser(
                        bundleID: frontmostBundleID,
                        accessibilityFallback: text
                    )
                    if Task.isCancelled { return }

                    finish(snapshot, snapshot?.isEditable ?? editable)
                    return
                }

                if text.isEmpty {
                    let snapshot = await handleForceGetSelectedTextOnAXError(axError: .success)
                    if Task.isCancelled { return }

                    finish(snapshot, snapshot?.isEditable ?? editable)
                    return
                }

                finish(
                    .init(text: text, selectTextType: .accessibility, isEditable: editable),
                    editable
                )
            } catch is CancellationError {
                return
            } catch let error as NSError {
                if Task.isCancelled { return }

                let axError = AXError(rawValue: Int32(error.code)) ?? .failure
                let editable = systemUtility.isFocusedTextField()
                let snapshot = await self.handleForceGetSelectedTextOnAXError(axError: axError)
                if Task.isCancelled { return }

                finish(snapshot, snapshot?.isEditable ?? editable)
            }
        }
    }

    func getSelectedText(completion: @escaping (String?) -> ()) {
        getSelectedTextSnapshot { snapshot in
            completion(snapshot?.text)
        }
    }

    func getSelectedText() async -> String? {
        await withCheckedContinuation { continuation in
            getSelectedText { text in
                continuation.resume(returning: text)
            }
        }
    }

    // MARK: Private

    private enum Constants {
        static let forceGetSelectedTextCooldown: TimeInterval = 0.35
        static let noCopyMenuItemCacheInterval: TimeInterval = 2
    }

    private var activeSnapshotTask: Task<(), Never>?
    private var activeSnapshotRequestID: UInt64 = 0

    private var contextUpdateTask: Task<(), Never>?
    private var contextUpdateRequestID: UInt64 = 0

    private var lastForceGetSelectedTextBundleID: String?
    private var lastForceGetSelectedTextTimestamp: TimeInterval = 0

    private var lastNoCopyMenuItemBundleID: String?
    private var lastNoCopyMenuItemTimestamp: TimeInterval = 0

    private func cancelPendingWorkOnMainThread() {
        activeSnapshotRequestID &+= 1
        activeSnapshotTask?.cancel()
        activeSnapshotTask = nil

        contextUpdateRequestID &+= 1
        contextUpdateTask?.cancel()
        contextUpdateTask = nil
    }

    private func updateEndPoint() {
        EventMonitor.shared.endPoint = NSEvent.mouseLocation
    }

    private func recordSelectTextInfoIfNeeded(bundleID: String) {
        guard AppleScriptTask.isBrowserSupportingAppleScript(bundleID) else {
            contextUpdateRequestID &+= 1
            contextUpdateTask?.cancel()
            contextUpdateTask = nil
            onBrowserURLUpdated?(nil)
            return
        }

        contextUpdateRequestID &+= 1
        let requestID = contextUpdateRequestID

        contextUpdateTask?.cancel()
        contextUpdateTask = Task { [weak self] in
            guard let self else { return }

            do {
                let urlString = try await AppleScriptTask.getCurrentTabURLFromBrowser(bundleID)
                if Task.isCancelled { return }

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    guard contextUpdateRequestID == requestID else { return }

                    contextUpdateTask = nil
                    onBrowserURLUpdated?(urlString)
                }
            } catch is CancellationError {
                return
            } catch {
                logError("Failed to get browser tab url: \(error)")
            }
        }
    }

    private func getSelectedTextFromBrowser(
        bundleID: String,
        accessibilityFallback: String
    ) async
        -> SelectedTextSnapshot? {
        do {
            let selectedText = try await AppleScriptTask.getSelectedTextFromBrowser(bundleID)
            try Task.checkCancellation()

            let trimmed = selectedText?.trim() ?? ""
            if !trimmed.isEmpty {
                let isEditable = systemUtility?.isFocusedTextField() ?? false
                return .init(text: trimmed, selectTextType: .appleScript, isEditable: isEditable)
            }

            logInfo("AppleScript get selected text is empty, try to use force get selected text for browser")
            return await tryForceGetSelectedText()
        } catch is CancellationError {
            return nil
        } catch {
            logError("Failed to get selected text from browser: \(error)")
            if !accessibilityFallback.isEmpty {
                logInfo("Fallback to use Accessibility selected text: \(accessibilityFallback)")
                let isEditable = systemUtility?.isFocusedTextField() ?? false
                return .init(
                    text: accessibilityFallback,
                    selectTextType: .accessibility,
                    isEditable: isEditable
                )
            }

            return await tryForceGetSelectedText()
        }
    }

    private func handleForceGetSelectedTextOnAXError(axError: AXError) async -> SelectedTextSnapshot? {
        if shouldForceGetSelectedText(axError: axError) {
            return await tryForceGetSelectedText()
        } else {
            return nil
        }
    }

    private func tryForceGetSelectedText() async -> SelectedTextSnapshot? {
        if isFrontmostAppSelf() {
            logInfo("Frontmost app is Easydict, skip force get selected text")
            return nil
        }

        let enableForce = MyConfiguration.shared.enableForceGetSelectedText
        logInfo("Enable force get selected text: \(enableForce ? "YES" : "NO")")
        guard enableForce else {
            return nil
        }

        let bundleID = contextProvider?.frontmostApplication?.bundleIdentifier ?? ""
        let currentTimestamp = Date().timeIntervalSinceReferenceDate
        if lastForceGetSelectedTextBundleID == bundleID,
           currentTimestamp - lastForceGetSelectedTextTimestamp < Constants.forceGetSelectedTextCooldown {
            logInfo("Skip force get selected text because the last attempt is still in cooldown")
            return nil
        }

        lastForceGetSelectedTextBundleID = bundleID
        lastForceGetSelectedTextTimestamp = currentTimestamp

        logInfo("Use force get selected text")

        if MyConfiguration.shared.forceGetSelectedTextType == .menuBarActionCopy {
            return await getSelectedTextByMenuBarActionCopyFirst()
        } else {
            return await getSelectedTextBySimulatedKeyFirst()
        }
    }

    private func getSelectedTextBySimulatedKey() async -> SelectedTextSnapshot? {
        logInfo("Get selected text by simulated key.")

        guard let contextProvider else {
            return nil
        }

        let frontmostTriggerType = contextProvider.frontmostAppTriggerType(
            forceGetSelectedTextType: .simulatedShortcutCopy
        )

        if !frontmostTriggerType.contains(EventMonitor.shared.triggerType) {
            logInfo(
                "Frontmost app trigger type does not contain current trigger type: \(EventMonitor.shared.triggerType)"
            )
            return nil
        }

        do {
            let selectedText = try await systemUtility?.getSelectedText(strategy: .shortcut)
            try Task.checkCancellation()

            logInfo("Get selected text by simulated key success: \(selectedText ?? "")")
            let isEditable = systemUtility?.isFocusedTextField() ?? false
            return .init(
                text: selectedText,
                selectTextType: .simulatedKey,
                isEditable: isEditable
            )
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
    }

    private func getSelectedTextByMenuBarActionCopy() async -> (String?, Error?) {
        logInfo("Get selected text by menu bar action copy")

        do {
            let selectedText = try await systemUtility?.getSelectedText(strategy: .menuAction)
            return (selectedText ?? nil, nil)
        } catch {
            return (nil, error)
        }
    }

    private func getSelectedTextBySimulatedKeyFirst() async -> SelectedTextSnapshot? {
        logInfo("Get selected text by simulated key first")

        if let snapshot = await getSelectedTextBySimulatedKey(),
           let text = snapshot.text?.trim(),
           !text.isEmpty {
            return snapshot
        }

        logError("Get selected text by simulated key is empty, try to use menu bar action copy")

        let (text, _) = await getSelectedTextByMenuBarActionCopy()
        guard let trimmed = text?.trim(), !trimmed.isEmpty else {
            return nil
        }

        let isEditable = systemUtility?.isFocusedTextField() ?? false
        return .init(
            text: trimmed,
            selectTextType: .menuBarActionCopy,
            isEditable: isEditable
        )
    }

    private func getSelectedTextByMenuBarActionCopyFirst() async -> SelectedTextSnapshot? {
        logInfo("Get selected text by menu bar action copy first")

        guard let contextProvider else {
            return nil
        }

        let frontmostTriggerType = contextProvider.frontmostAppTriggerType(
            forceGetSelectedTextType: .menuBarActionCopy
        )

        if !frontmostTriggerType.contains(EventMonitor.shared.triggerType) {
            logInfo(
                "Frontmost app trigger type does not contain current trigger type: \(EventMonitor.shared.triggerType)"
            )
            return nil
        }

        let (text, error) = await getSelectedTextByMenuBarActionCopy()
        let trimmed = text?.trim() ?? ""
        if !trimmed.isEmpty {
            logInfo("Get selected text by menu bar action copy success: \(trimmed)")
            let isEditable = systemUtility?.isFocusedTextField() ?? false
            return .init(
                text: trimmed,
                selectTextType: .menuBarActionCopy,
                isEditable: isEditable
            )
        }

        if let error {
            logError("Failed to get selected text by menu bar action copy: \(error)")
        }

        if hasNoEnabledCopyMenuItemRecently() || systemUtility?.hasEnabledCopyMenuItem() == false {
            logError("Has no enabled copy menu item, try to use simulated key to get selected text")
            rememberNoEnabledCopyMenuItem()
            return await getSelectedTextBySimulatedKey()
        }

        logError(
            "Get selected text by menu bar action copy is empty, and app has copy menu item, return empty text"
        )
        return nil
    }

    private func shouldForceGetSelectedText(axError: AXError) -> Bool {
        let enableForce = MyConfiguration.shared.enableForceGetSelectedText
        logInfo("Enable force get selected text: \(enableForce ? "YES" : "NO")")
        guard enableForce else { return false }

        let application = contextProvider?.frontmostApplication
        let bundleID = application?.bundleIdentifier ?? ""
        if isFrontmostAppSelf() {
            logInfo("Frontmost app is Easydict, skip force get selected text")
            return false
        }

        if axError == .noValue {
            logInfo("error: kAXErrorNoValue, unsupported Accessibility App: \(String(describing: application))")
            logError("This error type allow force get selected text")
            return true
        }

        let allowedAppErrorDict: [AXError: [String]] = [
            .success: [
                "com.microsoft.VSCode",
                "com.jetbrains.intellij.ce",
                "com.foxitsoftware.FoxitReaderLite",
                "com.foxit-software.Foxit.PDF.Reader",
                "com.foxit-software.Foxit.PDF.Editor",
                AppBundleIDs.books,
            ],
            .attributeUnsupported: [
                "com.sublimetext.4",
                "com.microsoft.Word",
                "com.microsoft.Powerpoint",
                AppBundleIDs.weChat,
                "com.readdle.PDFExpert-Mac",
                "org.zotero.zotero",
                "com.apple.iWork.Pages",
                "com.apple.iWork.Keynote",
                "com.apple.iWork.Numbers",
                "com.apple.freeform",
                "org.mozilla.firefox",
                "com.openai.chat",
            ],
            .failure: [
                "com.apple.dt.Xcode",
            ],
        ]

        if let bundleIDs = allowedAppErrorDict[axError], bundleIDs.contains(bundleID) {
            logError("Allow force get selected text: \(axError), \(String(describing: application))")
            return true
        }

        if EventMonitor.shared.actionType == .shortcutQuery {
            logInfo("Fallback to use force get selected text for shortcut query")
            logError(
                "Maybe need to add it to allowed app error list dict: \(axError), \(String(describing: application))"
            )
            return true
        }

        logInfo("After check axError: \(axError), not use force get selected text: \(String(describing: application))")
        return false
    }

    private func isFrontmostAppSelf() -> Bool {
        let easydictBundleID = Bundle.main.bundleIdentifier ?? ""
        let frontmostBundleID = contextProvider?.frontmostApplication?.bundleIdentifier ?? ""
        return !easydictBundleID.isEmpty && easydictBundleID == frontmostBundleID
    }

    private func hasNoEnabledCopyMenuItemRecently() -> Bool {
        let bundleID = contextProvider?.frontmostApplication?.bundleIdentifier ?? ""
        guard !bundleID.isEmpty else { return false }

        return lastNoCopyMenuItemBundleID == bundleID
            && Date().timeIntervalSinceReferenceDate - lastNoCopyMenuItemTimestamp < Constants
            .noCopyMenuItemCacheInterval
    }

    private func rememberNoEnabledCopyMenuItem() {
        let bundleID = contextProvider?.frontmostApplication?.bundleIdentifier ?? ""
        guard !bundleID.isEmpty else { return }

        lastNoCopyMenuItemBundleID = bundleID
        lastNoCopyMenuItemTimestamp = Date().timeIntervalSinceReferenceDate
    }
}
