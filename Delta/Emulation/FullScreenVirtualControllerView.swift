//
//  FullScreenVirtualControllerView.swift
//  Delta
//
//  Created for Full Screen virtual controls support.
//

import UIKit

import DeltaCore
import MelonDSDeltaCore

public extension GameControllerInputType
{
    static let virtualController = GameControllerInputType("com.rileytestut.Delta.input.virtualController")
}

// MARK: - FullScreenVirtualControllerView -

final class FullScreenVirtualControllerView: UIView, GameController
{
    // MARK: GameController
    
    var name: String {
        return NSLocalizedString("Virtual Controller", comment: "")
    }
    
    var playerIndex: Int?
    
    let inputType: GameControllerInputType = .virtualController
    
    var defaultInputMapping: GameControllerInputMappingProtocol? {
        return InputMapping()
    }
    
    // MARK: Configuration
    
    var controlsAlpha: CGFloat = 0.7 {
        didSet {
            self.updateControlsAppearance()
        }
    }
    
    var isHapticFeedbackEnabled: Bool = true
    
    // MARK: Private Properties
    
    private var activeInputs = [AnyInput: Input]()
    
    private lazy var hapticGenerator: UIImpactFeedbackGenerator = {
        if #available(iOS 17.5, *)
        {
            return UIImpactFeedbackGenerator(style: .light, view: self)
        }
        else
        {
            return UIImpactFeedbackGenerator(style: .light)
        }
    }()
    
    private let dPadView = VirtualDPadView()
    private let faceButtonsView = VirtualFaceButtonsView()
    
    private let lButton = VirtualButtonView(title: "L", style: .shoulder, input: MelonDSGameInput.l)
    private let rButton = VirtualButtonView(title: "R", style: .shoulder, input: MelonDSGameInput.r)
    private let selectButton = VirtualButtonView(title: "SELECT", style: .meta, input: MelonDSGameInput.select)
    private let startButton = VirtualButtonView(title: "START", style: .meta, input: MelonDSGameInput.start)
    private let menuButton = VirtualButtonView(symbolName: "line.3.horizontal", style: .meta, input: StandardGameControllerInput.menu)
    
    private var allControlViews: [UIView] {
        return [self.dPadView, self.faceButtonsView, self.lButton, self.rButton, self.selectButton, self.menuButton, self.startButton]
    }
    
    // MARK: Initialization
    
    override init(frame: CGRect)
    {
        super.init(frame: frame)
        self.commonInit()
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
        self.commonInit()
    }
    
    private func commonInit()
    {
        self.backgroundColor = .clear
        self.isMultipleTouchEnabled = true
        self.isOpaque = false
        
        self.dPadView.onDirectionsChanged = { [weak self] previousDirections, currentDirections in
            self?.handleInputsChanged(
                from: previousDirections.map(\.gameInput),
                to: currentDirections.map(\.gameInput)
            )
        }
        
        self.faceButtonsView.onButtonsChanged = { [weak self] previousButtons, currentButtons in
            self?.handleInputsChanged(
                from: previousButtons.map(\.gameInput),
                to: currentButtons.map(\.gameInput)
            )
        }
        
        for button in [self.lButton, self.rButton, self.selectButton, self.startButton]
        {
            button.onPressChanged = { [weak self] input, isPressed in
                self?.setInput(input, pressed: isPressed)
            }
        }
        
        self.menuButton.onTap = { [weak self] input in
            self?.triggerMenuInput(input)
        }
        
        for controlView in self.allControlViews
        {
            self.addSubview(controlView)
        }
        
        self.updateControlsAppearance()
    }
    
    // MARK: Public Methods
    
    func deactivateAllInputs()
    {
        let inputsToDeactivate = Array(self.activeInputs.values)
        self.activeInputs.removeAll()
        
        for input in inputsToDeactivate
        {
            self.deactivate(input)
        }
        
        self.dPadView.reset()
        self.faceButtonsView.reset()
        
        for button in [self.lButton, self.rButton, self.selectButton, self.menuButton, self.startButton]
        {
            button.reset()
        }
    }
    
