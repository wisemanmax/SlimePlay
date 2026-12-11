import simd
import SwiftUI
import UIKit

/// The on-screen controller: both sticks, the d-pad, the face buttons, both shoulders and triggers, the stick
/// clicks and the centre buttons, each drawn where `TouchLayout` puts it. The app draws it itself (rather than
/// using Apple's GCVirtualController) so every control exists and the user can arrange them.
///
/// Playing: any number of fingers, each on its own control; a finger can roll from one face button or shoulder
/// to the next without lifting. Touches that land on no control fall through to what's underneath.
/// Arranging (`editing`): a finger drags a control to a new place instead of pressing it.
final class TouchPadView: UIView {
	var layout = TouchLayout() {
		didSet { if layout != oldValue { setNeedsLayout() } }
	}
	var controls: [TouchControl] = [] {
		didSet { if controls != oldValue { rebuild() } }
	}
	var names = TouchControl.Names.playStation {
		didSet { if names != oldValue { pieces.values.forEach { $0.names = names } } }
	}
	/// Called on the main thread whenever what's pressed changes.
	var onState: ((GamepadState) -> Void)?

	var editing = false {
		didSet {
			guard editing != oldValue else { return }
			releaseAll()
			setNeedsLayout()
		}
	}
	var selected: TouchControl? {
		didSet { if selected != oldValue { pieces.forEach { $1.isSelected = $0 == selected } } }
	}
	/// Arranging: a control was dragged; the layout with its new place.
	var onMove: ((TouchLayout) -> Void)?
	var onMoveEnded: (() -> Void)?
	var onSelect: ((TouchControl?) -> Void)?

	private enum Tracking {
		case stick(TouchControl)
		case dpad
		/// nil: the finger slid off its button and isn't on another one.
		case button(TouchControl?)
	}

	private var pieces: [TouchControl: TouchPieceView] = [:]
	private var tracking: [UITouch: Tracking] = [:]
	private var state = GamepadState()
	private var drag: (touch: UITouch, control: TouchControl, offset: CGPoint)?

	/// A finger can roll between these without lifting. The rest need a touch of their own, so a thumb sliding
	/// off a stick or a face button never presses Home or Menu.
	private static let rolling: Set<TouchControl> = [
		.south, .east, .west, .north, .leftShoulder, .rightShoulder, .leftTrigger, .rightTrigger,
	]

	override init(frame: CGRect) {
		super.init(frame: frame)
		backgroundColor = .clear
		isOpaque = false
		isMultipleTouchEnabled = true
		isExclusiveTouch = false
		isAccessibilityElement = true
		accessibilityLabel = "On-screen controller"
		accessibilityTraits = .allowsDirectInteraction
	}

	required init?(coder: NSCoder) { fatalError() }

	private func rebuild() {
		releaseAll()
		pieces.values.forEach { $0.removeFromSuperview() }
		pieces = [:]
		// Later controls sit on top: the small buttons over the sticks, should the user overlap them
		for control in controls {
			let piece = TouchPieceView(control: control, names: names)
			piece.isSelected = control == selected
			addSubview(piece)
			pieces[control] = piece
		}
		setNeedsLayout()
	}

	override func safeAreaInsetsDidChange() {
		super.safeAreaInsetsDidChange()
		setNeedsLayout()
	}

	override func layoutSubviews() {
		super.layoutSubviews()
		guard bounds.width > 0, bounds.height > 0 else { return }
		let safe = safeAreaInsets
		let insets = TouchLayout.Insets(top: safe.top, left: safe.left, bottom: safe.bottom, right: safe.right)
		for control in controls {
			guard let piece = pieces[control] else { continue }
			let placed = layout.frame(control, in: bounds.size, insets: insets)
			if piece.frame != placed.rect { piece.frame = placed.rect }
			piece.isHidden = placed.hidden && !editing
			piece.isGhost = placed.hidden
			// Arranging: solid enough to see what's being moved, whatever the opacity
			piece.alpha = editing ? max(layout.opacity, 0.55) : layout.opacity
		}
	}

	// MARK: - Finding controls

