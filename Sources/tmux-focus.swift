import Cocoa
import Foundation

// MARK: - Configuration

struct Config {
    var tmuxPath: String = "/opt/homebrew/bin/tmux"
    var paddingX: CGFloat = 8
    var paddingY: (top: CGFloat, bottom: CGFloat) = (6, 4)
    var titleBarHeight: CGFloat = 28
    var throttleHz: Double = 20
    var layoutRefreshInterval: TimeInterval = 2.0

    var throttleInterval: TimeInterval { 1.0 / throttleHz }
}

func parseConfig() -> Config {
    var config = Config()

    // Auto-detect tmux path
    if let path = shell("/usr/bin/which tmux") {
        config.tmuxPath = path
    }

    // Parse Ghostty config for padding values
    let ghosttyConfigPaths = [
        "\(NSHomeDirectory())/.config/ghostty/config",
        "\(NSHomeDirectory())/Library/Application Support/com.mitchellh.ghostty/config",
    ]

    for path in ghosttyConfigPaths {
        guard let contents = try? String(contentsOfFile: path, encoding: .utf8) else { continue }
        for line in contents.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#") else { continue }
            let parts = trimmed.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { continue }

            switch parts[0] {
            case "window-padding-x":
                if let val = Double(parts[1]) {
                    config.paddingX = CGFloat(val)
                }
            case "window-padding-y":
                // Format: "6" or "6,4" (top,bottom)
                let vals = parts[1].split(separator: ",").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                if vals.count == 1 {
                    config.paddingY = (CGFloat(vals[0]), CGFloat(vals[0]))
                } else if vals.count == 2 {
                    config.paddingY = (CGFloat(vals[0]), CGFloat(vals[1]))
                }
            default:
                break
            }
        }
        break  // Found config, stop looking
    }

    // CLI overrides
    let args = CommandLine.arguments
    for i in 0..<args.count {
        switch args[i] {
        case "--tmux":
            if i + 1 < args.count { config.tmuxPath = args[i + 1] }
        case "--padding-x":
            if i + 1 < args.count, let v = Double(args[i + 1]) { config.paddingX = CGFloat(v) }
        case "--padding-y":
            if i + 1 < args.count {
                let vals = args[i + 1].split(separator: ",").compactMap { Double($0) }
                if vals.count == 1 { config.paddingY = (CGFloat(vals[0]), CGFloat(vals[0])) }
                else if vals.count == 2 { config.paddingY = (CGFloat(vals[0]), CGFloat(vals[1])) }
            }
        case "--hz":
            if i + 1 < args.count, let v = Double(args[i + 1]) { config.throttleHz = v }
        default:
            break
        }
    }

    return config
}

// MARK: - Tmux Pane

struct TmuxPane {
    let id: String
    let left: Int
    let top: Int
    let width: Int
    let height: Int

    func contains(col: Int, row: Int) -> Bool {
        col >= left && col < left + width && row >= top && row < top + height
    }
}

// MARK: - Shell Helper

func shell(_ command: String) -> String? {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/bash")
    task.arguments = ["-c", command]
    let pipe = Pipe()
    task.standardOutput = pipe
    task.standardError = FileHandle.nullDevice
    do {
        try task.run()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    } catch {
        return nil
    }
}

// MARK: - Tmux Queries

var tmuxPath = ""

func isTmuxRunning() -> Bool {
    shell("\(tmuxPath) list-sessions 2>/dev/null") != nil
}

func getTmuxDimensions() -> (cols: Int, rows: Int)? {
    guard let output = shell("\(tmuxPath) display-message -p '#{window_width}:#{window_height}'") else {
        return nil
    }
    let parts = output.split(separator: ":")
    guard parts.count == 2, let cols = Int(parts[0]), let rows = Int(parts[1]) else {
        return nil
    }
    return (cols, rows)
}

func getTmuxPanes() -> [TmuxPane] {
    guard let output = shell("\(tmuxPath) list-panes -F '#{pane_id}:#{pane_left}:#{pane_top}:#{pane_width}:#{pane_height}'") else {
        return []
    }
    return output.split(separator: "\n").compactMap { line in
        let parts = line.split(separator: ":")
        guard parts.count == 5,
              let left = Int(parts[1]),
              let top = Int(parts[2]),
              let width = Int(parts[3]),
              let height = Int(parts[4]) else { return nil }
        return TmuxPane(id: String(parts[0]), left: left, top: top, width: width, height: height)
    }
}

func getActivePaneId() -> String? {
    shell("\(tmuxPath) display-message -p '#{pane_id}'")
}

func selectPane(_ id: String) {
    _ = shell("\(tmuxPath) select-pane -t \(id)")
}

// MARK: - Ghostty Window Detection

struct WindowInfo {
    let x: CGFloat
    let y: CGFloat
    let width: CGFloat
    let height: CGFloat
}

