import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// GarageBand UI automation helper for pre-edit-garageband.sh.
//
// Subcommands:
//   project-path                   Save the open GarageBand project (if dirty)
//                                  and print the POSIX path to its .band bundle.
//   replace-audio <wav-path>       Delete regions in the open GarageBand project,
//                                  drop <wav-path> onto Track 1 at bar 1, and save.
//   dump-ax                        Print relevant AX elements of GarageBand (debug).

let garageBandBundleID = "com.apple.garageband10"

var outputFilePath: String?
var errorFilePath: String?
var statusFilePath: String?

func writeText(_ text: String, to path: String) {
    try? text.write(toFile: path, atomically: true, encoding: .utf8)
}

func emitOutput(_ text: String) {
    if let p = outputFilePath {
        writeText(text + "\n", to: p)
    } else {
        print(text)
    }
}

func succeed() -> Never {
    if let p = statusFilePath {
        writeText("0\n", to: p)
    }
    exit(0)
}

func fail(_ message: String) -> Never {
    let line = "Error: \(message)\n"
    if let p = errorFilePath {
        writeText(line, to: p)
    } else {
        fputs(line, stderr)
    }
    if let p = statusFilePath {
        writeText("1\n", to: p)
    }
    exit(1)
}

func requireAccessibility() {
    if !AXIsProcessTrusted() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
        fail(
            "Device control permission is required to automate GarageBand. " +
            "Enable GarageBandPreEdit in System Settings > Privacy & Security > Device Control and Data Access, then run again."
        )
    }
}

func runningGarageBand() -> NSRunningApplication {
    guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: garageBandBundleID).first else {
        fail("GarageBand is not running. Open your project in GarageBand first.")
    }
    return app
}

// MARK: - Accessibility Helpers

func axAttr<T>(_ element: AXUIElement, _ attr: String) -> T? {
    var value: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(element, attr as CFString, &value)
    guard err == .success, let v = value as? T else { return nil }
    return v
}

func axString(_ element: AXUIElement, _ attr: String) -> String {
    axAttr(element, attr) ?? ""
}

func axBool(_ element: AXUIElement, _ attr: String) -> Bool? {
    guard let num: NSNumber = axAttr(element, attr) else { return nil }
    return num.boolValue
}

func axChildren(_ element: AXUIElement) -> [AXUIElement] {
    axAttr(element, kAXChildrenAttribute as String) ?? []
}

func axFrame(_ element: AXUIElement) -> CGRect? {
    var posRef: CFTypeRef?
    var sizeRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
          AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
          let posVal = posRef, let sizeVal = sizeRef,
          CFGetTypeID(posVal) == AXValueGetTypeID(),
          CFGetTypeID(sizeVal) == AXValueGetTypeID()
    else { return nil }

    var point = CGPoint.zero
    var size = CGSize.zero
    guard AXValueGetValue(posVal as! AXValue, .cgPoint, &point),
          AXValueGetValue(sizeVal as! AXValue, .cgSize, &size)
    else { return nil }

    return CGRect(origin: point, size: size)
}

func findProjectWindow(_ appElement: AXUIElement) -> (window: AXUIElement, docPath: String?) {
    var candidates: [AXUIElement] = []
    if let mainWin: AXUIElement = axAttr(appElement, kAXMainWindowAttribute as String) {
        candidates.append(mainWin)
    }
    if let focusedWin: AXUIElement = axAttr(appElement, kAXFocusedWindowAttribute as String) {
        candidates.append(focusedWin)
    }
    if let windows: [AXUIElement] = axAttr(appElement, kAXWindowsAttribute as String) {
        candidates.append(contentsOf: windows)
    }

    var fallbackWindow: AXUIElement?
    for win in candidates {
        let subrole = axString(win, kAXSubroleAttribute as String)
        if subrole == "AXStandardWindow" || fallbackWindow == nil {
            if fallbackWindow == nil { fallbackWindow = win }
        }
        let docStr = axString(win, kAXDocumentAttribute as String)
        if !docStr.isEmpty, let url = URL(string: docStr), url.isFileURL {
            let path = url.path.hasSuffix("/") ? String(url.path.dropLast()) : url.path
            return (win, path)
        }
    }

    if let win = fallbackWindow {
        return (win, nil)
    }
    fail("No open GarageBand project window found.")
}