	private func contains(_ piece: TouchPieceView, _ point: CGPoint, slack: CGFloat) -> Bool {
		if piece.control.isRound {
			let centre = piece.center
			return hypot(point.x - centre.x, point.y - centre.y) <= piece.bounds.width / 2 + slack
		}
		return piece.frame.insetBy(dx: -slack, dy: -slack).contains(point)
	}

	private func control(at point: CGPoint, slack: CGFloat, where allowed: (TouchControl) -> Bool = { _ in true }) -> TouchControl? {
		for control in controls.reversed() {
			guard let piece = pieces[control], !piece.isHidden, allowed(control) else { continue }
			if contains(piece, point, slack: slack) { return control }
		}
		return nil
	}

	/// Playing, only the controls take touches; everything between them belongs to what's underneath.
	override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
		editing || control(at: point, slack: 6) != nil
	}

	// MARK: - Touches

	override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
		if editing { return beginDrag(touches) }
		for touch in touches {
			let point = touch.location(in: self)
			guard let control = control(at: point, slack: 6) else {
				tracking[touch] = .button(nil)
				continue
			}
			switch control.kind {
			case .stick:
				// One finger per stick
				let taken = tracking.values.contains { if case .stick(control) = $0 { true } else { false } }
				tracking[touch] = taken ? .button(nil) : .stick(control)
			case .dpad:
				tracking[touch] = .dpad
			case .button:
				tracking[touch] = .button(control)
			}
		}
		update()
	}

	override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
		if editing { return moveDrag(touches) }
		for touch in touches {
			guard case .button(let current) = tracking[touch] else { continue }
			let point = touch.location(in: self)
			// Still on (or close around) its button: nothing changes
			if let current, let piece = pieces[current], contains(piece, point, slack: piece.bounds.height * 0.3) { continue }
			guard current.map(Self.rolling.contains) ?? true else {
				tracking[touch] = .button(nil)
				continue
			}
			tracking[touch] = .button(control(at: point, slack: 4, where: Self.rolling.contains))
		}
		update()
	}

	override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
		if editing { return endDrag(touches) }
		touches.forEach { tracking[$0] = nil }
		update()
	}

	override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
		touchesEnded(touches, with: event)
	}

	/// Lets go of everything (the controller is going away, or switching to arranging).
	func releaseAll() {
		tracking = [:]
		drag = nil
		update()
	}

	/// Works out the pad's state from where the fingers are, shows it, and reports it if it changed.
	private func update() {
		var new = GamepadState()
		var pressed: Set<TouchControl> = []
		var directions: GamepadButtons = []
		for (touch, tracked) in tracking {
			let point = touch.location(in: self)
			switch tracked {
			case .stick(let control):
				guard let piece = pieces[control] else { continue }
				let value = Self.stickValue(point, in: piece)
				if control == .leftStick { new.leftStick = value } else { new.rightStick = value }
				pressed.insert(control)
			case .dpad:
				guard let piece = pieces[.dpad] else { continue }
				directions.formUnion(Self.dpadDirections(point, in: piece))
			case .button(let control):
				guard let control else { continue }
				pressed.insert(control)
				switch control {
				case .leftTrigger: new.leftTrigger = 1
				case .rightTrigger: new.rightTrigger = 1
				default: if let button = control.button { new.buttons.insert(button) }
				}
			}
		}
		new.buttons.formUnion(directions)
		for (control, piece) in pieces {
			piece.isPressed = pressed.contains(control)
			switch control {
			case .leftStick: piece.stick = new.leftStick
			case .rightStick: piece.stick = new.rightStick
			case .dpad: piece.directions = directions
			default: break
			}
		}
		guard new != state else { return }
		state = new
		onState?(new)
	}

	/// The stick's value for a finger at `point`: nothing right at the centre (so resting a thumb doesn't
	/// drift), full deflection at three quarters of the way to the rim, and it stays full beyond.
	private static func stickValue(_ point: CGPoint, in piece: TouchPieceView) -> SIMD2<Float> {
		let travel = Float(piece.bounds.width / 2) * 0.75
		guard travel > 0 else { return SIMD2(0, 0) }
		let offset = SIMD2(Float(point.x - piece.center.x), Float(piece.center.y - point.y)) / travel
		let length = simd_length(offset)
		let deadzone: Float = 0.1
		guard length > deadzone else { return SIMD2(0, 0) }
		return offset / length * min((length - deadzone) / (1 - deadzone), 1)
	}

	/// Eight directions: the diagonals press two at once.
	private static func dpadDirections(_ point: CGPoint, in piece: TouchPieceView) -> GamepadButtons {
		let dx = point.x - piece.center.x, dy = piece.center.y - point.y
		guard hypot(dx, dy) > piece.bounds.width * 0.09 else { return [] }
		let angle = atan2(dy, dx) * 180 / .pi // 0 right, 90 up
		var out: GamepadButtons = []
		if abs(angle) < 67.5 { out.insert(.dpadRight) }
		if abs(angle) > 112.5 { out.insert(.dpadLeft) }
		if angle > 22.5, angle < 157.5 { out.insert(.dpadUp) }
		if angle < -22.5, angle > -157.5 { out.insert(.dpadDown) }
		return out
	}

	// MARK: - Arranging

	private func beginDrag(_ touches: Set<UITouch>) {
		guard drag == nil, let touch = touches.first else { return }
		let point = touch.location(in: self)
		guard let control = control(at: point, slack: 10), let piece = pieces[control] else {
			selected = nil
			onSelect?(nil)
			return
		}
		selected = control
		onSelect?(control)
		drag = (touch, control, CGPoint(x: point.x - piece.center.x, y: point.y - piece.center.y))
	}

	private func moveDrag(_ touches: Set<UITouch>) {
		guard let drag, touches.contains(drag.touch), let piece = pieces[drag.control],
		      bounds.width > 0, bounds.height > 0 else { return }
		let point = drag.touch.location(in: self)
		let half = CGSize(width: piece.bounds.width / 2, height: piece.bounds.height / 2)
		let x = min(max(point.x - drag.offset.x, half.width), max(bounds.width - half.width, half.width))
		let y = min(max(point.y - drag.offset.y, half.height), max(bounds.height - half.height, half.height))
		let portrait = bounds.height > bounds.width
		var placement = layout.placement(drag.control, portrait: portrait) ?? TouchLayout.Placement()
		placement.x = x / bounds.width
		placement.y = y / bounds.height
		layout.set(placement, for: drag.control, portrait: portrait)
		onMove?(layout)
	}

	private func endDrag(_ touches: Set<UITouch>) {
		guard let drag, touches.contains(drag.touch) else { return }
		self.drag = nil
		onMoveEnded?()
	}
}