    // MARK: Hit Testing
    
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView?
    {
        guard !self.isHidden, self.alpha > 0.01, self.isUserInteractionEnabled else { return nil }
        
        for subview in self.subviews.reversed()
        {
            let convertedPoint = subview.convert(point, from: self)
            if let hitView = subview.hitTest(convertedPoint, with: event)
            {
                return hitView
            }
        }
        
        // Pass through touches outside virtual buttons so DS touch screen and gestures still work.
        return nil
    }
    
    // MARK: Layout
    
    override func layoutSubviews()
    {
        super.layoutSubviews()
        
        let safeFrame = self.bounds.inset(by: self.safeAreaInsets)
        guard !safeFrame.isEmpty else { return }
        
        let isLandscape = self.bounds.width > self.bounds.height
        let isPad = UIDevice.current.userInterfaceIdiom == .pad || min(self.bounds.width, self.bounds.height) >= 600
        
        let rawPadSize: CGFloat
        if isPad
        {
            rawPadSize = 152
        }
        else if isLandscape
        {
            rawPadSize = min(132, max(108, safeFrame.height * 0.38))
        }
        else
        {
            rawPadSize = min(130, max(106, safeFrame.width * 0.34))
        }
        
        let padSize = min(rawPadSize, max(88, (safeFrame.width - 48) * 0.44))
        
        let shoulderWidth: CGFloat = isPad ? 92 : 76
        let shoulderHeight: CGFloat = isPad ? 40 : 34
        
        let metaWidth: CGFloat = isPad ? 68 : 58
        let menuWidth: CGFloat = isPad ? 52 : 44
        let metaHeight: CGFloat = isPad ? 30 : 26
        let metaSpacing: CGFloat = isPad ? 14 : 10
        
        let horizontalInset: CGFloat = isPad ? 24 : 14
        
        // Meta row (Select, Menu, Start) centered along bottom safe area.
        let totalMetaWidth = metaWidth + metaSpacing + menuWidth + metaSpacing + metaWidth
        let metaStartX = safeFrame.midX - (totalMetaWidth / 2)
        let metaY = safeFrame.maxY - metaHeight - 8
        
        self.selectButton.frame = CGRect(x: metaStartX, y: metaY, width: metaWidth, height: metaHeight)
        self.menuButton.frame = CGRect(x: self.selectButton.frame.maxX + metaSpacing, y: metaY, width: menuWidth, height: metaHeight)
        self.startButton.frame = CGRect(x: self.menuButton.frame.maxX + metaSpacing, y: metaY, width: metaWidth, height: metaHeight)
        
        if isLandscape
        {
            let topInset: CGFloat = isPad ? 20 : 12
            let padBottomInset: CGFloat = isPad ? 24 : 16
            let padY = safeFrame.maxY - padBottomInset - padSize
            
            self.lButton.frame = CGRect(x: safeFrame.minX + horizontalInset, y: safeFrame.minY + topInset, width: shoulderWidth, height: shoulderHeight)
            self.rButton.frame = CGRect(x: safeFrame.maxX - horizontalInset - shoulderWidth, y: safeFrame.minY + topInset, width: shoulderWidth, height: shoulderHeight)
            
            self.dPadView.frame = CGRect(x: safeFrame.minX + horizontalInset, y: padY, width: padSize, height: padSize)
            self.faceButtonsView.frame = CGRect(x: safeFrame.maxX - horizontalInset - padSize, y: padY, width: padSize, height: padSize)
        }
        else
        {
            let padBottomY = metaY - 12
            let padY = padBottomY - padSize
            let shoulderY = padY - 14 - shoulderHeight
            
            self.dPadView.frame = CGRect(x: safeFrame.minX + horizontalInset, y: padY, width: padSize, height: padSize)
            self.faceButtonsView.frame = CGRect(x: safeFrame.maxX - horizontalInset - padSize, y: padY, width: padSize, height: padSize)
            
            self.lButton.frame = CGRect(x: safeFrame.minX + horizontalInset, y: shoulderY, width: shoulderWidth, height: shoulderHeight)
            self.rButton.frame = CGRect(x: safeFrame.maxX - horizontalInset - shoulderWidth, y: shoulderY, width: shoulderWidth, height: shoulderHeight)
        }
    }
}

// MARK: - Private Helpers -

private extension FullScreenVirtualControllerView
{
    struct InputMapping: GameControllerInputMappingProtocol
    {
        var gameControllerInputType: GameControllerInputType {
            return .virtualController
        }
        