func findMenuItem(_ appElement: AXUIElement, menuTitle: String, itemTitle: String, fallbackKey: String? = nil) -> AXUIElement? {
    guard let menuBar: AXUIElement = axAttr(appElement, kAXMenuBarAttribute as String) else { return nil }
    for barItem in axChildren(menuBar) {
        let title = axString(barItem, kAXTitleAttribute as String)
        if title != menuTitle { continue }
        for menu in axChildren(barItem) {
            for item in axChildren(menu) {
                let name = axString(item, kAXTitleAttribute as String)
                if name == itemTitle || name == "\(itemTitle)…" {
                    return item
                }
                if let key = fallbackKey {
                    let cmdChar = axString(item, "AXMenuItemCmdChar")
                    let mods: NSNumber? = axAttr(item, "AXMenuItemCmdModifiers")
                    // 0 means Command only in AXMenuItemCmdModifiers
                    if cmdChar.uppercased() == key.uppercased() && (mods == nil || mods!.intValue == 0) {
                        return item
                    }
                }
            }
        }
    }
    return nil
}

func saveProjectIfNeeded(_ appElement: AXUIElement, app: NSRunningApplication) {
    if let saveItem = findMenuItem(appElement, menuTitle: "File", itemTitle: "Save", fallbackKey: "S") {
        if axBool(saveItem, kAXEnabledAttribute as String) == true {
            app.activate(options: [.activateAllWindows])
            usleep(150_000)
            AXUIElementPerformAction(saveItem, kAXPressAction as CFString)
            let deadline = Date().addingTimeInterval(15.0)
            while Date() < deadline {
                usleep(150_000)
                if axBool(saveItem, kAXEnabledAttribute as String) == false {
                    break
                }
            }
            usleep(400_000)
        }
    }
}

func dismissDeleteSheetIfPresent(_ window: AXUIElement) {
    for child in axChildren(window) {
        if axString(child, kAXRoleAttribute as String) == "AXSheet" {
            // Prefer "Keep" so the original recorded file on disk is not permanently deleted
            var keepButton: AXUIElement?
            var fallbackButton: AXUIElement?
            walkAX(child, maxDepth: 6) { el, _ in
                guard axString(el, kAXRoleAttribute as String) == "AXButton" else { return }
                let title = axString(el, kAXTitleAttribute as String)
                if title == "Keep" {
                    keepButton = el
                } else if title == "OK" || title == "Delete" {
                    if fallbackButton == nil { fallbackButton = el }
                }
            }
            if let btn = keepButton ?? fallbackButton {
                AXUIElementPerformAction(btn, kAXPressAction as CFString)
            }
            usleep(300_000)
            return
        }
    }
}

func pressMenuItem(_ appElement: AXUIElement, menuTitle: String, itemTitle: String, fallbackKey: String? = nil) -> Bool {
    guard let item = findMenuItem(appElement, menuTitle: menuTitle, itemTitle: itemTitle, fallbackKey: fallbackKey),
          axBool(item, kAXEnabledAttribute as String) == true
    else { return false }
    return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
}

// MARK: - Finding Tracks Area Elements

struct TracksGeometry {
    let tracksContentsRect: CGRect
    let dropPoint: CGPoint
    let focusPoint: CGPoint
    let scrollArea: AXUIElement?
}

func walkAX(_ root: AXUIElement, maxDepth: Int = 14, visit: (AXUIElement, Int) -> Void) {
    func recurse(_ el: AXUIElement, _ depth: Int) {
        visit(el, depth)
        if depth >= maxDepth { return }
        for child in axChildren(el) {
            recurse(child, depth + 1)
        }
    }
    recurse(root, 0)
}