/// One control of the on-screen controller, drawn in white outlines over a dark fill so it reads on any picture.
final class TouchPieceView: UIView {
	let control: TouchControl
	var names: TouchControl.Names { didSet { if names != oldValue { setNeedsDisplay() } } }
	var isPressed = false { didSet { if isPressed != oldValue { setNeedsDisplay() } } }
	/// Sticks: where the knob is, -1…1, y up.
	var stick = SIMD2<Float>(0, 0) { didSet { if stick != oldValue { setNeedsDisplay() } } }
	/// D-pad: the arms being pressed.
	var directions: GamepadButtons = [] { didSet { if directions != oldValue { setNeedsDisplay() } } }
	/// Arranging: this control is hidden while playing.
	var isGhost = false { didSet { if isGhost != oldValue { setNeedsDisplay() } } }
	var isSelected = false { didSet { if isSelected != oldValue { setNeedsDisplay() } } }

	private static let outline = UIColor.white.withAlphaComponent(0.9)
	private static let fill = UIColor.black.withAlphaComponent(0.38)
	private static let lit = UIColor.white.withAlphaComponent(0.6)
	private static let selection = UIColor.systemYellow

	init(control: TouchControl, names: TouchControl.Names) {
		self.control = control
		self.names = names
		super.init(frame: .zero)
		backgroundColor = .clear
		isOpaque = false
		isUserInteractionEnabled = false
		contentMode = .redraw
	}

	required init?(coder: NSCoder) { fatalError() }

