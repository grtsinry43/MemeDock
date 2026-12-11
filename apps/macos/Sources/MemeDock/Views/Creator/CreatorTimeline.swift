import AppKit
import SwiftUI

/// Redesigned video & animated-sticker trimmer and scrubber:
/// - Dedicated top time ruler with a high-contrast draggable playhead & floating time pill
/// - Distinct warm-amber selection frame with wider tactile trim handles (`resizeLeftRight` cursor)
/// - Explicit range-slide top rail (`openHand`/`closedHand` cursor) that never fights scrubbing
struct CreatorTimeline: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var model: CreatorModel

    private enum ActiveDrag: Equatable {
        case scrub
        case start
        case end
        case slide
    }

    @State private var activeDrag: ActiveDrag?
    @State private var dragOrigin: Double?
    @State private var hoveringStart = false
    @State private var hoveringEnd = false
    @State private var hoveringSlide = false

    private let rulerHeight: CGFloat = 24
    private let trackHeight: CGFloat = 56
    private let handleWidth: CGFloat = 16
    private let trimAccent = Color(red: 0.96, green: 0.68, blue: 0.16)

    var body: some View {
        let palette = MemeDockPalette(scheme)
        VStack(spacing: 8) {
            transportBar(palette)
            timelineArea(palette)
            Text(L10n.text(.creatorTimelineHint))
                .font(MemeDockTypography.caption)
                .foregroundStyle(palette.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(model.busy)
    }

    private func transportBar(_ palette: MemeDockPalette) -> some View {
        HStack(spacing: 8) {
            Button { model.playback.toggle() } label: {
                Image(systemName: model.playback.playing ? "pause.fill" : "play.fill")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MemeDockButtonStyle(kind: .secondary))
            .disabled(!model.playback.available)
            .help(L10n.text(model.playback.playing ? .pauseAnimation : .playAnimation))
            .accessibilityLabel(L10n.text(model.playback.playing ? .pauseAnimation : .playAnimation))

            HStack(spacing: 4) {
                Text(formatTime(model.playback.position))
                    .font(MemeDockTypography.control)
                    .monospacedDigit()
                    .foregroundStyle(palette.text)
                Text("/")
                    .font(MemeDockTypography.caption)
                    .foregroundStyle(palette.secondary.opacity(0.6))
                Text(formatTime(model.duration))
                    .font(MemeDockTypography.caption)
                    .monospacedDigit()
                    .foregroundStyle(palette.secondary)
            }
            .frame(minWidth: 108, alignment: .leading)

            HStack(spacing: 4) {
                Button { model.setStartFromPlayhead() } label: {
                    Label(L10n.text(.creatorSetStart), systemImage: "arrow.right.to.line")
                        .font(MemeDockTypography.caption)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                }
                .buttonStyle(MemeDockButtonStyle(kind: .quiet))
                .help("\(L10n.text(.creatorSetStart)) ([)")

                Button { model.setEndFromPlayhead() } label: {
                    Label(L10n.text(.creatorSetEnd), systemImage: "arrow.left.to.line")
                        .font(MemeDockTypography.caption)
                        .padding(.horizontal, 6)
                        .frame(height: 24)
                }
                .buttonStyle(MemeDockButtonStyle(kind: .quiet))
                .help("\(L10n.text(.creatorSetEnd)) (])")
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                Text("\(formatTime(model.start)) – \(formatTime(model.end))")
                    .font(MemeDockTypography.caption)
                    .monospacedDigit()
                    .foregroundStyle(palette.secondary)
                Text("·")
                    .font(MemeDockTypography.caption)
                    .foregroundStyle(palette.secondary.opacity(0.6))
                Text(outputSummary)
                    .font(MemeDockTypography.caption)
                    .fontWeight(.medium)
                    .monospacedDigit()
                    .foregroundStyle(palette.text)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(palette.input, in: RoundedRectangle(cornerRadius: MemeDockGeometry.badge + 2))
        }
    }

    private var outputSummary: String {
        let out = model.outputDuration
        if abs(model.speed - 1.0) > 0.01 {
            return String(format: "%.2fs (%@×) / 30s", out, formatSpeed(model.speed))
        }
        return String(format: "%.2fs / 30s", out)
    }

    private func timelineArea(_ palette: MemeDockPalette) -> some View {
        GeometryReader { geometry in
            let width = max(1, geometry.size.width)
            let duration = max(0.001, model.duration)
            let left = CGFloat(model.start / duration) * width
            let right = CGFloat(model.end / duration) * width
            let selectionWidth = max(handleWidth * 2, right - left)
            let playheadX = min(width - 1, max(1, CGFloat(model.playback.position / duration) * width))
            let leftHandleX = min(max(0, left), max(0, width - handleWidth * 2))
            let rightHandleX = max(leftHandleX + handleWidth, min(width - handleWidth, right - handleWidth))

            VStack(spacing: 0) {
                // Dedicated scrub ruler above the filmstrip
                scrubRuler(palette, width: width, duration: duration, playheadX: playheadX)

                // Filmstrip + trim handles
                ZStack(alignment: .leading) {
                    // Filmstrip thumbnails + direct scrub inside track
                    ZStack(alignment: .leading) {
                        HStack(spacing: 0) {
                            if model.thumbnails.isEmpty {
                                Rectangle().fill(palette.input)
                            } else {
                                ForEach(model.thumbnails) { thumbnail in
                                    Image(nsImage: thumbnail.image)
                                        .resizable()
                                        .scaledToFill()
                                        .frame(width: width / CGFloat(model.thumbnails.count), height: trackHeight)
                                        .clipped()
                                }
                            }
                        }
                        .frame(width: width, height: trackHeight)
                        .background(palette.input)

                        // Dimmed exterior outside selected range
                        Rectangle()
                            .fill(.black.opacity(0.62))
                            .frame(width: max(0, left), height: trackHeight)
                            .allowsHitTesting(false)
                        Rectangle()
                            .fill(.black.opacity(0.62))
                            .frame(width: max(0, width - right), height: trackHeight)
                            .offset(x: right)
                            .allowsHitTesting(false)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: MemeDockGeometry.control))
                    .contentShape(Rectangle())
                    .gesture(scrubGesture(width: width, duration: duration))
                    .accessibilityLabel(L10n.text(.creatorPlayhead))

                    // Warm-amber selection frame
                    RoundedRectangle(cornerRadius: MemeDockGeometry.control)
                        .strokeBorder(trimAccent, lineWidth: 2.5)
                        .frame(width: max(1, right - left), height: trackHeight)
                        .offset(x: left)
                        .allowsHitTesting(false)

                    // Top rail to slide the whole [start, end] clip window
                    if selectionWidth > handleWidth * 2 + 28 {
                        let railWidth = max(1, right - left - handleWidth * 2)
                        ZStack {
                            Capsule()
                                .fill(trimAccent.opacity(hoveringSlide || activeDrag == .slide ? 1.0 : 0.85))
                                .frame(width: min(44, railWidth * 0.5), height: 4)
                                .shadow(color: .black.opacity(0.35), radius: 1)
                        }
                        .frame(width: railWidth, height: 14)
                        .contentShape(Rectangle())
                        .offset(x: left + handleWidth, y: -(trackHeight / 2 - 7))
                        .help(L10n.text(.creatorSlideRangeHint))
                        .onHover { hovering in
                            hoveringSlide = hovering
                            updateCursor(hovering ? .openHand : nil)
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1)
                                .onChanged { value in
                                    if activeDrag != .slide {
                                        activeDrag = .slide
                                        dragOrigin = model.start
                                        model.playback.pause()
                                        NSCursor.closedHand.set()
                                    }
                                    guard let origin = dragOrigin else { return }
                                    let delta = Double(value.translation.width / width) * duration
                                    model.moveRange(to: origin + delta)
                                }
                                .onEnded { _ in
                                    activeDrag = nil
                                    dragOrigin = nil
                                    updateCursor(hoveringSlide ? .openHand : nil)
                                }
                        )
                    }

                    // Playhead vertical line through filmstrip (high contrast, separate from amber trim)
                    Rectangle()
                        .fill(.white)
                        .frame(width: 2, height: trackHeight + 4)
                        .shadow(color: .black.opacity(0.7), radius: 2)
                        .offset(x: playheadX - 1)
                        .allowsHitTesting(false)

                    // Left & right trim handles
                    trimHandle(isStart: true, width: width, duration: duration, hovering: $hoveringStart)
                        .offset(x: leftHandleX)
                    trimHandle(isStart: false, width: width, duration: duration, hovering: $hoveringEnd)
                        .offset(x: rightHandleX)
                }
                .frame(height: trackHeight)
            }
            .overlay(alignment: .topLeading) {
                if let badge = activeFloatingBadge(
                    width: width,
                    playheadX: playheadX,
                    leftHandleX: leftHandleX,
                    rightHandleX: rightHandleX
                ) {
                    Text(badge.text)
                        .font(MemeDockTypography.caption)
                        .fontWeight(.semibold)
                        .monospacedDigit()
                        .foregroundStyle(palette.raised)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.text, in: Capsule())
                        .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                        .offset(x: min(max(0, badge.x - 28), max(0, width - 56)), y: -22)
                        .allowsHitTesting(false)
                }
            }
        }
        .frame(height: rulerHeight + trackHeight)
    }

    private func scrubRuler(_ palette: MemeDockPalette, width: CGFloat, duration: Double, playheadX: CGFloat) -> some View {
        let ticks = tickPositions(duration: duration, width: width)
        return ZStack(alignment: .bottomLeading) {
            // Subtle ruler baseline
            Rectangle()
                .fill(palette.separator.opacity(0.6))
                .frame(width: width, height: 1)

            // Time ticks + labels
            ForEach(ticks, id: \.self) { sec in
                let x = CGFloat(sec / duration) * width
                VStack(spacing: 2) {
                    Text(formatShortTick(sec))
                        .font(.system(size: 9.5, weight: .regular, design: .monospaced))
                        .foregroundStyle(palette.secondary)
                    Rectangle()
                        .fill(palette.secondary.opacity(0.45))
                        .frame(width: 1, height: 5)
                }
                .position(x: min(max(14, x), max(14, width - 14)), y: rulerHeight / 2)
            }

            // Draggable playhead knob on the ruler
            RoundedRectangle(cornerRadius: 4)
                .fill(palette.text)
                .frame(width: 12, height: 14)
                .overlay {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(palette.raised, lineWidth: 1.5)
                }
                .shadow(color: .black.opacity(0.3), radius: 2, y: 1)
                .offset(x: min(max(0, playheadX - 6), max(0, width - 12)), y: -2)
        }
        .frame(width: width, height: rulerHeight)
        .contentShape(Rectangle())
        .gesture(scrubGesture(width: width, duration: duration))
    }

    private func scrubGesture(width: CGFloat, duration: Double) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if activeDrag != .scrub {
                    activeDrag = .scrub
                    model.playback.pause()
                }
                let fraction = min(1, max(0, value.location.x / width))
                model.playback.seek(Double(fraction) * duration)
            }
            .onEnded { _ in
                activeDrag = nil
            }
    }

    private func trimHandle(
        isStart: Bool,
        width: CGFloat,
        duration: Double,
        hovering: Binding<Bool>
    ) -> some View {
        let isDragging = (isStart && activeDrag == .start) || (!isStart && activeDrag == .end)
        return UnevenRoundedRectangle(
            topLeadingRadius: isStart ? MemeDockGeometry.control : 2,
            bottomLeadingRadius: isStart ? MemeDockGeometry.control : 2,
            bottomTrailingRadius: isStart ? 2 : MemeDockGeometry.control,
            topTrailingRadius: isStart ? 2 : MemeDockGeometry.control
        )
        .fill(trimAccent.opacity(isDragging || hovering.wrappedValue ? 1.0 : 0.92))
        .frame(width: handleWidth, height: trackHeight)
        .overlay {
            Image(systemName: isStart ? "chevron.compact.left" : "chevron.compact.right")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.black.opacity(0.75))
        }
        .shadow(color: .black.opacity(0.3), radius: 2, x: isStart ? 1 : -1)
        .contentShape(Rectangle().inset(by: -6))
        .onHover { isOver in
            hovering.wrappedValue = isOver
            updateCursor(isOver ? .resizeLeftRight : nil)
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let target: ActiveDrag = isStart ? .start : .end
                    if activeDrag != target {
                        activeDrag = target
                        dragOrigin = isStart ? model.start : model.end
                        model.playback.pause()
                    }
                    guard let origin = dragOrigin else { return }
                    let seconds = origin + Double(value.translation.width / width) * duration
                    if isStart { model.setStart(seconds) } else { model.setEnd(seconds) }
                }
                .onEnded { _ in
                    activeDrag = nil
                    dragOrigin = nil
                    updateCursor(hovering.wrappedValue ? .resizeLeftRight : nil)
                }
        )
        .accessibilityLabel(L10n.text(isStart ? .creatorStart : .creatorEnd))
        .accessibilityAdjustableAction { direction in
            let delta = direction == .increment ? 0.1 : -0.1
            if isStart { model.setStart(model.start + delta) } else { model.setEnd(model.end + delta) }
        }
    }

    private func activeFloatingBadge(
        width: CGFloat,
        playheadX: CGFloat,
        leftHandleX: CGFloat,
        rightHandleX: CGFloat
    ) -> (text: String, x: CGFloat)? {
        switch activeDrag {
        case .scrub:
            return (formatTime(model.playback.position), playheadX)
        case .start:
            return (formatTime(model.start), leftHandleX + handleWidth / 2)
        case .end:
            return (formatTime(model.end), rightHandleX + handleWidth / 2)
        case .slide:
            return ("\(formatTime(model.start)) – \(formatTime(model.end))", (leftHandleX + rightHandleX) / 2)
        case nil:
            return nil
        }
    }

    private func tickPositions(duration: Double, width: CGFloat) -> [Double] {
        let maxTicks = max(2, Int(width / 72))
        let rawStep = duration / Double(maxTicks)
        let niceSteps = [0.25, 0.5, 1.0, 2.0, 5.0, 10.0, 15.0, 30.0, 60.0]
        let step = niceSteps.first(where: { $0 >= rawStep }) ?? ceil(rawStep)
        var result: [Double] = [0]
        var t = step
        while t < duration - step * 0.25 {
            result.append(t)
            t += step
        }
        result.append(duration)
        return result
    }

    private func updateCursor(_ cursor: NSCursor?) {
        if let cursor {
            cursor.set()
        } else {
            NSCursor.arrow.set()
        }
    }

    private func formatTime(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        let mins = Int(clamped) / 60
        let secs = clamped - Double(mins * 60)
        if mins > 0 {
            return String(format: "%d:%05.2f", mins, secs)
        }
        return String(format: "%.2fs", clamped)
    }

    private func formatShortTick(_ seconds: Double) -> String {
        let clamped = max(0, seconds)
        if clamped >= 60 {
            return String(format: "%d:%02d", Int(clamped) / 60, Int(clamped) % 60)
        }
        if abs(clamped - clamped.rounded()) < 0.05 {
            return String(format: "%.0fs", clamped.rounded())
        }
        return String(format: "%.1fs", clamped)
    }

    private func formatSpeed(_ value: Double) -> String {
        abs(value - value.rounded()) < 0.01 ? String(format: "%.0f", value) : String(format: "%.1f", value)
    }
}