        func input(forControllerInput controllerInput: Input) -> Input?
        {
            if let standardInput = StandardGameControllerInput(input: controllerInput), standardInput == .menu
            {
                return standardInput
            }
            
            if case .game = controllerInput.type
            {
                return controllerInput
            }
            
            return nil
        }
    }
    
    func updateControlsAppearance()
    {
        let alpha = min(max(self.controlsAlpha, 0.0), 1.0)
        for controlView in self.allControlViews
        {
            controlView.alpha = alpha
        }
    }
    
    func triggerHapticFeedback()
    {
        guard self.isHapticFeedbackEnabled else { return }
        self.hapticGenerator.impactOccurred()
    }
    
    func setInput(_ input: Input, pressed: Bool)
    {
        let key = AnyInput(input)
        
        if pressed
        {
            guard self.activeInputs[key] == nil else { return }
            self.activeInputs[key] = input
            self.activate(input)
            self.triggerHapticFeedback()
        }
        else
        {
            guard let activeInput = self.activeInputs.removeValue(forKey: key) else { return }
            self.deactivate(activeInput)
        }
    }
    
    func handleInputsChanged(from previous: [Input], to current: [Input])
    {
        let previousKeys = Set(previous.map(AnyInput.init))
        let currentByKey = Dictionary(uniqueKeysWithValues: current.map { (AnyInput($0), $0) })
        let currentKeys = Set(currentByKey.keys)
        
        let deactivatedKeys = previousKeys.subtracting(currentKeys)
        let activatedKeys = currentKeys.subtracting(previousKeys)
        
        for key in deactivatedKeys
        {
            if let activeInput = self.activeInputs.removeValue(forKey: key)
            {
                self.deactivate(activeInput)
            }
        }
        
        var shouldVibrate = false
        for key in activatedKeys
        {
            if self.activeInputs[key] == nil, let input = currentByKey[key]
            {
                self.activeInputs[key] = input
                self.activate(input)
                shouldVibrate = true
            }
        }
        
        if shouldVibrate
        {
            self.triggerHapticFeedback()
        }
    }
    
    func triggerMenuInput(_ input: Input)
    {
        self.triggerHapticFeedback()
        self.activate(input)
        self.deactivate(input)
    }
}

// MARK: - VirtualControlStyle -

private enum VirtualControlStyle
{
    static let fillColor = UIColor(white: 0.12, alpha: 0.50)
    static let pressedFillColor = UIColor(white: 1.0, alpha: 0.36)
    static let borderColor = UIColor(white: 1.0, alpha: 0.38)
    static let pressedBorderColor = UIColor(white: 1.0, alpha: 0.85)
    static let foregroundColor = UIColor(white: 1.0, alpha: 0.92)
    static let subtleForegroundColor = UIColor(white: 1.0, alpha: 0.45)
}

// MARK: - VirtualDPadView -

private final class VirtualDPadView: UIView
{
    enum Direction: CaseIterable, Hashable
    {
        case up
        case down
        case left
        case right
        
        var gameInput: MelonDSGameInput {
            switch self
            {
            case .up: return .up
            case .down: return .down
            case .left: return .left
            case .right: return .right
            }
        }
    }
    
    var onDirectionsChanged: ((_ previous: Set<Direction>, _ current: Set<Direction>) -> Void)?
    
    private var trackedTouch: UITouch?
    private var activeDirections = Set<Direction>()
    
    private let crossLayer = CAShapeLayer()
    private let highlightLayers: [Direction: CAShapeLayer] = [
        .up: CAShapeLayer(),
        .down: CAShapeLayer(),
        .left: CAShapeLayer(),
        .right: CAShapeLayer()
    ]
    private let arrowLayers: [Direction: CAShapeLayer] = [
        .up: CAShapeLayer(),
        .down: CAShapeLayer(),
        .left: CAShapeLayer(),
        .right: CAShapeLayer()
    ]
    
    override init(frame: CGRect)
    {
        super.init(frame: frame)
        self.commonInit()
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
        self.commonInit()
    }
    