	override func draw(_ rect: CGRect) {
		guard let context = UIGraphicsGetCurrentContext(), bounds.width > 4, bounds.height > 4 else { return }
		let line = max(1.5, min(bounds.width, bounds.height) / 30)
		let area = bounds.insetBy(dx: line, dy: line)
		if isGhost { context.setLineDash(phase: 0, lengths: [5, 4]) }
		switch control.kind {
		case .stick: drawStick(area, line)
		case .dpad: drawDpad(area, line)
		case .button: drawButton(area, line)
		}
		context.setLineDash(phase: 0, lengths: [])
		if isSelected {
			let ring = control.isRound ? UIBezierPath(ovalIn: area)
				: UIBezierPath(roundedRect: area, cornerRadius: area.height * 0.38)
			ring.lineWidth = line + 1.5
			Self.selection.setStroke()
			ring.stroke()
		}
	}

	private func stroke(_ path: UIBezierPath, _ line: CGFloat, fill: UIColor) {
		if !isGhost {
			fill.setFill()
			path.fill()
		}
		path.lineWidth = line
		Self.outline.setStroke()
		path.stroke()
	}

	private func drawStick(_ area: CGRect, _ line: CGFloat) {
		stroke(UIBezierPath(ovalIn: area), line, fill: Self.fill)
		let radius = area.width * 0.27
		let travel = area.width / 2 - radius
		let centre = CGPoint(x: bounds.midX + CGFloat(stick.x) * travel, y: bounds.midY - CGFloat(stick.y) * travel)
		let knob = UIBezierPath(ovalIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2))
		stroke(knob, line, fill: isPressed ? Self.lit : UIColor.white.withAlphaComponent(0.28))
	}

	private func drawDpad(_ area: CGRect, _ line: CGFloat) {
		let arm = area.width * 0.34
		let x0 = area.minX, x1 = area.midX - arm / 2, x2 = area.midX + arm / 2, x3 = area.maxX
		let y0 = area.minY, y1 = area.midY - arm / 2, y2 = area.midY + arm / 2, y3 = area.maxY
		let cross = UIBezierPath()
		cross.move(to: CGPoint(x: x1, y: y0))
		for point in [(x2, y0), (x2, y1), (x3, y1), (x3, y2), (x2, y2), (x2, y3), (x1, y3), (x1, y2), (x0, y2), (x0, y1), (x1, y1)] {
			cross.addLine(to: CGPoint(x: point.0, y: point.1))
		}
		cross.close()
		cross.lineJoinStyle = .round
		stroke(cross, line, fill: Self.fill)

		let arms: [(GamepadButtons, CGRect, CGFloat)] = [
			(.dpadUp, CGRect(x: x1, y: y0, width: arm, height: y1 - y0), 0),
			(.dpadRight, CGRect(x: x2, y: y1, width: x3 - x2, height: arm), .pi / 2),
			(.dpadDown, CGRect(x: x1, y: y2, width: arm, height: y3 - y2), .pi),
			(.dpadLeft, CGRect(x: x0, y: y1, width: x1 - x0, height: arm), -.pi / 2),
		]
		for (direction, armRect, turn) in arms {
			if directions.contains(direction), !isGhost {
				Self.lit.setFill()
				UIBezierPath(rect: armRect.insetBy(dx: line, dy: line)).fill()
			}
			// A small arrowhead pointing outwards
			let size = arm * 0.26
			let arrow = UIBezierPath()
			arrow.move(to: CGPoint(x: 0, y: -size * 0.6))
			arrow.addLine(to: CGPoint(x: size * 0.7, y: size * 0.5))
			arrow.addLine(to: CGPoint(x: -size * 0.7, y: size * 0.5))
			arrow.close()
			arrow.apply(CGAffineTransform(rotationAngle: turn))
			arrow.apply(CGAffineTransform(translationX: armRect.midX, y: armRect.midY))
			Self.outline.setFill()
			arrow.fill()
		}
	}

	private func drawButton(_ area: CGRect, _ line: CGFloat) {
		let shape = control.isRound ? UIBezierPath(ovalIn: area)
			: UIBezierPath(roundedRect: area, cornerRadius: area.height * 0.38)
		stroke(shape, line, fill: isPressed ? Self.lit : Self.fill)

		if names == .playStation, drawPlayStationShape(area, line) { return }
		if let systemImage = control.systemImage {
			let configuration = UIImage.SymbolConfiguration(pointSize: area.height * 0.4, weight: .semibold)
			guard let image = UIImage(systemName: systemImage, withConfiguration: configuration)?
				.withTintColor(.white, renderingMode: .alwaysOriginal) else { return }
			image.draw(at: CGPoint(x: bounds.midX - image.size.width / 2, y: bounds.midY - image.size.height / 2))
			return
		}
		let text = control.label(names)
		guard !text.isEmpty else { return }
		let size = area.height * (text.count > 1 ? 0.4 : 0.48)
		var font = UIFont.systemFont(ofSize: size, weight: .bold)
		if let rounded = font.fontDescriptor.withDesign(.rounded) { font = UIFont(descriptor: rounded, size: size) }
		let string = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor.white])
		let textSize = string.size()
		string.draw(at: CGPoint(x: bounds.midX - textSize.width / 2, y: bounds.midY - textSize.height / 2))
	}

	/// Cross, circle, square and triangle, drawn rather than typed so they look the same in every font.
	private func drawPlayStationShape(_ area: CGRect, _ line: CGFloat) -> Bool {
		let r = area.width * 0.2
		let c = CGPoint(x: bounds.midX, y: bounds.midY)
		let path = UIBezierPath()
		switch control {
		case .south:
			path.move(to: CGPoint(x: c.x - r, y: c.y - r))
			path.addLine(to: CGPoint(x: c.x + r, y: c.y + r))
			path.move(to: CGPoint(x: c.x + r, y: c.y - r))
			path.addLine(to: CGPoint(x: c.x - r, y: c.y + r))
		case .east:
			path.append(UIBezierPath(ovalIn: CGRect(x: c.x - r * 1.1, y: c.y - r * 1.1, width: r * 2.2, height: r * 2.2)))
		case .west:
			path.append(UIBezierPath(rect: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)))
		case .north:
			path.move(to: CGPoint(x: c.x, y: c.y - r * 1.15))
			path.addLine(to: CGPoint(x: c.x + r * 1.2, y: c.y + r * 0.85))
			path.addLine(to: CGPoint(x: c.x - r * 1.2, y: c.y + r * 0.85))
			path.close()
		default:
			return false
		}
		path.lineWidth = line * 1.4
		path.lineCapStyle = .round
		path.lineJoinStyle = .round
		UIColor.white.setStroke()
		path.stroke()
		return true
	}
}

