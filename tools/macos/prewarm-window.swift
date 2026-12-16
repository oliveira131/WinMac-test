import AppKit
import Darwin

// This process only observes the log. Closing it leaves the offline build running.
final class Prewarm: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 490, height: 180),
                         styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
    let stage = NSTextField(labelWithString: "Reading shader pack")
    let percent = NSTextField(labelWithString: "")
    let counts = NSTextField(labelWithString: "Checking the local cache…")
    let detail = NSTextField(labelWithString: "The first run can take a while.")
    let bar = NSProgressIndicator()
    let file: FileHandle
    let parent: pid_t
    var pending = Data()
    var finished = false
    var totalSteps = 1
    var isPrebuild = false
    var willLaunch = false
    var stageStart = Date()
    var hasDeterminateProgress = false
    var prebuildSummary: String?
    var shaderSummary: String?
    let ansiPattern = try! NSRegularExpression(pattern: #"\x1B\[[0-9;]*[A-Za-z]"#)
    let containerPattern = try! NSRegularExpression(pattern: #"(\d+) of (\d+) containers"#)
    let metalProgressPattern = try! NSRegularExpression(pattern: #";\s*metal:\s*(\d+)\s+IR,\s*(\d+)\s+compute"#)
    let containersDonePattern = try! NSRegularExpression(pattern: #"^containers\s+(\d+)\s+in\s+([0-9.]+)\s*s:\s*(\d+)\s+already cached,\s*(\d+)\s+translated"#)
    let capturePattern = try! NSRegularExpression(pattern: #"blueprints=(\d+)\s+containers=(\d+)"#)
    let prebuildPattern = try! NSRegularExpression(pattern: #"prebuild:\s+(\d+)/(\d+)\s+\([^)]+\)\s+built=(\d+)\s+refused=(\d+)\s+([0-9.]+/s)"#)
    let prebuildDonePattern = try! NSRegularExpression(pattern: #"prebuild done in ([0-9.]+s): built=(\d+), already_prebuilt=(\d+), refused=(\d+)"#)

    init(file: FileHandle, parent: pid_t) {
        self.file = file
        self.parent = parent
        super.init()
        panel.title = "WinMac • Shader pack"
        panel.delegate = self
        panel.isReleasedWhenClosed = false
        let content = panel.contentView!
        let heading = NSStackView(views: [stage, NSView(), percent])
        stage.font = .systemFont(ofSize: 19, weight: .semibold)
        percent.font = .monospacedDigitSystemFont(ofSize: 16, weight: .medium)
        percent.textColor = .controlAccentColor
        counts.font = .monospacedDigitSystemFont(ofSize: 13, weight: .regular)
        detail.textColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: 12)
        detail.lineBreakMode = .byWordWrapping
        detail.maximumNumberOfLines = 2
        bar.style = .bar
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        let stack = NSStackView(views: [heading, bar, counts, detail])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            stack.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            heading.widthAnchor.constraint(equalTo: stack.widthAnchor),
            bar.widthAnchor.constraint(equalTo: stack.widthAnchor),
            detail.widthAnchor.constraint(equalTo: stack.widthAnchor)
        ])
        panel.center()
    }

    func formatElapsed(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    func update(_ rawLine: String) {
        let rawText = rawLine as NSString
        let line = ansiPattern.stringByReplacingMatches(
            in: rawLine,
            range: NSRange(location: 0, length: rawText.length),
            withTemplate: ""
        )
        if line.hasPrefix("WINMAC_STEPS ") {
            if let n = Int(line.dropFirst("WINMAC_STEPS ".count).trimmingCharacters(in: .whitespaces)), n >= 1 {
                totalSteps = n
            }
            return
        }
        if line == "WINMAC_LAUNCH 1" {
            willLaunch = true
            return
        }
        if line == "WINMAC_STAGE capture" {
            isPrebuild = true
            stageStart = Date()
            hasDeterminateProgress = false
            panel.title = "WinMac • Pipeline capture"
            panel.level = .floating
            stage.stringValue = totalSteps > 1 ? "Scanning game pipelines (1/\(totalSteps))" : "Scanning game pipelines"
            percent.stringValue = "0:00"
            counts.stringValue = "Starting background scan (window & audio hidden)…"
            detail.stringValue = "Indexing game pipelines silently in the background. Moves to compilation automatically once scanning settles."
            bar.isHidden = false
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            panel.orderFrontRegardless()
            return
        }
        if line == "WINMAC_STAGE prebuild" {
            isPrebuild = true
            stageStart = Date()
            hasDeterminateProgress = false
            panel.title = "WinMac • Metal pipelines"
            panel.level = .floating
            stage.stringValue = totalSteps > 1 ? "Building Metal pipelines (2/\(totalSteps))" : "Building Metal pipelines"
            percent.stringValue = "0:00"
            counts.stringValue = "Loading blueprints and shader cache…"
            detail.stringValue = "Compiling Metal shaders and pipeline archives ahead of play."
            bar.isHidden = false
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            panel.orderFrontRegardless()
            return
        }
        if line == "WINMAC_STAGE shaders" {
            stageStart = Date()
            hasDeterminateProgress = false
            panel.title = "WinMac • Shader pack"
            panel.level = .floating
            stage.stringValue = totalSteps > 1 ? "Preparing remaining shaders (3/\(totalSteps))" : "Processing shader pack"
            percent.stringValue = "0:00"
            counts.stringValue = "Scanning shader pack against local cache…"
            detail.stringValue = "Warming remaining shaders, Metal IR, and standalone compute pipelines."
            bar.isHidden = false
            bar.isIndeterminate = true
            bar.startAnimation(nil)
            panel.orderFrontRegardless()
            return
        }
        if line.hasPrefix("WINMAC_CAPTURE_SETTLE ") {
            let parts = line.split(separator: " ")
            if parts.count >= 3, let cur = Int(parts[1]), let total = Int(parts[2]), total > 0 {
                detail.stringValue = "Finalizing scan (\(cur)/\(total) s) — moving to Metal compilation next…"
                bar.stopAnimation(nil)
                bar.isIndeterminate = false
                bar.doubleValue = min(100.0, Double(cur) / Double(total) * 100.0)
            }
            return
        }
        if line.hasPrefix("WINMAC_END ") {
            finished = true
            panel.level = .normal
            let ok = line == "WINMAC_END 0"
            if ok {
                if willLaunch {
                    stage.stringValue = "Ready — launching game…"
                } else if totalSteps > 1 {
                    stage.stringValue = "Pipelines & shaders ready"
                } else {
                    stage.stringValue = isPrebuild ? "Metal pipelines ready" : "Shader pack processed"
                }
                let combined = [prebuildSummary, shaderSummary].compactMap { $0 }.joined(separator: " ")
                counts.stringValue = combined.isEmpty ? "Shaders, Metal IR, and Metal pipelines are ready." : combined
            } else {
                stage.stringValue = "Preparation failed"
                counts.stringValue = "See the launch log for details."
            }
            percent.stringValue = ""
            bar.isHidden = true
            detail.stringValue = ""
            if ok { DispatchQueue.main.asyncAfter(deadline: .now() + (willLaunch ? 1.0 : 1.5)) { NSApp.terminate(nil) } }
            return
        }

        let text = line as NSString
        let range = NSRange(location: 0, length: text.length)

        if let m = prebuildDonePattern.firstMatch(in: line, range: range),
           let built = Int(text.substring(with: m.range(at: 2))),
           let cached = Int(text.substring(with: m.range(at: 3))) {
            let dur = text.substring(with: m.range(at: 1))
            prebuildSummary = "\(built.formatted()) pipelines built in \(dur) (\(cached.formatted()) cached)."
            return
        }

        if line.contains("Shader pack scan skipped (previously processed).") {
            shaderSummary = "Shader pack already up to date."
            return
        }

        if let m = containersDonePattern.firstMatch(in: line, range: range),
           let cached = Int(text.substring(with: m.range(at: 3))),
           let translated = Int(text.substring(with: m.range(at: 4))) {
            let dur = text.substring(with: m.range(at: 2))
            shaderSummary = "Shader pack ready (\(translated.formatted()) translated, \(cached.formatted()) cached in \(dur)s)."
            return
        }

        if let m = prebuildPattern.firstMatch(in: line, range: range),
           let done = Int(text.substring(with: m.range(at: 1))),
           let total = Int(text.substring(with: m.range(at: 2))), total > 0,
           let built = Int(text.substring(with: m.range(at: 3))),
           let refused = Int(text.substring(with: m.range(at: 4))) {
            let rate = text.substring(with: m.range(at: 5))
            isPrebuild = true
            hasDeterminateProgress = true
            stage.stringValue = totalSteps > 1 ? "Building Metal pipelines (2/\(totalSteps))" : "Building Metal pipelines"
            let value = Double(done) / Double(total) * 100
            percent.stringValue = "\(Int(value))%"
            counts.stringValue = "\(done.formatted()) of \(total.formatted())   ·   \((total - done).formatted()) left   ·   \(rate)"
            detail.stringValue = "Built \(built.formatted()) Metal pipelines (\(refused.formatted()) skipped)."
            bar.stopAnimation(nil)
            bar.isIndeterminate = false
            bar.doubleValue = value
            bar.setAccessibilityLabel(stage.stringValue)
            return
        }

        if let m = capturePattern.firstMatch(in: line, range: range),
           let bp = Int(text.substring(with: m.range(at: 1))),
           let shaders = Int(text.substring(with: m.range(at: 2))) {
            stage.stringValue = totalSteps > 1 ? "Scanning game pipelines (1/\(totalSteps))" : "Scanning game pipelines"
            counts.stringValue = "\(bp.formatted()) pipelines   ·   \(shaders.formatted()) shaders indexed"
            detail.stringValue = "Running silently in the background. Moves to offline compilation once scanning settles."
            if !bar.isIndeterminate {
                bar.isIndeterminate = true
                bar.startAnimation(nil)
            }
            return
        }

        guard let m = containerPattern.firstMatch(in: line, range: range),
              let done = Int(text.substring(with: m.range(at: 1))),
              let total = Int(text.substring(with: m.range(at: 2))), total > 0 else { return }
        hasDeterminateProgress = true
        stage.stringValue = totalSteps > 1 ? "Preparing remaining shaders (3/\(totalSteps))" : "Processing shader pack"
        let value = Double(done) / Double(total) * 100
        percent.stringValue = "\(Int(value))%"
        counts.stringValue = "\(done.formatted()) of \(total.formatted())   ·   \((total - done).formatted()) left"
        if let mm = metalProgressPattern.firstMatch(in: line, range: range),
           let ir = Int(text.substring(with: mm.range(at: 1))),
           let comp = Int(text.substring(with: mm.range(at: 2))) {
            detail.stringValue = "Metal IR: \(ir.formatted())   ·   Compute pipelines: \(comp.formatted())"
        } else {
            detail.stringValue = "Building shaders, Metal IR, and standalone compute pipelines."
        }
        bar.stopAnimation(nil)
        bar.isIndeterminate = false
        bar.doubleValue = value
        bar.setAccessibilityLabel(stage.stringValue)
    }

    func poll() {
        guard !finished else { return }
        pending.append(file.readDataToEndOfFile())
        while let end = pending.firstIndex(of: 10) {
            update(String(decoding: pending[..<end], as: UTF8.self))
            pending.removeSubrange(...end)
        }
        if !finished && !hasDeterminateProgress {
            percent.stringValue = formatElapsed(max(0, Int(Date().timeIntervalSince(stageStart))))
        }
        if !finished && kill(parent, 0) != 0 && errno == ESRCH { NSApp.terminate(nil) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        poll()
        if finished {
            NSApp.terminate(nil)
            return
        }
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in self?.poll() }
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = .floating
        panel.center()
        panel.orderFrontRegardless()
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) { NSApp.terminate(nil) }
}

guard CommandLine.arguments.count == 3, let file = FileHandle(forReadingAtPath: CommandLine.arguments[1]),
      let parent = pid_t(CommandLine.arguments[2]), parent > 0 else { exit(2) }
let app = NSApplication.shared
app.setActivationPolicy(.regular)
let observer = Prewarm(file: file, parent: parent)
app.delegate = observer
app.run()