    private func commonInit()
    {
        self.backgroundColor = .clear
        self.isOpaque = false
        self.isMultipleTouchEnabled = false
        
        self.crossLayer.fillColor = VirtualControlStyle.fillColor.cgColor
        self.crossLayer.strokeColor = VirtualControlStyle.borderColor.cgColor
        self.crossLayer.lineWidth = 1.25
        self.crossLayer.lineJoin = .round
        self.layer.addSublayer(self.crossLayer)
        
        for direction in Direction.allCases
        {
            if let highlightLayer = self.highlightLayers[direction]
            {
                highlightLayer.fillColor = VirtualControlStyle.pressedFillColor.cgColor
                highlightLayer.isHidden = true
                self.layer.addSublayer(highlightLayer)
            }
            
            if let arrowLayer = self.arrowLayers[direction]
            {
                arrowLayer.fillColor = VirtualControlStyle.subtleForegroundColor.cgColor
                self.layer.addSublayer(arrowLayer)
            }
        }
    }
    
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool
    {
        let center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        let radius = (min(self.bounds.width, self.bounds.height) / 2) + 8
        let dx = point.x - center.x
        let dy = point.y - center.y
        return (dx * dx + dy * dy) <= (radius * radius)
    }
    
    override func layoutSubviews()
    {
        super.layoutSubviews()
        
        let size = min(self.bounds.width, self.bounds.height)
        guard size > 0 else { return }
        
        let originX = (self.bounds.width - size) / 2
        let originY = (self.bounds.height - size) / 2
        
        let armWidth = size * 0.34
        let armInset = (size - armWidth) / 2
        let cornerRadius = armWidth * 0.22
        
        let vRect = CGRect(x: originX + armInset, y: originY, width: armWidth, height: size)
        let hRect = CGRect(x: originX, y: originY + armInset, width: size, height: armWidth)
        
        let crossPath = UIBezierPath(roundedRect: vRect, cornerRadius: cornerRadius)
        crossPath.append(UIBezierPath(roundedRect: hRect, cornerRadius: cornerRadius))
        self.crossLayer.path = crossPath.cgPath
        
        let armLength = armInset
        let armRects: [Direction: CGRect] = [
            .up: CGRect(x: originX + armInset, y: originY, width: armWidth, height: armLength + 2),
            .down: CGRect(x: originX + armInset, y: originY + size - armLength - 2, width: armWidth, height: armLength + 2),
            .left: CGRect(x: originX, y: originY + armInset, width: armLength + 2, height: armWidth),
            .right: CGRect(x: originX + size - armLength - 2, y: originY + armInset, width: armLength + 2, height: armWidth)
        ]
        
        for (direction, rect) in armRects
        {
            let corners: UIRectCorner
            switch direction
            {
            case .up: corners = [.topLeft, .topRight]
            case .down: corners = [.bottomLeft, .bottomRight]
            case .left: corners = [.topLeft, .bottomLeft]
            case .right: corners = [.topRight, .bottomRight]
            }
            
            let path = UIBezierPath(roundedRect: rect, byRoundingCorners: corners, cornerRadii: CGSize(width: cornerRadius, height: cornerRadius))
            self.highlightLayers[direction]?.path = path.cgPath
            self.arrowLayers[direction]?.path = self.makeArrowPath(in: rect, direction: direction).cgPath
        }
    }
    