func getGhosttyWindow() -> WindowInfo? {
    guard let windowList = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
        return nil
    }

    for window in windowList {
        guard let ownerName = window[kCGWindowOwnerName as String] as? String,
              ownerName == "Ghostty",
              let layer = window[kCGWindowLayer as String] as? Int,
              layer == 0,
              let bounds = window[kCGWindowBounds as String] as? [String: CGFloat],
              let x = bounds["X"],
              let y = bounds["Y"],
              let w = bounds["Width"],
              let h = bounds["Height"],
              w > 100, h > 100
        else { continue }

        return WindowInfo(x: x, y: y, width: w, height: h)
    }
    return nil
}

// MARK: - Coordinate Mapping

func mouseToCell(
    mouseX: CGFloat, mouseY: CGFloat,
    window: WindowInfo,
    tmuxCols: Int, tmuxRows: Int,
    config: Config
) -> (col: Int, row: Int)? {
    let contentX = window.x + config.paddingX
    let contentY = window.y + config.titleBarHeight + config.paddingY.top
    let contentWidth = window.width - 2 * config.paddingX
    let contentHeight = window.height - config.titleBarHeight - config.paddingY.top - config.paddingY.bottom

    guard contentWidth > 0, contentHeight > 0 else { return nil }

    let cellWidth = contentWidth / CGFloat(tmuxCols)
    let cellHeight = contentHeight / CGFloat(tmuxRows)

    guard cellWidth > 0, cellHeight > 0 else { return nil }

    let col = Int((mouseX - contentX) / cellWidth)
    let row = Int((mouseY - contentY) / cellHeight)

    guard col >= 0, col < tmuxCols, row >= 0, row < tmuxRows else { return nil }

    return (col, row)
}

// MARK: - Main

func printUsage() {
    print("""
    tmux-focus — focus-follows-mouse for tmux panes in Ghostty

    Usage:
      tmux-focus              Start the daemon
      tmux-focus --stop       Stop the running daemon

    Options:
      --tmux <path>           Path to tmux binary (auto-detected)
      --padding-x <px>        Ghostty window-padding-x (reads from config)
      --padding-y <top,bot>   Ghostty window-padding-y (reads from config)
      --hz <number>           Mouse polling rate (default: 20)
      --help                  Show this help

    The daemon auto-reads your Ghostty config for padding values.
    It only activates when Ghostty is frontmost and tmux has 2+ panes.
    """)
}

func main() {
    if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("-h") {
        printUsage()
        exit(0)
    }

    if CommandLine.arguments.contains("--stop") {
        _ = shell("pkill -f 'tmux-focus$' 2>/dev/null")
        print("tmux-focus stopped")
        exit(0)
    }

    let config = parseConfig()
    tmuxPath = config.tmuxPath

    // Check if already running
    if let output = shell("pgrep -f 'tmux-focus$' | grep -v \(ProcessInfo.processInfo.processIdentifier)"),
       !output.isEmpty {
        print("tmux-focus is already running")
        exit(1)
    }

    guard isTmuxRunning() else {
        print("tmux is not running")
        exit(1)
    }

    print("tmux-focus: monitoring (pid \(ProcessInfo.processInfo.processIdentifier), padding: x=\(Int(config.paddingX)) y=\(Int(config.paddingY.top)),\(Int(config.paddingY.bottom)))")

    var lastPaneId = getActivePaneId() ?? ""
    var cachedPanes: [TmuxPane] = []
    var cachedDims: (cols: Int, rows: Int) = (0, 0)
    var lastLayoutRefresh: Date = .distantPast
    var lastMouseEvent: Date = .distantPast

    NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved]) { event in
        let now = Date()

        guard now.timeIntervalSince(lastMouseEvent) >= config.throttleInterval else { return }
        lastMouseEvent = now

        guard let frontApp = NSWorkspace.shared.frontmostApplication,
              frontApp.localizedName == "Ghostty" else { return }

        guard isTmuxRunning() else { return }

        if now.timeIntervalSince(lastLayoutRefresh) >= config.layoutRefreshInterval {
            cachedPanes = getTmuxPanes()
            if let dims = getTmuxDimensions() {
                cachedDims = dims
            }
            lastLayoutRefresh = now
        }

        guard cachedDims.cols > 0, cachedDims.rows > 0, !cachedPanes.isEmpty else { return }
        guard cachedPanes.count > 1 else { return }

        guard let window = getGhosttyWindow() else { return }

        guard let screen = NSScreen.main else { return }
        let mouseX = event.locationInWindow.x
        let mouseY = screen.frame.height - event.locationInWindow.y

        guard let cell = mouseToCell(
            mouseX: mouseX, mouseY: mouseY,
            window: window,
            tmuxCols: cachedDims.cols, tmuxRows: cachedDims.rows,
            config: config
        ) else { return }

        for pane in cachedPanes {
            if pane.contains(col: cell.col, row: cell.row) {
                if pane.id != lastPaneId {
                    selectPane(pane.id)
                    lastPaneId = pane.id
                }
                break
            }
        }
    }

    NSApplication.shared.run()
}

main()