func findTracksGeometry(in window: AXUIElement) -> TracksGeometry {
    var tracksContentsEl: AXUIElement?
    var tracksContentsScrollArea: AXUIElement?
    var firstTrackBgRect: CGRect?
    var tracksGroupRect: CGRect?
    var largestLayoutAreaRect: CGRect?

    func search(_ el: AXUIElement, _ depth: Int, _ enclosingScroll: AXUIElement?) {
        let role = axString(el, kAXRoleAttribute as String)
        let desc = axString(el, kAXDescriptionAttribute as String)
        let title = axString(el, kAXTitleAttribute as String)
        let label = desc.isEmpty ? title : desc
        let lower = label.lowercased()

        let currentScroll = (role == "AXScrollArea") ? el : enclosingScroll

        if lower == "tracks contents" || lower.contains("tracks contents") {
            if tracksContentsEl == nil {
                tracksContentsEl = el
                tracksContentsScrollArea = currentScroll
            }
        } else if lower.contains("track background") {
            if let rect = axFrame(el), rect.width > 100 && rect.height > 20 {
                if firstTrackBgRect == nil || rect.minY < firstTrackBgRect!.minY {
                    firstTrackBgRect = rect
                }
            }
        } else if lower == "tracks" && (role == "AXGroup" || role == "AXSplitGroup") {
            if let rect = axFrame(el), rect.width > 200 && rect.height > 100 {
                tracksGroupRect = rect
            }
        } else if role == "AXLayoutArea" {
            if let rect = axFrame(el), rect.width > 250 && rect.height > 80 {
                if largestLayoutAreaRect == nil || (rect.width * rect.height) > (largestLayoutAreaRect!.width * largestLayoutAreaRect!.height) {
                    largestLayoutAreaRect = rect
                }
            }
        }

        if depth >= 14 { return }
        for child in axChildren(el) {
            search(child, depth + 1, currentScroll)
        }
    }

    search(window, 0, nil)

    // Determine visible bounds of the Tracks Contents viewport
    let scrollRect = tracksContentsScrollArea.flatMap { axFrame($0) }
    let contentsRect = tracksContentsEl.flatMap { axFrame($0) }
    let visibleTracksRect: CGRect

    if let sr = scrollRect, sr.width > 100 && sr.height > 60 {
        visibleTracksRect = sr
    } else if let cr = contentsRect, cr.width > 100 && cr.height > 60 {
        visibleTracksRect = cr
    } else if let lr = largestLayoutAreaRect {
        visibleTracksRect = lr
    } else if let tr = tracksGroupRect {
        // Tracks group includes ~260px of track headers on the left
        visibleTracksRect = CGRect(x: tr.minX + 270, y: tr.minY + 30, width: max(100, tr.width - 280), height: max(80, tr.height - 40))
    } else if let wr = axFrame(window) {
        visibleTracksRect = CGRect(x: wr.minX + 320, y: wr.minY + 130, width: max(100, wr.width - 360), height: max(100, wr.height - 200))
    } else {
        fail("Could not determine GarageBand window geometry.")
    }

    // Track 1 bar 1 target: left edge of visible Tracks Contents, vertically centered on Track 1
    let dropX = visibleTracksRect.minX + 8
    let dropY: CGFloat
    if let bg = firstTrackBgRect, bg.midY >= visibleTracksRect.minY && bg.midY <= visibleTracksRect.maxY {
        dropY = bg.midY
    } else {
        // Track 1 sits immediately below the timeline ruler (~24-40px from top of Tracks Contents)
        dropY = visibleTracksRect.minY + min(45, visibleTracksRect.height * 0.25)
    }

    let focusPoint = CGPoint(
        x: visibleTracksRect.minX + min(120, visibleTracksRect.width * 0.3),
        y: dropY
    )

    return TracksGeometry(
        tracksContentsRect: visibleTracksRect,
        dropPoint: CGPoint(x: dropX, y: dropY),
        focusPoint: focusPoint,
        scrollArea: tracksContentsScrollArea
    )
}

