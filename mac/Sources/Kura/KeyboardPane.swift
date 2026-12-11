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
        @Bindable var keys = keys
        Form {
            Section {
                LabeledContent {
                    HStack(spacing: 8) {
                        recorder(.quickPick)
                            .opacity(keys.quickPickEnabled ? 1 : 0.4)
                            .disabled(!keys.quickPickEnabled)
                        Toggle("Quick Pick", isOn: $keys.quickPickEnabled).toggleStyle(.switch).labelsHidden()
                    }
                } label: {
                    Label {
                        Text("Quick Pick")
                        Text("Search your images from any app")
                    } icon: {
                        SettingsIcon(symbol: KeyCommand.quickPick.symbol, color: .blue)
                    }
                }
            } header: {
                SectionTitle("Everywhere")
            } footer: {
                let taken = keys.quickPickEnabled ? status.taken : nil
                Text("\(taken?.label ?? "") is in use. Pick another.")
                    .foregroundStyle(.orange)
                    .opacity(taken == nil ? 0 : 1)
            }

            Section {
                ForEach(KeyCommand.allCases.filter { !$0.isGlobal }) { command in
                    LabeledContent {
                        recorder(command)
                    } label: {
                        Label {
                            Text(command.title)
                        } icon: {
                            SettingsIcon(symbol: command.symbol, color: .gray)
                        }
                    }
                }
            } header: {
                SectionTitle("In Kura")
            } footer: {
                HStack {
                    Text("Click a shortcut, then press keys. Right-click to reset.")
                    Spacer()
                    Button("Restore Defaults") { keys.resetAll() }
                        .disabled(KeyCommand.allCases.allSatisfy(keys.isDefault))
                }
            }
        }
        .formStyle(.grouped)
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

    private func recorder(_ command: KeyCommand) -> some View {
        ShortcutRecorder(
            title: command.title,
            combo: keys.combo(for: command),
            isRecording: Binding(
                get: { recording == command },
                set: { recording = $0 ? command : nil })
        ) { combo in
            assign(combo, to: command)
        }
        .contextMenu {
            Button("Use Default (\(command.defaultCombo.label))") { keys.reset(command) }
                .disabled(keys.isDefault(command))
            Button("Clear") { keys.set(command, to: nil) }
                .disabled(keys.combo(for: command) == nil)
        }
    }

    private func assign(_ combo: KeyCombo?, to command: KeyCommand) {
        guard let combo else { return keys.set(command, to: nil) }
        if combo.isReserved { return reserved = combo }
        if let other = keys.conflict(for: combo, excluding: command) {
            conflict = (command, combo, other)
        } else {
            keys.set(command, to: combo)
        }
    }
}

private struct ShortcutRecorder: View {
    let title: String
    let combo: KeyCombo?
    @Binding var isRecording: Bool
    let onRecord: (KeyCombo?) -> Void
    @State private var monitors: [Any] = []
    @State private var held: [String] = []
    @State private var hovering = false

    var body: some View {
        Button {
            isRecording.toggle()
        } label: {
            content
                .padding(.horizontal, 8)
                .frame(minWidth: 88, minHeight: 26, maxHeight: 26)
                .background(background)
                .overlay { outline }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Shortcut for \(title)")
        .accessibilityValue(combo?.label ?? "None")
        .onHover { hovering = $0 }
        .animation(.snappy(duration: 0.15), value: isRecording)
        .onChange(of: isRecording) { isRecording ? start() : stop() }
        .onDisappear { isRecording = false; stop() }
    }

    @ViewBuilder private var content: some View {
        if isRecording {
            if held.isEmpty {
                Text("Press keys…").font(.callout).foregroundStyle(Color.accentColor)
            } else {
                Keycap(held)
            }
        } else if let combo {
            Keycap(combo.glyphs)
        } else {
            Text("Record").font(.callout).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var background: some View {
        if isRecording {
            Capsule().fill(Color.accentColor.opacity(0.15))
        } else {
            RoundedRectangle(cornerRadius: 7).fill(hovering ? Color.primary.opacity(0.08) : .clear)
        }
    }

    @ViewBuilder private var outline: some View {
        if isRecording {
            Capsule().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1)
        } else if combo == nil {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(.secondary.opacity(0.5), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        }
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