/// The on-screen controller in SwiftUI. Playing, it reports the pad's state; with `editing`, it's the surface
/// `TouchPadEditor` arranges the controls on.
struct TouchPadOverlay: UIViewRepresentable {
	var layout: TouchLayout
	var controls: [TouchControl]
	var names: TouchControl.Names
	var onState: (GamepadState) -> Void = { _ in }
	var editing = false
	var selected = Binding<TouchControl?>.constant(nil)
	var onMove: ((TouchLayout) -> Void)?
	var onMoveEnded: (() -> Void)?

	func makeUIView(context: Context) -> TouchPadView { TouchPadView() }

	func updateUIView(_ view: TouchPadView, context: Context) {
		view.onState = onState
		view.onMove = onMove
		view.onMoveEnded = onMoveEnded
		let selected = selected
		view.onSelect = { selected.wrappedValue = $0 }
		view.names = names
		view.controls = controls
		view.layout = layout
		view.editing = editing
		view.selected = selected.wrappedValue
	}

	/// Going away with fingers still down: the host must not be left holding a button.
	static func dismantleUIView(_ view: TouchPadView, coordinator: ()) {
		view.releaseAll()
	}
}

/// Arranging the on-screen controller: drag a control to move it; the panel sets its size, hides it, and sets
/// the size and opacity of them all. Shown over a running stream (the picture stays visible behind) or on its
/// own from Settings. Landscape and portrait are arranged separately: turn the device to do the other.
struct TouchPadEditor: View {
	@Bindable var settings: AppSettings
	let controls: [TouchControl]
	let names: TouchControl.Names
	/// Nothing is behind (Settings): draw a backdrop rather than dimming a stream.
	var backdrop = false
	let done: () -> Void