func resetHorizontalScroll(_ scrollArea: AXUIElement?) {
    guard let sa = scrollArea else { return }
    if let hBar: AXUIElement = axAttr(sa, kAXHorizontalScrollBarAttribute as String) {
        AXUIElementSetAttributeValue(hBar, kAXValueAttribute as CFString, NSNumber(value: 0.0))
    }
    if let vBar: AXUIElement = axAttr(sa, kAXVerticalScrollBarAttribute as String) {
        AXUIElementSetAttributeValue(vBar, kAXValueAttribute as CFString, NSNumber(value: 0.0))
    }
}

// MARK: - Synthetic Input Helpers

func postMouseClick(at point: CGPoint) {
    let src = CGEventSource(stateID: .hidSystemState)
    let move = CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)
    let down = CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left)
    let up = CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left)
    move?.post(tap: .cghidEventTap)
    usleep(40_000)
    down?.post(tap: .cghidEventTap)
    usleep(50_000)
    up?.post(tap: .cghidEventTap)
}

func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags = []) {
    let src = CGEventSource(stateID: .hidSystemState)
    let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
    let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
    down?.flags = flags
    up?.flags = flags
    down?.post(tap: .cghidEventTap)
    usleep(50_000)
    up?.post(tap: .cghidEventTap)
}

// MARK: - Native NSDraggingSession File Dropper

class FileDragView: NSView, NSDraggingSource {
    let fileURL: URL
    let onDragBegin: () -> Void
    let onDragEnd: (NSDragOperation) -> Void
    private var didStart = false

    init(frame: NSRect, fileURL: URL, onDragBegin: @escaping () -> Void, onDragEnd: @escaping (NSDragOperation) -> Void) {
        self.fileURL = fileURL
        self.onDragBegin = onDragBegin
        self.onDragEnd = onDragEnd
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard !didStart else { return }
        didStart = true

        let item = NSDraggingItem(pasteboardWriter: fileURL as NSURL)
        let icon = NSWorkspace.shared.icon(forFile: fileURL.path)
        item.setDraggingFrame(NSRect(x: 0, y: 0, width: 32, height: 32), contents: icon)

        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = false
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        return .copy
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        onDragBegin()
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        onDragEnd(operation)
    }
}

func quartzToCocoaPoint(_ p: CGPoint) -> NSPoint {
    let primaryHeight = NSScreen.screens.first?.frame.height ?? 1080
    return NSPoint(x: p.x, y: primaryHeight - p.y)
}

