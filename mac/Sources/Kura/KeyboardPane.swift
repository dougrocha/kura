import AppKit
import Carbon.HIToolbox
import SwiftUI

struct KeyboardPane: View {
    @Environment(Keybindings.self) private var keys
    @Environment(HotKeyStatus.self) private var status
    @State private var recording: KeyCommand?
    @State private var conflict: (command: KeyCommand, combo: KeyCombo, other: KeyCommand)?
    @State private var reserved: KeyCombo?

    init(recording: KeyCommand? = nil) {
        _recording = State(initialValue: recording)
    }


    var body: some View {
        Form {
            Section {
                row(.quickPick)
            } header: {
                SectionTitle("Global")
            } footer: {
                // A taken shortcut says so in place of the footer, so nothing moves.
                if let taken = keys.quickPickEnabled ? status.taken : nil {
                    Text("\(taken.label) is in use by another app. Pick another.").foregroundStyle(.orange)
                } else {
                    Text("Works from any app, even when Kura isn't in front.")
                }
            }

            Section {
                ForEach(KeyCommand.allCases.filter { !$0.isGlobal }) { row($0) }
            } header: {
                SectionTitle("App")
            } footer: {
                Text("Click a shortcut, then press keys. Right-click to reset.")
            }
        }
        .formStyle(.grouped)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu("More", systemImage: "ellipsis") {
                    Button("Restore Defaults") {
                        keys.resetAll()
                        keys.quickPickEnabled = true
                    }
                    .disabled(KeyCommand.allCases.allSatisfy(keys.isDefault) && keys.quickPickEnabled)
                }
                .menuIndicator(.hidden)
                .help("More")
            }
        }
        .alert(
            "Shortcut in Use",
            isPresented: Binding(get: { conflict != nil }, set: { if !$0 { conflict = nil } }),
            presenting: conflict
        ) { conflict in
            Button("Replace") {
                keys.set(conflict.other, to: nil)
                keys.set(conflict.command, to: conflict.combo)
            }
            Button("Cancel", role: .cancel) {}
        } message: { conflict in
            Text("\(conflict.combo.label) is already used by \(conflict.other.title). Replace it?")
        }
        .alert(
            "Shortcut Reserved",
            isPresented: Binding(get: { reserved != nil }, set: { if !$0 { reserved = nil } }),
            presenting: reserved
        ) { _ in
            Button("OK") {}
        } message: { combo in
            Text("\(combo.label) belongs to macOS.")
        }
    }

    private func row(_ command: KeyCommand) -> some View {
        LabeledContent(command.title) { recorder(command) }
    }

    /// Quick Pick is on while it has a shortcut: clearing it turns Quick Pick off.
    private func shown(_ command: KeyCommand) -> KeyCombo? {
        command.isGlobal && !keys.quickPickEnabled ? nil : keys.combo(for: command)
    }

    private func recorder(_ command: KeyCommand) -> some View {
        ShortcutRecorder(
            title: command.title,
            combo: shown(command),
            canReset: !keys.isDefault(command) || shown(command) == nil,
            isRecording: Binding(
                get: { recording == command },
                set: { recording = $0 ? command : nil }),
            onRecord: { assign($0, to: command) },
            onReset: { useDefault(command) })
        .contextMenu {
            Button("Use Default (\(command.defaultCombo.label))") { useDefault(command) }
                .disabled(keys.isDefault(command) && shown(command) != nil)
            Button("Clear") { assign(nil, to: command) }
                .disabled(shown(command) == nil)
        }
    }

    private func useDefault(_ command: KeyCommand) {
        keys.reset(command)
        if command.isGlobal { keys.quickPickEnabled = true }
    }

    private func assign(_ combo: KeyCombo?, to command: KeyCommand) {
        guard let combo else {
            if command.isGlobal { keys.quickPickEnabled = false } else { keys.set(command, to: nil) }
            return
        }
        if combo.isReserved { return reserved = combo }
        if let other = keys.conflict(for: combo, excluding: command) {
            conflict = (command, combo, other)
        } else {
            keys.set(command, to: combo)
            if command.isGlobal { keys.quickPickEnabled = true }
        }
    }
}

private struct ShortcutRecorder: View {
    let title: String
    let combo: KeyCombo?
    let canReset: Bool
    @Binding var isRecording: Bool
    let onRecord: (KeyCombo?) -> Void
    let onReset: () -> Void
    @State private var monitors: [Any] = []
    @State private var held: [String] = []
    @State private var hovering = false

    /// Every shortcut sits in a field of the same width, so all rows end on one edge.
    private static let width: CGFloat = 160
    private static let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)

    var body: some View {
        Button {
            isRecording.toggle()
        } label: {
            content
                .frame(width: Self.width, height: 26)
                .background(Self.shape.fill(fill))
                .overlay {
                    if isRecording {
                        Self.shape.strokeBorder(Color.accentColor.opacity(0.7), lineWidth: 1.5)
                    } else if combo == nil {
                        // An empty field is drawn as a dashed outline, so it never reads as a set shortcut.
                        Self.shape.strokeBorder(.tertiary, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    }
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("Click to record a different shortcut.")
        .overlay(alignment: .leading) {
            // Reset shows only on hover, outside the field, so it holds no space.
            if hovering, canReset, !isRecording {
                Button("Use Default", systemImage: "arrow.counterclockwise", action: onReset)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .offset(x: -22)
            }
        }
        .accessibilityLabel("Shortcut for \(title)")
        .accessibilityValue(combo?.label ?? "None")
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.15), value: isRecording)
        .onChange(of: isRecording) { isRecording ? start() : stop() }
        .onDisappear { isRecording = false; stop() }
    }

    @ViewBuilder private var content: some View {
        if isRecording {
            Text(held.isEmpty ? "Press keys…" : held.joined()).foregroundStyle(Color.accentColor)
        } else if let combo {
            Text(combo.label).fontWeight(.medium).foregroundStyle(.primary)
        } else {
            Text("Record Shortcut").foregroundStyle(.tertiary)
        }
    }

    private var fill: Color {
        if isRecording { return Color.accentColor.opacity(0.12) }
        if combo == nil { return hovering ? Color.primary.opacity(0.04) : .clear }
        return Color.primary.opacity(hovering ? 0.12 : 0.08)
    }

    private func start() {
        stop()
        held = []
        monitors = [
            NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) { event in
                held = KeyCombo.modifierGlyphs(event.modifierFlags.intersection(KeyCombo.relevant))
                return event
            },
            NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                let flags = event.modifierFlags.intersection(KeyCombo.relevant)
                switch Int(event.keyCode) {
                case kVK_Escape where flags.isEmpty:
                    isRecording = false
                case kVK_Delete where flags.isEmpty, kVK_ForwardDelete where flags.isEmpty:
                    onRecord(nil)
                    isRecording = false
                default:
                    guard !flags.isDisjoint(with: [.command, .control, .option]), let combo = KeyCombo(event: event)
                    else { NSSound.beep(); return nil }
                    onRecord(combo)
                    isRecording = false
                }
                return nil
            },
        ].compactMap { $0 }
    }

    private func stop() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        held = []
    }
}