	@State private var draft = TouchLayout()
	@State private var selected: TouchControl?
	@State private var confirmingReset = false
	/// The panel can be dragged out of the way of the controls under it.
	@State private var panelOffset = CGSize.zero
	@GestureState private var panelDrag = CGSize.zero

	var body: some View {
		GeometryReader { proxy in
			let portrait = proxy.size.height > proxy.size.width
			ZStack {
				(backdrop ? Color(white: 0.11) : Color.black.opacity(0.5))
					.ignoresSafeArea()
				TouchPadOverlay(layout: draft, controls: controls, names: names, editing: true, selected: $selected,
				                onMove: { draft = $0 }, onMoveEnded: save)
					.ignoresSafeArea()
				panel(portrait: portrait)
					.offset(x: panelOffset.width + panelDrag.width, y: panelOffset.height + panelDrag.height)
			}
		}
		.onAppear { draft = settings.touchLayout }
		.statusBarHidden(true)
		.confirmationDialog("Put every control back where it started?", isPresented: $confirmingReset, titleVisibility: .visible) {
			Button("Reset Controls", role: .destructive) {
				draft = TouchLayout()
				selected = nil
				save()
			}
		} message: {
			Text("Positions, sizes and hidden controls go back to standard, in landscape and in portrait.")
		}
	}

	private func save() {
		settings.touchLayout = draft
	}

	private func panel(portrait: Bool) -> some View {
		VStack(spacing: 10) {
			HStack(spacing: 8) {
				Image(systemName: "line.3.horizontal")
					.foregroundStyle(.white.opacity(0.5))
					.accessibilityHidden(true)
				Text(selected.map { $0.title(names) } ?? "Drag a control to move it")
					.font(.subheadline.weight(.semibold))
					.lineLimit(1)
					.minimumScaleFactor(0.7)
				Spacer(minLength: 0)
				Text(portrait ? "Portrait" : "Landscape")
					.font(.caption)
					.foregroundStyle(.white.opacity(0.6))
			}
			.contentShape(Rectangle())
			.gesture(
				DragGesture()
					.updating($panelDrag) { value, drag, _ in drag = value.translation }
					.onEnded { value in
						panelOffset.width += value.translation.width
						panelOffset.height += value.translation.height
					}
			)

			if let selected {
				let placement = draft.placement(selected, portrait: portrait) ?? TouchLayout.Placement()
				slider("Size", range: TouchLayout.controlScaleRange,
				       value: Binding { placement.scale } set: { scale in
				       	var changed = placement
				       	changed.scale = scale
				       	draft.set(changed, for: selected, portrait: portrait)
				       })
				Button {
					var changed = placement
					changed.hidden.toggle()
					draft.set(changed, for: selected, portrait: portrait)
					save()
				} label: {
					Label(placement.hidden ? "Show This Control" : "Hide This Control",
					      systemImage: placement.hidden ? "eye" : "eye.slash")
						.frame(maxWidth: .infinity)
				}
				.buttonStyle(.bordered)
			}
			slider("All sizes", range: TouchLayout.scaleRange, value: $draft.scale)
			slider("Opacity", range: TouchLayout.opacityRange, value: $draft.opacity)
			HStack(spacing: 10) {
				Button("Reset", role: .destructive) { confirmingReset = true }
					.buttonStyle(.bordered)
					.disabled(!draft.isCustomised)
				Button {
					save()
					done()
				} label: {
					Text("Done").frame(maxWidth: .infinity)
				}
				.buttonStyle(.borderedProminent)
			}
		}
		.font(.subheadline)
		.foregroundStyle(.white)
		.tint(.accentColor)
		.padding(14)
		.frame(width: 300)
		.background(Color(white: 0.08).opacity(0.92), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
		.overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(.white.opacity(0.15)))
	}

	private func slider(_ title: String, range: ClosedRange<Double>, value: Binding<Double>) -> some View {
		HStack(spacing: 8) {
			Text(title)
				.frame(width: 64, alignment: .leading)
			Slider(value: value, in: range) { editing in
				if !editing { save() }
			}
			.accessibilityLabel(title)
		}
	}
}