func performFileDrop(fileURL: URL, to dropPoint: CGPoint, startOffset: CGPoint = CGPoint(x: 90, y: 50)) -> Bool {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)

    let savedMouseLoc = CGEvent(source: nil)?.location

    let rawStart = CGPoint(x: dropPoint.x + startOffset.x, y: dropPoint.y + startOffset.y)
    let cocoaDrop = quartzToCocoaPoint(dropPoint)
    let targetScreen = NSScreen.screens.first { $0.frame.contains(cocoaDrop) } ?? NSScreen.screens.first
    let startPoint: CGPoint
    if let screen = targetScreen {
        let primaryHeight = NSScreen.screens.first?.frame.height ?? screen.frame.height
        let minX = screen.frame.minX + 30
        let maxX = screen.frame.maxX - 30
        let minY = primaryHeight - screen.frame.maxY + 30
        let maxY = primaryHeight - screen.frame.minY - 30
        startPoint = CGPoint(
            x: min(max(rawStart.x, minX), maxX),
            y: min(max(rawStart.y, minY), maxY)
        )
    } else {
        startPoint = rawStart
    }
    let winSize: CGFloat = 44
    let cocoaStart = quartzToCocoaPoint(startPoint)
    let winRect = NSRect(
        x: cocoaStart.x - winSize / 2,
        y: cocoaStart.y - winSize / 2,
        width: winSize,
        height: winSize
    )

    var dropAccepted = false
    var finished = false

    let window = NSWindow(
        contentRect: winRect,
        styleMask: [.borderless],
        backing: .buffered,
        defer: false
    )
    window.level = .screenSaver
    window.isOpaque = false
    window.backgroundColor = NSColor(white: 0.5, alpha: 0.01)
    window.ignoresMouseEvents = false
    window.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]

    let dragView = FileDragView(
        frame: NSRect(origin: .zero, size: winRect.size),
        fileURL: fileURL,
        onDragBegin: {
            // Get the tiny helper window out of the way so GarageBand receives the drop cleanly
            window.ignoresMouseEvents = true
            window.orderOut(nil)
        },
        onDragEnd: { operation in
            dropAccepted = !operation.isEmpty
            finished = true
            app.stop(nil)
            // Post a dummy event so NSApp.run exits immediately
            let dummy = NSEvent.otherEvent(
                with: .applicationDefined,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                subtype: 0,
                data1: 0,
                data2: 0
            )
            if let d = dummy { app.postEvent(d, atStart: true) }
        }
    )
    window.contentView = dragView
    window.orderFrontRegardless()

    // Drive the mouse from a background queue while NSApp runs the drag loop
    DispatchQueue.global(qos: .userInteractive).async {
        let src = CGEventSource(stateID: .hidSystemState)
        usleep(180_000)

        // Move over the tiny drag source window and press down
        CGEvent(mouseEventSource: src, mouseType: .mouseMoved, mouseCursorPosition: startPoint, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(60_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: startPoint, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(120_000)

        // Drag smoothly to the drop point in GarageBand
        let steps = 20
        for i in 1...steps {
            let t = CGFloat(i) / CGFloat(steps)
            let pt = CGPoint(
                x: startPoint.x + (dropPoint.x - startPoint.x) * t,
                y: startPoint.y + (dropPoint.y - startPoint.y) * t
            )
            CGEvent(mouseEventSource: src, mouseType: .leftMouseDragged, mouseCursorPosition: pt, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(15_000)
        }

        // Pause at drop target so GarageBand snaps to Bar 1 and highlights the lane
        usleep(280_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: dropPoint, mouseButton: .left)?.post(tap: .cghidEventTap)

        // Safety timeout in case drag never ends
        let deadline = Date().addingTimeInterval(5.0)
        while !finished && Date() < deadline {
            usleep(100_000)
        }
        if !finished {
            DispatchQueue.main.async {
                app.stop(nil)
            }
        }
    }

    app.run()

    if let oldLoc = savedMouseLoc {
        CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved, mouseCursorPosition: oldLoc, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    return dropAccepted
}

// MARK: - Subcommands

func cmdProjectPath() {
    requireAccessibility()
    let gb = runningGarageBand()
    let appEl = AXUIElementCreateApplication(gb.processIdentifier)

    // Save first so any freshly recorded audio is flushed into the .band bundle
    saveProjectIfNeeded(appEl, app: gb)

    let (_, docPath) = findProjectWindow(appEl)
    guard let path = docPath, !path.isEmpty else {
        fail("The open GarageBand project has not been saved yet. Save it first (Cmd+S), then run this shortcut again.")
    }
    guard FileManager.default.fileExists(atPath: path) else {
        fail("GarageBand project path does not exist on disk: \(path)")
    }
    emitOutput(path)
}

func cmdReplaceAudio(_ wavPath: String) {
    requireAccessibility()
    let absPath = URL(fileURLWithPath: wavPath).standardizedFileURL.path
    guard FileManager.default.fileExists(atPath: absPath) else {
        fail("Audio file not found: \(absPath)")
    }

    let gb = runningGarageBand()
    let appEl = AXUIElementCreateApplication(gb.processIdentifier)

    // Bring GarageBand to the front
    gb.activate(options: [.activateAllWindows])
    let activateDeadline = Date().addingTimeInterval(3.0)
    while !gb.isActive && Date() < activateDeadline {
        usleep(50_000)
    }
    usleep(250_000)

    let (window, _) = findProjectWindow(appEl)
    let geom = findTracksGeometry(in: window)

    // 1. Focus the Tracks area
    postMouseClick(at: geom.focusPoint)
    usleep(200_000)

    // 2. Select all regions and delete them
    if !pressMenuItem(appEl, menuTitle: "Edit", itemTitle: "Select All", fallbackKey: "A") {
        // Keycode 0 = 'a'
        postKey(0, flags: .maskCommand)
    }
    usleep(200_000)

    if !pressMenuItem(appEl, menuTitle: "Edit", itemTitle: "Delete") {
        // Keycode 51 = Backspace/Delete
        postKey(51)
    }
    usleep(350_000)
    dismissDeleteSheetIfPresent(window)

    // 3. Scroll back to Bar 1 and move playhead to the start (Return = keycode 36)
    resetHorizontalScroll(geom.scrollArea)
    postKey(36)
    usleep(250_000)

    // Re-read geometry in case deleting/scrolling shifted anything
    let dropGeom = findTracksGeometry(in: window)
    let fileURL = URL(fileURLWithPath: absPath)

    // 4. Drop the processed audio file onto Track 1 at Bar 1
    let accepted = performFileDrop(fileURL: fileURL, to: dropGeom.dropPoint)
    if !accepted {
        // Retry once slightly further right inside the Tracks Contents area
        usleep(250_000)
        let retryPoint = CGPoint(x: dropGeom.dropPoint.x + 18, y: dropGeom.dropPoint.y)
        let retryAccepted = performFileDrop(fileURL: fileURL, to: retryPoint)
        if !retryAccepted {
            fail("GarageBand did not accept the audio drop at (\(Int(dropGeom.dropPoint.x)), \(Int(dropGeom.dropPoint.y))). The processed file is ready at: \(absPath)")
        }
    }

    // 5. Give GarageBand time to import and generate the waveform overview, then save
    usleep(1_000_000)
    gb.activate(options: [.activateAllWindows])
    usleep(200_000)
    saveProjectIfNeeded(appEl, app: gb)
}

func cmdDumpAX() {
    requireAccessibility()
    let gb = runningGarageBand()
    let appEl = AXUIElementCreateApplication(gb.processIdentifier)
    let (window, docPath) = findProjectWindow(appEl)
    print("Document: \(docPath ?? "<nil>")")
    walkAX(window, maxDepth: 10) { el, depth in
        let role = axString(el, kAXRoleAttribute as String)
        let desc = axString(el, kAXDescriptionAttribute as String)
        let title = axString(el, kAXTitleAttribute as String)
        let frame = axFrame(el).map { "(\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height)))" } ?? ""
        if !desc.isEmpty || !title.isEmpty || role == "AXLayoutArea" || role == "AXScrollArea" {
            let indent = String(repeating: "  ", count: depth)
            print("\(indent)\(role) title=\"\(title)\" desc=\"\(desc)\" \(frame)")
        }
    }
}

// MARK: - Main

var positional: [String] = []
var i = 1
let rawArgs = CommandLine.arguments
while i < rawArgs.count {
    let a = rawArgs[i]
    if a == "--out", i + 1 < rawArgs.count {
        outputFilePath = rawArgs[i + 1]; i += 2
    } else if a == "--err", i + 1 < rawArgs.count {
        errorFilePath = rawArgs[i + 1]; i += 2
    } else if a == "--status", i + 1 < rawArgs.count {
        statusFilePath = rawArgs[i + 1]; i += 2
    } else {
        positional.append(a); i += 1
    }
}

guard positional.count >= 1 else {
    fail("Usage: GarageBandPreEdit <project-path | replace-audio <wav-path> | dump-ax>")
}

switch positional[0] {
case "project-path":
    cmdProjectPath()
    succeed()
case "replace-audio":
    guard positional.count == 2 else { fail("Usage: GarageBandPreEdit replace-audio <wav-path>") }
    cmdReplaceAudio(positional[1])
    succeed()
case "dump-ax":
    cmdDumpAX()
    succeed()
default:
    fail("Unknown command: \(positional[0])")
}