    func reset()
    {
        self.trackedTouch = nil
        self.activeDirections.removeAll()
        self.updateVisualState()
    }
    
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        guard let touch = self.trackedTouch ?? touches.first else { return }
        self.trackedTouch = touch
        self.updateDirections(for: touch.location(in: self))
    }
    
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        guard let touch = self.trackedTouch, touches.contains(touch) else { return }
        self.updateDirections(for: touch.location(in: self))
    }
    
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        guard let touch = self.trackedTouch, touches.contains(touch) else { return }
        self.trackedTouch = nil
        self.setActiveDirections([])
    }
    
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        guard let touch = self.trackedTouch, touches.contains(touch) else { return }
        self.trackedTouch = nil
        self.setActiveDirections([])
    }
    
    private func updateDirections(for point: CGPoint)
    {
        let center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        let dx = point.x - center.x
        let dy = point.y - center.y
        let distance = hypot(dx, dy)
        let radius = min(self.bounds.width, self.bounds.height) / 2
        
        guard distance >= radius * 0.18 else {
            self.setActiveDirections([])
            return
        }
        
        // Standard 8-way D-Pad using sin(22.5°) ~= 0.3827 threshold.
        let threshold = distance * 0.3827
        var directions = Set<Direction>()
        
        if dx > threshold { directions.insert(.right) }
        else if dx < -threshold { directions.insert(.left) }
        
        if dy > threshold { directions.insert(.down) }
        else if dy < -threshold { directions.insert(.up) }
        
        self.setActiveDirections(directions)
    }
    
    private func setActiveDirections(_ newDirections: Set<Direction>)
    {
        guard newDirections != self.activeDirections else { return }
        let previous = self.activeDirections
        self.activeDirections = newDirections
        self.updateVisualState()
        self.onDirectionsChanged?(previous, newDirections)
    }
    
    private func updateVisualState()
    {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        
        for (direction, layer) in self.highlightLayers
        {
            let isActive = self.activeDirections.contains(direction)
            layer.isHidden = !isActive
            self.arrowLayers[direction]?.fillColor = (isActive ? VirtualControlStyle.foregroundColor : VirtualControlStyle.subtleForegroundColor).cgColor
        }
        
        CATransaction.commit()
    }
    
    private func makeArrowPath(in rect: CGRect, direction: Direction) -> UIBezierPath
    {
        let arrowSize = min(rect.width, rect.height) * 0.28
        let cx = rect.midX
        let cy = rect.midY
        let path = UIBezierPath()
        
        switch direction
        {
        case .up:
            path.move(to: CGPoint(x: cx, y: cy - arrowSize * 0.6))
            path.addLine(to: CGPoint(x: cx + arrowSize * 0.75, y: cy + arrowSize * 0.45))
            path.addLine(to: CGPoint(x: cx - arrowSize * 0.75, y: cy + arrowSize * 0.45))
            
        case .down:
            path.move(to: CGPoint(x: cx, y: cy + arrowSize * 0.6))
            path.addLine(to: CGPoint(x: cx + arrowSize * 0.75, y: cy - arrowSize * 0.45))
            path.addLine(to: CGPoint(x: cx - arrowSize * 0.75, y: cy - arrowSize * 0.45))
            
        case .left:
            path.move(to: CGPoint(x: cx - arrowSize * 0.6, y: cy))
            path.addLine(to: CGPoint(x: cx + arrowSize * 0.45, y: cy - arrowSize * 0.75))
            path.addLine(to: CGPoint(x: cx + arrowSize * 0.45, y: cy + arrowSize * 0.75))
            
        case .right:
            path.move(to: CGPoint(x: cx + arrowSize * 0.6, y: cy))
            path.addLine(to: CGPoint(x: cx - arrowSize * 0.45, y: cy - arrowSize * 0.75))
            path.addLine(to: CGPoint(x: cx - arrowSize * 0.45, y: cy + arrowSize * 0.75))
        }
        
        path.close()
        return path
    }
}

// MARK: - VirtualFaceButtonsView -

private final class VirtualFaceButtonsView: UIView
{
    enum FaceButton: CaseIterable, Hashable
    {
        case x
        case y
        case a
        case b
        
        var title: String {
            switch self
            {
            case .x: return "X"
            case .y: return "Y"
            case .a: return "A"
            case .b: return "B"
            }
        }
        
        var gameInput: MelonDSGameInput {
            switch self
            {
            case .x: return .x
            case .y: return .y
            case .a: return .a
            case .b: return .b
            }
        }
    }
    
    var onButtonsChanged: ((_ previous: Set<FaceButton>, _ current: Set<FaceButton>) -> Void)?
    
    private struct ButtonItem
    {
        let button: FaceButton
        let view: UIView
        let label: UILabel
    }
    
    private var items: [ButtonItem] = []
    private var touchButtons = [UITouch: Set<FaceButton>]()
    private var activeButtons = Set<FaceButton>()
    
    override init(frame: CGRect)
    {
        super.init(frame: frame)
        self.commonInit()
    }
    
    required init?(coder: NSCoder)
    {
        super.init(coder: coder)
        self.commonInit()
    }
    
