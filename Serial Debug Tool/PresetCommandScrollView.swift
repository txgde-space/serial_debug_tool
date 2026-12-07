import SwiftUI
import AppKit
import QuartzCore

struct PresetCommandScrollView<Content: View>: View {
    let presets: [CommandPreset]
    let onMove: (UUID, UUID) -> Void
    @ViewBuilder let content: (CommandPreset, AnyGesture<DragGesture.Value>) -> Content

    @State private var frames: [UUID: CGRect] = [:]
    @GestureState private var drag: RowDrag?

    private struct RowDrag {
        let id: UUID
        let distance: CGFloat
    }

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(presets) { preset in
                        let active = drag?.id == preset.id
                        content(preset, gesture(for: preset.id))
                            .background(active ? Color(nsColor: .controlBackgroundColor) : .clear)
                            .shadow(radius: active ? 3 : 0)
                            .offset(y: offset(for: preset.id))
                            .zIndex(active ? 1 : 0)
                            // Measure the original slot, independent of the visual drag offset.
                            .background {
                                GeometryReader { row in
                                    Color.clear.preference(key: PresetRowFrames.self, value: [
                                        preset.id: row.frame(in: .named("presetRows"))
                                    ])
                                }
                            }
                    }
                }
                .coordinateSpace(name: "presetRows")
                .onPreferenceChange(PresetRowFrames.self) { frames = $0 }
                .environment(\.presetViewportHeight, viewport.size.height)
            }
        }
    }

    private func gesture(for id: UUID) -> AnyGesture<DragGesture.Value> {
        AnyGesture(DragGesture(minimumDistance: 2, coordinateSpace: .named("presetRows"))
            .updating($drag) { value, state, _ in
                state = RowDrag(id: id, distance: value.translation.height)
            }
            .onEnded { value in
                if let target = destination(for: RowDrag(id: id, distance: value.translation.height)) {
                    onMove(id, target)
                }
            })
    }

    private func destination(for drag: RowDrag) -> UUID? {
        if drag.distance > 0 {
            return presets.last { displacement(of: $0.id, by: drag) != 0 }?.id
        }
        return presets.first { displacement(of: $0.id, by: drag) != 0 }?.id
    }

    private func offset(for id: UUID) -> CGFloat {
        guard let drag else { return 0 }
        return id == drag.id ? drag.distance : displacement(of: id, by: drag)
    }

    private func displacement(of id: UUID, by drag: RowDrag) -> CGFloat {
        guard let source = frames[drag.id], let row = frames[id] else { return 0 }
        // Make room once the moving edge passes the next row's midpoint.
        if row.midY > source.midY && row.midY <= source.maxY + drag.distance {
            return -source.height
        }
        if row.midY < source.midY && row.midY >= source.minY + drag.distance {
            return source.height
        }
        return 0
    }
}

private struct PresetRowFrames: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

extension View {
    func presetScrollAnchor(active: Bool) -> some View {
        modifier(PresetScrollRow(active: active))
    }
}

private struct PresetScrollRow: ViewModifier {
    let active: Bool
    @Environment(\.presetViewportHeight) private var viewportHeight

    func body(content: Content) -> some View {
        content
            // Fill the viewport with the edited row instead of adding a blank screen below it.
            .frame(minHeight: active ? viewportHeight : nil, alignment: .top)
            .background(PresetScrollAnchor(active: active))
    }
}

private struct PresetViewportHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

private extension EnvironmentValues {
    var presetViewportHeight: CGFloat {
        get { self[PresetViewportHeightKey.self] }
        set { self[PresetViewportHeightKey.self] = newValue }
    }
}

/// Use the enclosing native clip view after layout, because SwiftUI's scroll proxy
/// can ignore an anchor request while an inline editor is expanding.
private struct PresetScrollAnchor: NSViewRepresentable {
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> PresetScrollMarker {
        PresetScrollMarker()
    }

    func updateNSView(_ view: PresetScrollMarker, context: Context) {
        let beginEditing = active && !view.active
        view.active = active
        if beginEditing { view.requestAlignment(animated: !reduceMotion) }
    }

    static func dismantleNSView(_ view: PresetScrollMarker, coordinator: ()) {
        view.active = false
    }
}

private final class PresetScrollMarker: NSView {
    var active = false {
        didSet {
            if !active {
                alignmentPending = false
                alignmentTask?.cancel()
                alignmentTask = nil
            }
        }
    }
    private var alignmentPending = false
    private var animateAlignment = false
    private var alignmentTask: Task<Void, Never>?

    func requestAlignment(animated: Bool) {
        alignmentPending = true
        animateAlignment = animated
        scheduleAlignment()
    }

    override func layout() {
        super.layout()
        alignToTopIfReady()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = frame.size != newSize
        super.setFrameSize(newSize)
        if changed && alignmentPending { scheduleAlignment() }
    }

    private func scheduleAlignment() {
        guard active, alignmentPending, alignmentTask == nil else { return }
        alignmentTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            alignmentTask = nil
            alignToTopIfReady()
        }
    }

    private func alignToTopIfReady() {
        guard active, alignmentPending,
              let scroll = enclosingScrollView,
              let document = scroll.documentView else { return }
        let clip = scroll.contentView
        let rect = convert(bounds, to: document)
        let top = document.isFlipped ? rect.minY : rect.maxY - clip.bounds.height
        let maximum = max(0, document.bounds.height - clip.bounds.height)
        // Keep the request pending until AppKit's actual scroll range has caught up.
        guard maximum + 0.5 >= max(0, top) else { return }
        alignmentPending = false
        alignmentTask?.cancel()
        alignmentTask = nil
        let origin = NSPoint(x: clip.bounds.minX, y: min(maximum, max(0, top)))
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animateAlignment ? 0.26 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            clip.animator().setBoundsOrigin(origin)
        } completionHandler: {
            scroll.reflectScrolledClipView(clip)
        }
    }
}