    private func commonInit()
    {
        self.backgroundColor = .clear
        self.isOpaque = false
        self.isMultipleTouchEnabled = true
        
        for faceButton in FaceButton.allCases
        {
            let container = UIView()
            container.isUserInteractionEnabled = false
            container.backgroundColor = VirtualControlStyle.fillColor
            container.layer.borderColor = VirtualControlStyle.borderColor.cgColor
            container.layer.borderWidth = 1.25
            
            let label = UILabel()
            label.text = faceButton.title
            label.textAlignment = .center
            label.textColor = VirtualControlStyle.foregroundColor
            label.font = UIFont.systemFont(ofSize: 16, weight: .bold)
            container.addSubview(label)
            
            self.addSubview(container)
            self.items.append(ButtonItem(button: faceButton, view: container, label: label))
        }
    }
    
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool
    {
        let center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        let radius = (min(self.bounds.width, self.bounds.height) / 2) + 8
        let dx = point.x - center.x
        let dy = point.y - center.y
        return (dx * dx + dy * dy) <= (radius * radius)
    }
    
    override func layoutSubviews()
    {
        super.layoutSubviews()
        
        let size = min(self.bounds.width, self.bounds.height)
        guard size > 0 else { return }
        
        let buttonDiameter = size * 0.36
        let offset = (size - buttonDiameter) / 2
        let center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        
        let fontSize = max(13, min(18, buttonDiameter * 0.38))
        
        for item in self.items
        {
            let buttonCenter: CGPoint
            switch item.button
            {
            case .x: buttonCenter = CGPoint(x: center.x, y: center.y - offset)
            case .b: buttonCenter = CGPoint(x: center.x, y: center.y + offset)
            case .y: buttonCenter = CGPoint(x: center.x - offset, y: center.y)
            case .a: buttonCenter = CGPoint(x: center.x + offset, y: center.y)
            }
            
            // Set bounds and center (not frame) so layout remains valid while scale transform is active.
            item.view.bounds = CGRect(x: 0, y: 0, width: buttonDiameter, height: buttonDiameter)
            item.view.center = buttonCenter
            item.view.layer.cornerRadius = buttonDiameter / 2
            item.label.frame = item.view.bounds
            item.label.font = UIFont.systemFont(ofSize: fontSize, weight: .bold)
        }
    }
    
    func reset()
    {
        self.touchButtons.removeAll()
        self.activeButtons.removeAll()
        self.updateVisualState()
    }
    
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        for touch in touches
        {
            self.touchButtons[touch] = self.buttons(at: touch.location(in: self))
        }
        self.recomputeActiveButtons()
    }
    
    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        for touch in touches
        {
            self.touchButtons[touch] = self.buttons(at: touch.location(in: self))
        }
        self.recomputeActiveButtons()
    }
    
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        for touch in touches
        {
            self.touchButtons.removeValue(forKey: touch)
        }
        self.recomputeActiveButtons()
    }
    
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        for touch in touches
        {
            self.touchButtons.removeValue(forKey: touch)
        }
        self.recomputeActiveButtons()
    }
    
    private func buttons(at point: CGPoint) -> Set<FaceButton>
    {
        guard let firstItem = self.items.first else { return [] }
        let radius = firstItem.view.bounds.width / 2
        // Slightly generous hit radius so rolling thumb between adjacent buttons (e.g. Y+B) feels responsive.
        let hitRadius = radius * 1.25
        
        var matched = Set<FaceButton>()
        for item in self.items
        {
            let distance = hypot(point.x - item.view.center.x, point.y - item.view.center.y)
            if distance <= hitRadius
            {
                matched.insert(item.button)
            }
        }
        
        return matched
    }
    
    private func recomputeActiveButtons()
    {
        var union = Set<FaceButton>()
        for buttons in self.touchButtons.values
        {
            union.formUnion(buttons)
        }
        
        guard union != self.activeButtons else { return }
        let previous = self.activeButtons
        self.activeButtons = union
        self.updateVisualState()
        self.onButtonsChanged?(previous, union)
    }
    
    private func updateVisualState()
    {
        for item in self.items
        {
            let isPressed = self.activeButtons.contains(item.button)
            item.view.backgroundColor = isPressed ? VirtualControlStyle.pressedFillColor : VirtualControlStyle.fillColor
            item.view.layer.borderColor = (isPressed ? VirtualControlStyle.pressedBorderColor : VirtualControlStyle.borderColor).cgColor
            item.view.transform = isPressed ? CGAffineTransform(scaleX: 0.93, y: 0.93) : .identity
        }
    }
}

// MARK: - VirtualButtonView -

private final class VirtualButtonView: UIView
{
    enum Style
    {
        case shoulder
        case meta
    }
    
    let input: Input
    
    var onPressChanged: ((_ input: Input, _ isPressed: Bool) -> Void)?
    var onTap: ((_ input: Input) -> Void)?
    
    private let style: Style
    private let pillView = UIView()
    private let label = UILabel()
    private let imageView = UIImageView()
    
    private var activeTouches = Set<UITouch>()
    private var isPressed: Bool = false
    
    init(title: String, style: Style, input: Input)
    {
        self.input = input
        self.style = style
        super.init(frame: .zero)
        
        self.commonInit()
        
        self.label.text = title
        self.label.isHidden = false
        self.imageView.isHidden = true
    }
    
    init(symbolName: String, style: Style, input: Input)
    {
        self.input = input
        self.style = style
        super.init(frame: .zero)
        
        self.commonInit()
        
        let config = UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
        self.imageView.image = UIImage(systemName: symbolName, withConfiguration: config)
        self.imageView.isHidden = false
        self.label.isHidden = true
    }
    
    required init?(coder: NSCoder)
    {
        fatalError("init(coder:) has not been implemented")
    }
    
    private func commonInit()
    {
        self.backgroundColor = .clear
        self.isOpaque = false
        self.isMultipleTouchEnabled = true
        
        self.pillView.isUserInteractionEnabled = false
        self.pillView.backgroundColor = VirtualControlStyle.fillColor
        self.pillView.layer.borderColor = VirtualControlStyle.borderColor.cgColor
        self.pillView.layer.borderWidth = 1.25
        self.addSubview(self.pillView)
        
        self.label.textAlignment = .center
        self.label.textColor = VirtualControlStyle.foregroundColor
        self.label.font = (self.style == .shoulder)
            ? UIFont.systemFont(ofSize: 14, weight: .bold)
            : UIFont.systemFont(ofSize: 10, weight: .bold)
        self.label.adjustsFontSizeToFitWidth = true
        self.label.minimumScaleFactor = 0.7
        self.label.isUserInteractionEnabled = false
        self.pillView.addSubview(self.label)
        
        self.imageView.contentMode = .center
        self.imageView.tintColor = VirtualControlStyle.foregroundColor
        self.imageView.isUserInteractionEnabled = false
        self.pillView.addSubview(self.imageView)
    }
    
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool
    {
        // Slightly expanded hit area for comfortable shoulder & meta button taps.
        return self.bounds.insetBy(dx: -8, dy: -8).contains(point)
    }
    
    override func layoutSubviews()
    {
        super.layoutSubviews()
        
        self.pillView.bounds = self.bounds
        self.pillView.center = CGPoint(x: self.bounds.midX, y: self.bounds.midY)
        self.pillView.layer.cornerRadius = self.bounds.height / 2
        self.label.frame = self.pillView.bounds.insetBy(dx: 6, dy: 2)
        self.imageView.frame = self.pillView.bounds
    }
    
    func reset()
    {
        self.activeTouches.removeAll()
        self.isPressed = false
        self.updateVisualState()
    }
    
    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        self.activeTouches.formUnion(touches)
        self.setPressed(true)
    }
    
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        let wasInside = touches.contains { self.bounds.insetBy(dx: -12, dy: -12).contains($0.location(in: self)) }
        self.activeTouches.subtract(touches)
        
        if self.activeTouches.isEmpty
        {
            self.setPressed(false)
            if wasInside
            {
                self.onTap?(self.input)
            }
        }
    }
    
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?)
    {
        self.activeTouches.subtract(touches)
        if self.activeTouches.isEmpty
        {
            self.setPressed(false)
        }
    }
    
    private func setPressed(_ pressed: Bool)
    {
        guard self.isPressed != pressed else { return }
        self.isPressed = pressed
        self.updateVisualState()
        self.onPressChanged?(self.input, pressed)
    }
    
    private func updateVisualState()
    {
        self.pillView.backgroundColor = self.isPressed ? VirtualControlStyle.pressedFillColor : VirtualControlStyle.fillColor
        self.pillView.layer.borderColor = (self.isPressed ? VirtualControlStyle.pressedBorderColor : VirtualControlStyle.borderColor).cgColor
        self.pillView.transform = self.isPressed ? CGAffineTransform(scaleX: 0.94, y: 0.94) : .identity
    }
}
