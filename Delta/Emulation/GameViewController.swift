//
//  GameViewController.swift
//  Delta
//
//  Created by Riley Testut on 5/5/15.
//  Copyright © 2016 Riley Testut. All rights reserved.
//

import UIKit
import Photos

import DeltaCore
import GBADeltaCore
import N64DeltaCore
import MelonDSDeltaCore
import GPGXDeltaCore

import Roxas
import AltKit
import SwiftUI

private var kvoContext = 0

private extension DeltaCore.ControllerSkin
{
    func hasTouchScreen(for traits: DeltaCore.ControllerSkin.Traits) -> Bool
    {
        let hasTouchScreen = self.items(for: traits)?.contains(where: { $0.kind == .touchScreen }) ?? false
        return hasTouchScreen
    }
}

private extension GameViewController
{
    struct PausedSaveState: SaveStateProtocol
    {
        var fileURL: URL
        var gameType: GameType
        
        var isSaved = false
        
        init(fileURL: URL, gameType: GameType)
        {
            self.fileURL = fileURL
            self.gameType = gameType
        }
    }
    
    struct DefaultInputMapping: GameControllerInputMappingProtocol
    {
        let gameController: GameController
        
        var gameControllerInputType: GameControllerInputType {
            return self.gameController.inputType
        }
        
        func input(forControllerInput controllerInput: Input) -> Input?
        {
            if let mappedInput = self.gameController.defaultInputMapping?.input(forControllerInput: controllerInput)
            {
                return mappedInput
            }
            
            // Only intercept controller skin inputs.
            guard controllerInput.type == .controller(.controllerSkin) else { return nil }
            
            let actionInput = ActionInput(stringValue: controllerInput.stringValue)
            return actionInput
        }
    }
    
    struct SustainInputsMapping: GameControllerInputMappingProtocol
    {
        let gameController: GameController
        
        var gameControllerInputType: GameControllerInputType {
            return self.gameController.inputType
        }
        
        func input(forControllerInput controllerInput: Input) -> Input?
        {
            if let mappedInput = self.gameController.defaultInputMapping?.input(forControllerInput: controllerInput), mappedInput == StandardGameControllerInput.menu
            {
                return mappedInput
            }
            
            return controllerInput
        }
    }
}

class GameViewController: DeltaCore.GameViewController
{
    /// Assumed to be Delta.Game instance
    override var game: GameProtocol? {
        willSet {
            self.emulatorCore?.removeObserver(self, forKeyPath: #keyPath(EmulatorCore.state), context: &kvoContext)
            
            let game = self.game as? Game
            NotificationCenter.default.removeObserver(self, name: .NSManagedObjectContextDidSave, object: game?.managedObjectContext)
        }
        didSet {
            self.emulatorCore?.addObserver(self, forKeyPath: #keyPath(EmulatorCore.state), options: [.old], context: &kvoContext)
            
            let game = self.game as? Game
            NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.managedObjectContextDidChange(with:)), name: .NSManagedObjectContextObjectsDidChange, object: game?.managedObjectContext)
            
            self.emulatorCore?.saveHandler = { [weak self] _ in self?.updateGameSave() }
            
            if oldValue?.fileURL != game?.fileURL
            {
                self.shouldResetSustainedInputs = true
                self.virtualControllerView.deactivateAllInputs()
            }
            
            if self.isFullScreen && game?.type != .ds
            {
                self.isFullScreen = false
                self.isVirtualControllerHidden = false
                
                if self.isViewLoaded
                {
                    self.hideFullScreenButton()
                }
            }
            
            self.updateControllers()
            self.updateAudio()
            
            self.presentedGyroAlert = false
            
            self.startTrackingAchievements()
            
            if let emulatorBridge = self.emulatorCore?.deltaCore.emulatorBridge as? GBAEmulatorBridge
            {
                if let activeEvent
                {
                    // Safe to call multiple times
                    self.activateEvent(activeEvent)
                }
                else
                {
                    // No active event, so reset patchesDirectoryURL.
                    emulatorBridge.patchesDirectoryURL = nil
                }
            }
        }
    }
    
    private var isGameScene: Bool {
        let gameScene = self.view.window?.windowScene as? GameScene
        return gameScene != nil
    }
    
    //MARK: - Private Properties -
    private var pauseViewController: PauseViewController?
    private var pausingGameController: GameController?
    
    // Prevents the same save state from being saved multiple times
    private var pausedSaveState: PausedSaveState? {
        didSet
        {
            if let saveState = oldValue, self.pausedSaveState == nil
            {
                do
                {
                    try FileManager.default.removeItem(at: saveState.fileURL)
                }
                catch
                {
                    print(error)
                }
            }
        }
    }
    
    private var _deepLinkResumingSaveState: SaveStateProtocol? {
        didSet {
            guard let saveState = oldValue, _deepLinkResumingSaveState == nil else { return }
            
            do
            {
                try FileManager.default.removeItem(at: saveState.fileURL)
            }
            catch
            {
                print(error)
            }
        }
    }
    
    private var _isLoadingSaveState = false
    
    // Events
    private var activeEvent: Event?
    private var isEventActive: Bool {
        let isEventActive = self.activeEvent != nil
        return isEventActive
    }
    
    // Online Multiplayer
    private var onlineConnectionDate: Date?
    private var onlineBackgroundTaskID: UIBackgroundTaskIdentifier?
    
    // Handoff
    private var isContinuingHandoff = false
    private var handoffPlaceholderView: RSTPlaceholderView!
    
    // Gestures
    private var isMenuButtonHeldDown = false
    private var ignoreNextMenuInput = false
    private lazy var menuButtonGestureRecognizers = self.makeMenuButtonGestureRecognizers()
    private lazy var menuButtonKeyboardGestureRecognizers = self.makeMenuButtonGestureRecognizers()

    private lazy var gameScreenRepositionGestureRecognizer: UILongPressGestureRecognizer = {
        let gestureRecognizer = UILongPressGestureRecognizer(target: self, action: #selector(GameViewController.handleGameScreenRepositionGesture(_:)))
        gestureRecognizer.delegate = self
        return gestureRecognizer
    }()
    
    private lazy var fullScreenTapGestureRecognizer: UITapGestureRecognizer = {
        let gestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(GameViewController.handleFullScreenTapGesture(_:)))
        gestureRecognizer.delegate = self
        gestureRecognizer.delaysTouchesBegan = false
        gestureRecognizer.delaysTouchesEnded = false
        gestureRecognizer.cancelsTouchesInView = false
        return gestureRecognizer
    }()
    
    private var repositionAnchor: CGPoint? // Location where the current drag began.
    private lazy var repositionFeedbackGenerator: UIImpactFeedbackGenerator = {
        if #available(iOS 17.5, *)
        {
            return UIImpactFeedbackGenerator(style: .light, view: self.view)
        }
        else
        {
            return UIImpactFeedbackGenerator(style: .light)
        }
    }()
        
    private var repositionResetButton: UIButton!
    private var repositionResetButtonTimer: Timer?
    
    private var isFullScreen: Bool = false
    private var isVirtualControllerHidden: Bool = false
    private var fullScreenControlsStackView: UIStackView!
    private var fullScreenControlsLeadingConstraint: NSLayoutConstraint!
    private var fullScreenControlsCenterXConstraint: NSLayoutConstraint!
    private var fullScreenButton: UIButton!
    private var virtualControlsToggleButton: UIButton!
    private var fullScreenButtonTimer: Timer?
    
    private lazy var virtualControllerView: FullScreenVirtualControllerView = {
        let view = FullScreenVirtualControllerView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.isHidden = true
        return view
    }()
    
    private var previousHorizontalSizeClass: UIUserInterfaceSizeClass?
    
    // Cover
    private var coverView: CoverView?
    private var isShowingCover = false
    
    @available(iOS 27.1, *)
    private var previousHingeStatus: UIHinge.Status? {
        get {
            guard let rawStatus = _previousHingeStatus else { return nil }
            return UIHinge.Status(rawValue: rawStatus)
        }
        set {
            _previousHingeStatus = newValue?.rawValue
        }
    }
    private var _previousHingeStatus: Int?
    
    // Sustain Buttons
    private var isSelectingSustainedButtons = false
    private var sustainInputsMapping: SustainInputsMapping?
    private var shouldResetSustainedInputs = false
    
    private var sustainButtonsContentView: UIView!
    private var sustainButtonsBlurView: UIVisualEffectView!
    private var sustainButtonsBackgroundView: RSTPlaceholderView!
    private var inputsToSustain = [AnyInput: Double]()
    
    private var isGyroActive = false
    private var presentedGyroAlert = false
    
    private var presentedJITAlert = false
    
    private var achievementsTracker: AchievementsTracker?
    private var isPreparingAchievements = false
    private var hasGameAchievements: Bool? // nil until RetroAchievements finishes loading the game
    
    @available(iOS 27.0, *)
    private var displayRegistration: UISceneAccessoryRegistration? {
        get { _displayRegistration as? UISceneAccessoryRegistration }
        set { _displayRegistration = newValue }
    }
    private var _displayRegistration: AnyObject?
    
    // iOS 27+: Passed to our scene accessory, so we can recognize the external display scene the system presents for this window.
    private let externalDisplayIdentifier = UUID().uuidString
    
    override var shouldAutorotate: Bool {
        return !self.isGyroActive && !self.isShowingCover
    }
    
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        guard self.isGyroActive || self.isShowingCover else {
            return super.supportedInterfaceOrientations
        }
        
        // Lock orientation to whatever current device orientation is.
        
        switch UIDevice.current.orientation
        {
        case .portrait: return .portrait
        case .portraitUpsideDown: return .portraitUpsideDown
            
        // UIDevice.landscapeLeft == UIInterfaceOrientation.landscapeRight (and vice versa)
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
            
        default: return super.supportedInterfaceOrientations
        }
    }
    
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        return .all
    }
    
    override var prefersStatusBarHidden: Bool {
        return !ExperimentalFeatures.shared.showStatusBar.isEnabled
    }
    
    override var preferredStatusBarStyle: UIStatusBarStyle {
        return .lightContent
    }
    
    required init()
    {
        super.init()
        
        self.initialize()
    }
    
    required init?(coder aDecoder: NSCoder)
    {
        super.init(coder: aDecoder)
        
        self.initialize()
    }
    
    private func initialize()
    {
        self.delegate = self
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.updateControllers), name: .externalGameControllerDidConnect, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.updateControllers), name: .externalGameControllerDidDisconnect, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.didEnterBackground(with:)), name: UIApplication.didEnterBackgroundNotification, object: UIApplication.shared)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.settingsDidChange(with:)), name: Settings.didChangeNotification, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.deepLinkControllerWillLaunchGame(with:)), name: .deepLinkControllerWillLaunchGame, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.deepLinkControllerLaunchGame(with:)), name: .deepLinkControllerLaunchGame, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.didActivateGyro(with:)), name: GBA.didActivateGyroNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.didDeactivateGyro(with:)), name: GBA.didDeactivateGyroNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.gbaDidEnableSaving(with:)), name: GBA.didEnableSavingNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.gbaDidDisableSaving(with:)), name: GBA.didDisableSavingNotification, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.didConnectOnline(with:)), name: MelonDS.didConnectToWFCNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.didDisconnectFromOnline(with:)), name: MelonDS.didDisconnectFromWFCNotification, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.emulationDidQuit(with:)), name: EmulatorCore.emulationDidQuitNotification, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.didEnableJIT(with:)), name: ServerManager.didEnableJITNotification, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.sceneWillConnect(with:)), name: UIScene.willConnectNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.sceneDidDisconnect(with:)), name: UIScene.didDisconnectNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.sceneSessionWillQuit(with:)), name: UISceneSession.willQuitNotification, object: nil)
        
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.sceneKeyboardFocusDidChange(with:)), name: UIScene.keyboardFocusDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.keyboardDidShow(with:)), name: UIResponder.keyboardDidShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.keyboardDidChangeFrame(with:)), name: UIResponder.keyboardDidChangeFrameNotification, object: nil)
        
        self.automaticallyPausesWhileInactive = Settings.pauseWhileInactive
    }
    
    deinit
    {
        self.emulatorCore?.removeObserver(self, forKeyPath: #keyPath(EmulatorCore.state), context: &kvoContext)
    }
    
    // MARK: - GameControllerReceiver -
    override func gameController(_ gameController: GameController, didActivate input: Input, value: Double)
    {
        super.gameController(gameController, didActivate: input, value: value)
        
        // Ignore unless we're the active scene.
        guard self.view.window?.windowScene?.hasKeyboardFocus == true else { return }
        
        if self.isSelectingSustainedButtons
        {
            guard let pausingGameController = self.pausingGameController, gameController == pausingGameController else { return }
            
            if input != StandardGameControllerInput.menu
            {
                self.inputsToSustain[AnyInput(input)] = value
            }
        }
        else if let standardInput = StandardGameControllerInput(input: input), standardInput == .menu, gameController.inputType == .controllerSkin
        {
            self.isMenuButtonHeldDown = true
            
            let sustainInputsMapping = SustainInputsMapping(gameController: gameController)
            gameController.addReceiver(self, inputMapping: sustainInputsMapping)
        }
        else if let actionInput = ActionInput(input: input), let emulatorCore = self.emulatorCore, emulatorCore.state == .running
        {
            switch actionInput
            {
            case .quickSave: self.performQuickSaveAction()
            case .quickLoad: self.performQuickLoadAction()
            case .fastForward: self.performFastForwardAction(activate: true)
            case .reverseScreens: self.performReverseScreensAction()
            case .screenshot: self.performScreenshotAction()
            case .toggleFastForward:
                let isFastForwarding = (emulatorCore.rate != emulatorCore.deltaCore.supportedRates.lowerBound)
                self.performFastForwardAction(activate: !isFastForwarding)
            }
        }
        else if self.isMenuButtonHeldDown
        {
            self.ignoreNextMenuInput = true
            
            if gameController.sustainedInputs.keys.contains(AnyInput(input))
            {
                DispatchQueue.main.async {
                    gameController.unsustain(input)
                }
            }
            else
            {                
                gameController.sustain(input, value: value)
            }
        }
    }
    
    override func gameController(_ gameController: GameController, didDeactivate input: Input)
    {
        super.gameController(gameController, didDeactivate: input)
        
        // Ignore unless we're the active scene.
        guard self.view.window?.windowScene?.hasKeyboardFocus == true else { return }
        
        if self.isSelectingSustainedButtons
        {
            if input.isContinuous
            {
                self.inputsToSustain[AnyInput(input)] = nil
            }
        }
        else if let standardInput = StandardGameControllerInput(input: input), standardInput == .menu, gameController.inputType == .controllerSkin
        {
            self.isMenuButtonHeldDown = false
            
            // Reset controller mapping back to what it should be.
            self.updateControllers()
        }
        else if let actionInput = ActionInput(input: input)
        {
            switch actionInput
            {
            case .quickSave: break
            case .quickLoad: break
            case .fastForward: self.performFastForwardAction(activate: false)
            case .toggleFastForward: break
            case .reverseScreens: break
            case .screenshot: break
            }
        }
    }
}


//MARK: - UIViewController -
/// UIViewController
extension GameViewController
{
    override func viewDidLoad()
    {
        super.viewDidLoad()
        
        // Lays out self.gameView, so we can pin self.sustainButtonsContentView to it without resulting in a temporary "cannot satisfy constraints".
        self.view.layoutIfNeeded()
        
        self.controllerView.translucentControllerSkinOpacity = Settings.translucentControllerSkinOpacity
        self.virtualControllerView.controlsAlpha = Settings.translucentControllerSkinOpacity
        self.virtualControllerView.isHapticFeedbackEnabled = Settings.isButtonHapticFeedbackEnabled
        
        // Sustain Button
        self.sustainButtonsContentView = UIView(frame: CGRect(x: 0, y: 0, width: self.gameView.bounds.width, height: self.gameView.bounds.height))
        self.sustainButtonsContentView.translatesAutoresizingMaskIntoConstraints = false
        self.sustainButtonsContentView.isHidden = true
        self.view.insertSubview(self.sustainButtonsContentView, aboveSubview: self.gameView)
        
        let blurEffect = UIBlurEffect(style: .dark)
        let vibrancyEffect = UIVibrancyEffect(blurEffect: blurEffect)
        
        self.sustainButtonsBlurView = UIVisualEffectView(effect: blurEffect)
        self.sustainButtonsBlurView.frame = CGRect(x: 0, y: 0, width: self.sustainButtonsContentView.bounds.width, height: self.sustainButtonsContentView.bounds.height)
        self.sustainButtonsBlurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.sustainButtonsContentView.addSubview(self.sustainButtonsBlurView)
        
        let vibrancyView = UIVisualEffectView(effect: vibrancyEffect)
        vibrancyView.frame = CGRect(x: 0, y: 0, width: self.sustainButtonsBlurView.contentView.bounds.width, height: self.sustainButtonsBlurView.contentView.bounds.height)
        vibrancyView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.sustainButtonsBlurView.contentView.addSubview(vibrancyView)
        
        self.sustainButtonsBackgroundView = RSTPlaceholderView(frame: CGRect(x: 0, y: 0, width: vibrancyView.contentView.bounds.width, height: vibrancyView.contentView.bounds.height))
        self.sustainButtonsBackgroundView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.sustainButtonsBackgroundView.textLabel.text = NSLocalizedString("Select Buttons to Hold Down", comment: "")
        self.sustainButtonsBackgroundView.textLabel.numberOfLines = 1
        self.sustainButtonsBackgroundView.textLabel.minimumScaleFactor = 0.5
        self.sustainButtonsBackgroundView.textLabel.adjustsFontSizeToFitWidth = true
        self.sustainButtonsBackgroundView.detailTextLabel.text = NSLocalizedString("Press the Menu button when finished.", comment: "")
        self.sustainButtonsBackgroundView.alpha = 0.0
        vibrancyView.contentView.addSubview(self.sustainButtonsBackgroundView)
        
        // Handoff
        self.handoffPlaceholderView = RSTPlaceholderView(frame: CGRect(x: 0, y: 0, width: self.view.bounds.width, height: self.view.bounds.height))
        self.handoffPlaceholderView.translatesAutoresizingMaskIntoConstraints = false
        self.handoffPlaceholderView.isHidden = true
        self.handoffPlaceholderView.textLabel.isHidden = true
        self.handoffPlaceholderView.detailTextLabel.font = UIFont.preferredFont(forTextStyle: .body)
        self.handoffPlaceholderView.detailTextLabel.text = NSLocalizedString("Resuming…", comment: "")
        self.handoffPlaceholderView.detailTextLabel.numberOfLines = 1
        self.handoffPlaceholderView.detailTextLabel.minimumScaleFactor = 0.5
        self.handoffPlaceholderView.detailTextLabel.adjustsFontSizeToFitWidth = true
        self.handoffPlaceholderView.activityIndicatorView.isHidden = false
        self.handoffPlaceholderView.activityIndicatorView.startAnimating()
        self.handoffPlaceholderView.activityIndicatorView.color = .white
        self.view.insertSubview(self.handoffPlaceholderView, aboveSubview: self.gameView)
        
        if #available(iOS 27.1, *)
        {
            // Cover
            
            let hingeInteraction = UIHingeInteraction { [weak self] interaction, update in
                self?.hingeDidUpdate(update)
            }
            self.view.addInteraction(hingeInteraction)
        }
        
        // Virtual Controller Overlay (Full Screen DS without external controller)
        self.view.addSubview(self.virtualControllerView)
        
        // Full Screen Controls (Exit Full Screen + Toggle Virtual Controls)
        var fullScreenButtonConfiguration: UIButton.Configuration
        if #available(iOS 26, *)
        {
            fullScreenButtonConfiguration = .glass()
        }
        else
        {
            fullScreenButtonConfiguration = .plain()
            fullScreenButtonConfiguration.cornerStyle = .capsule
            fullScreenButtonConfiguration.background.visualEffect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        fullScreenButtonConfiguration.baseForegroundColor = .white
        fullScreenButtonConfiguration.image = UIImage(systemName: "arrow.down.right.and.arrow.up.left", withConfiguration: UIImage.SymbolConfiguration(scale: .large))
        fullScreenButtonConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 18)

        self.fullScreenButton = UIButton(configuration: fullScreenButtonConfiguration, primaryAction: UIAction { [weak self] _ in
            self?.exitFullScreen()
        })
        self.fullScreenButton.translatesAutoresizingMaskIntoConstraints = false
        self.fullScreenButton.accessibilityLabel = NSLocalizedString("Exit Full Screen", comment: "")
        
        var virtualControlsButtonConfiguration = fullScreenButtonConfiguration
        virtualControlsButtonConfiguration.image = UIImage(systemName: "gamecontroller.fill", withConfiguration: UIImage.SymbolConfiguration(scale: .large))
        
        self.virtualControlsToggleButton = UIButton(configuration: virtualControlsButtonConfiguration, primaryAction: UIAction { [weak self] _ in
            self?.toggleVirtualControls()
        })
        self.virtualControlsToggleButton.translatesAutoresizingMaskIntoConstraints = false
        self.virtualControlsToggleButton.isHidden = true
        
        self.fullScreenControlsStackView = UIStackView(arrangedSubviews: [self.fullScreenButton, self.virtualControlsToggleButton])
        self.fullScreenControlsStackView.axis = .horizontal
        self.fullScreenControlsStackView.alignment = .center
        self.fullScreenControlsStackView.spacing = 12
        self.fullScreenControlsStackView.translatesAutoresizingMaskIntoConstraints = false
        self.fullScreenControlsStackView.alpha = 0.0
        self.view.addSubview(self.fullScreenControlsStackView)
        
        // Reset Game Screen Position Button
        var repositionResetButtonConfiguration: UIButton.Configuration
        if #available(iOS 26, *)
        {
            repositionResetButtonConfiguration = .clearGlass()
        }
        else
        {
            repositionResetButtonConfiguration = .plain()
            repositionResetButtonConfiguration.cornerStyle = .capsule
            repositionResetButtonConfiguration.background.visualEffect = UIBlurEffect(style: .systemUltraThinMaterial)
        }
        repositionResetButtonConfiguration.baseForegroundColor = .red
        repositionResetButtonConfiguration.title = NSLocalizedString("Reset", comment: "")
        repositionResetButtonConfiguration.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 18, bottom: 12, trailing: 18)

        self.repositionResetButton = UIButton(configuration: repositionResetButtonConfiguration, primaryAction: UIAction { [weak self] _ in
            self?.resetGameScreenPosition()
        })
        self.repositionResetButton.translatesAutoresizingMaskIntoConstraints = false
        self.repositionResetButton.alpha = 0.0
        self.repositionResetButton.isHidden = true
        self.view.addSubview(self.repositionResetButton)

        // Gestures
        for gestureRecognizer in self.menuButtonGestureRecognizers
        {
            self.view.addGestureRecognizer(gestureRecognizer)
        }
        
        self.view.addGestureRecognizer(self.gameScreenRepositionGestureRecognizer)
        self.view.addGestureRecognizer(self.fullScreenTapGestureRecognizer)

        // Auto Layout
        self.fullScreenControlsLeadingConstraint = self.fullScreenControlsStackView.leadingAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.leadingAnchor, constant: 16)
        self.fullScreenControlsCenterXConstraint = self.fullScreenControlsStackView.centerXAnchor.constraint(equalTo: self.view.centerXAnchor)
        
        NSLayoutConstraint.activate([
            self.virtualControllerView.leadingAnchor.constraint(equalTo: self.view.leadingAnchor),
            self.virtualControllerView.trailingAnchor.constraint(equalTo: self.view.trailingAnchor),
            self.virtualControllerView.topAnchor.constraint(equalTo: self.view.topAnchor),
            self.virtualControllerView.bottomAnchor.constraint(equalTo: self.view.bottomAnchor),
            
            self.fullScreenControlsStackView.topAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.topAnchor, constant: 16),
            
            self.repositionResetButton.topAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.topAnchor, constant: 8),
            self.repositionResetButton.trailingAnchor.constraint(equalTo: self.view.safeAreaLayoutGuide.trailingAnchor, constant: -16),

            self.sustainButtonsContentView.leadingAnchor.constraint(equalTo: self.gameView.leadingAnchor),
            self.sustainButtonsContentView.trailingAnchor.constraint(equalTo: self.gameView.trailingAnchor),
            self.sustainButtonsContentView.topAnchor.constraint(equalTo: self.gameView.topAnchor),
            self.sustainButtonsContentView.bottomAnchor.constraint(equalTo: self.gameView.bottomAnchor),
            
            self.handoffPlaceholderView.leadingAnchor.constraint(equalTo: self.gameView.leadingAnchor),
            self.handoffPlaceholderView.trailingAnchor.constraint(equalTo: self.gameView.trailingAnchor),
            self.handoffPlaceholderView.topAnchor.constraint(equalTo: self.gameView.topAnchor),
            self.handoffPlaceholderView.bottomAnchor.constraint(equalTo: self.gameView.bottomAnchor),
        ])
        
        self.updateControllers()
        
        // Register the accessory so the system can present this content on an external display.
        if #available(iOS 27.0, *)
        {
            let configuration = UISceneConfiguration()
            configuration.sceneClass = ExternalDisplayScene.self
            configuration.delegateClass = ExternalDisplaySceneDelegate.self
            
            let accessory = UISceneAccessory.externalNonInteractive(sceneConfiguration: configuration, userInfo: self.externalDisplayIdentifier)
            self.displayRegistration = self.registerSceneAccessory(accessory)
            self.displayRegistration?.isEnabled = Settings.supportsExternalDisplays
        }
    }
    
    override func viewDidAppear(_ animated: Bool)
    {
        super.viewDidAppear(animated)
        
        if self.emulatorCore?.deltaCore == MelonDS.core, ProcessInfo.processInfo.isJITAvailable
        {
            self.showJITEnabledAlert()
        }
        
        self.startGameActivity()
        
        if let scene = UIApplication.shared.externalDisplayScene, Settings.supportsExternalDisplays
        {
            // We have priority, so replace whatever is currently on external display.
            self.connectExternalDisplay(for: scene)
        }
        
        if #available(iOS 27.1, *), self.previousHingeStatus == nil
        {
            if self.view.traitCollection.horizontalSizeClass == .compact
            {
                // Device has compact width, so assume we're using outer display (and thus closed).
                self.previousHingeStatus = .closed
            }
            else
            {
                // Otherwise default to `partiallyOpen` so we're definitely notified if device is closed.
                self.previousHingeStatus = .partiallyOpen
            }
        }
    }
    
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator)
    {
        super.viewWillTransition(to: size, with: coordinator)
        
        guard UIApplication.shared.applicationState != .background else { return }
                
        coordinator.animate(alongsideTransition: { (context) in
            self.updateControllerSkin()
        }, completion: { (context) in
            // Custom filters aren't updated while rotating, so update them once game views have their final size.
            self.updateCustomFilters()
        })
    }
    
    override func viewDidLayoutSubviews()
    {
        super.viewDidLayoutSubviews()
        
        if let sustainButtonsBackgroundView
        {
            // Fixes Hold Button description laying out vertically after orientation change.
            sustainButtonsBackgroundView.detailTextLabel.preferredMaxLayoutWidth = sustainButtonsBackgroundView.bounds.width
        }
        
        if let coverView, let windowScene = coverView.window?.windowScene
        {
            switch windowScene.interfaceOrientation
            {
            case .landscapeLeft: coverView.transform = .identity
            case .landscapeRight: coverView.transform = .init(rotationAngle: .pi)
            case .portrait: coverView.transform = .init(rotationAngle: (3 * .pi) / 2)
            case .portraitUpsideDown: coverView.transform = .init(rotationAngle: .pi / 2)
            case .unknown: coverView.transform = .identity
            @unknown default: coverView.transform = .identity
            }
            
            // Set frame, not bounds, to always match self.view's bounds regardless of transform.
            coverView.frame = CGRect(x: 0, y: 0, width: self.view.bounds.width, height: self.view.bounds.height)
        }
        
        let horizontalSizeClass = self.traitCollection.horizontalSizeClass
        if horizontalSizeClass != self.previousHorizontalSizeClass
        {
            // Will automatically track changes thanks to Automatic trait tracking https://developer.apple.com/documentation/uikit/automatic-trait-tracking
            self.updateControllerSkin()
            self.previousHorizontalSizeClass = horizontalSizeClass
        }
        
        // Game view sizes may have changed, which affects custom filters.
        self.updateCustomFilters()
    }
    
    // MARK: - Segues
    /// KVO
    
    override func prepare(for segue: UIStoryboardSegue, sender: Any?)
    {
        guard let identifier = segue.identifier else { return }
        
        self.pauseGameActivity()
        
        switch identifier
        {
        case "showGamesViewController":
            let gamesViewController = (segue.destination as! UINavigationController).topViewController as! GamesViewController
            gamesViewController.isReturningFromGame = true
            
            if let emulatorCore = self.emulatorCore
            {
                gamesViewController.theme = .translucent
                gamesViewController.activeEmulatorCore = emulatorCore
                
                self.updateAutoSaveState()
            }
            else
            {
                gamesViewController.theme = .opaque
            }
            
        case "pause":
            
            self.virtualControllerView.deactivateAllInputs()
            
            if let game = self.game
            {
                let fileURL = FileManager.default.uniqueTemporaryURL()
                self.pausedSaveState = PausedSaveState(fileURL: fileURL, gameType: game.type)
                
                self.emulatorCore?.saveSaveState(to: fileURL)
            }

            guard let gameController = sender as? GameController else {
                fatalError("sender for pauseSegue must be the game controller that pressed the Menu button")
            }
            
            self.pausingGameController = gameController
            
            let pauseViewController = segue.destination as! PauseViewController
            pauseViewController.pauseText = (self.game as? Game)?.name ?? NSLocalizedString("Delta", comment: "")
            pauseViewController.emulatorCore = self.emulatorCore
            pauseViewController.saveStatesViewControllerDelegate = self
            pauseViewController.isHardcoreModeActive = self.isHardcoreModeActive
            pauseViewController.cheatsViewControllerDelegate = self
            pauseViewController.closeButtonTitle = self.isGameScene ? NSLocalizedString("Close", comment: "") : NSLocalizedString("Main Menu", comment: "")
            pauseViewController.showsCloseButton = !self.isEventActive
            
            pauseViewController.startEventHandler = { [weak self, weak pauseViewController] event in
                self?.activateEvent(event)
                pauseViewController?.dismiss()
            }
            
            if let traits = self.controllerView.controllerSkinTraits, let menuInsets = self.controllerView.controllerSkin?.menuInsets(for: traits)
            {
                pauseViewController.menuInsets = menuInsets
            }
                        
            pauseViewController.fastForwardItem?.isSelected = (self.emulatorCore?.rate != self.emulatorCore?.deltaCore.supportedRates.lowerBound)
            pauseViewController.fastForwardItem?.action = { [unowned self] item in
                self.performFastForwardAction(activate: item.isSelected)
            }
            pauseViewController.screenshotItem?.action = { [unowned self] item in
                self.performScreenshotAction()
            }
            
            pauseViewController.sustainButtonsItem?.isSelected = gameController.sustainedInputs.count > 0
            pauseViewController.sustainButtonsItem?.action = { [unowned self, unowned pauseViewController] item in
                
                for input in gameController.sustainedInputs.keys
                {
                    gameController.unsustain(input)
                }
                
                if item.isSelected
                {
                    self.showSustainButtonView()
                    pauseViewController.dismiss()
                }
                
                // Re-set gameController as pausingGameController.
                self.pausingGameController = gameController
            }
            
            pauseViewController.fullScreenItem?.isSelected = self.isFullScreen
            pauseViewController.fullScreenItem?.action = { [weak self] _ in
                guard let self else { return }
                
                if self.isFullScreen
                {
                    self.exitFullScreen()
                }
                else
                {
                    self.enterFullScreen()
                }
            }
            
            let gameType = self.game?.type ?? .unknown
            if gameType != .ds
            {
                // Only DS games support Full Screen mode.
                pauseViewController.fullScreenItem = nil
            }
            
            if self.emulatorCore?.deltaCore.supportedRates.upperBound == 1
            {
                pauseViewController.fastForwardItem = nil
            }
            
            if let emulatorCore, emulatorCore.isWirelessMultiplayerActive
            {
                pauseViewController.saveStateItem = nil
                pauseViewController.loadStateItem = nil
                pauseViewController.cheatCodesItem = nil
                pauseViewController.fastForwardItem = nil
            }
            
            if self.isEventActive
            {
                pauseViewController.saveStateItem = nil
                pauseViewController.loadStateItem = nil
                pauseViewController.cheatCodesItem = nil
                
                let image = UIImage(systemName: "xmark.circle", withConfiguration: UIImage.SymbolConfiguration(pointSize: 35))?.withRenderingMode(.alwaysTemplate)
                pauseViewController.eventsItem?.text = String(localized: "Stop DLC")
                pauseViewController.eventsItem?.image = image
                pauseViewController.eventsItem?.action = { [weak self] item in
                    item.isSelected = false
                    self?.stopEvent()
                }
            }
            else
            {
                let supportsDLC = (self.game as? Game)?.supportsDLC ?? false
                if !supportsDLC
                {
                    pauseViewController.eventsItem = nil
                }
            }
            
            if self.isHardcoreModeActive
            {
                // Saving save states is fine, just not loading them
                // pauseViewController.saveStateItem = nil
                
                pauseViewController.loadStateItem?.isEnabled = false
                pauseViewController.cheatCodesItem?.isEnabled = false
            }
            
            self.pauseViewController = pauseViewController
            
        default: break
        }
    }
    
    @IBAction private func unwindFromPauseViewController(_ segue: UIStoryboardSegue)
    {
        self.pauseViewController = nil
        self.pausingGameController = nil
        
        guard let identifier = segue.identifier else { return }
        
        switch identifier
        {
        case "unwindFromPauseMenu":
            
            self.pausedSaveState = nil
            
            DispatchQueue.main.async {
                
                if self._isLoadingSaveState
                {
                    // If loading save state, resume emulation immediately (since the game view needs to be updated ASAP)
                    
                    if self.resumeEmulation()
                    {
                        // Temporarily disable audioManager to prevent delayed audio bug when using 3D Touch Peek & Pop
                        self.emulatorCore?.audioManager.isEnabled = false
                        
                        // Re-enable after delay
                        
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            self.emulatorCore?.audioManager.isEnabled = true
                        }
                    }
                }
                else
                {
                    // Otherwise, wait for the transition to complete before resuming emulation
                    self.transitionCoordinator?.animate(alongsideTransition: nil, completion: { (context) in
                        self.resumeEmulation()
                    })
                }
                
                self._isLoadingSaveState = false
                
                if self.emulatorCore?.deltaCore == MelonDS.core, ProcessInfo.processInfo.isJITAvailable
                {
                    self.transitionCoordinator?.animate(alongsideTransition: nil, completion: { (context) in
                        self.showJITEnabledAlert()
                    })
                }
            }
            
            self.startGameActivity()
            
        case "unwindToGames":
            if self.isGameScene
            {
                guard let session = self.view.window?.windowScene?.session else { return }
                UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { error in
                    Logger.main.error("Failed to close game window. \(error.localizedDescription, privacy: .public)")
                }
                
                // Ensure emulation stops when explicitly quit.
                self.emulatorCore?.stop()
            }
            else
            {
                DispatchQueue.main.async {
                    self.transitionCoordinator?.animate(alongsideTransition: nil, completion: { (context) in
                        self.performSegue(withIdentifier: "showGamesViewController", sender: nil)
                    })
                }
            }
                        
        default: break
        }
    }
    
    @IBAction private func unwindFromGamesViewController(with segue: UIStoryboardSegue)
    {
        self.pausedSaveState = nil
        
        if let emulatorCore = self.emulatorCore, emulatorCore.state == .paused
        {
            emulatorCore.resume()
        }
    }
    
    // MARK: - KVO
    /// KVO
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey : Any]?, context: UnsafeMutableRawPointer?)
    {
        guard context == &kvoContext else { return super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context) }
        
        guard let rawValue = change?[.oldKey] as? Int, let previousState = EmulatorCore.State(rawValue: rawValue) else { return }
        
        if let saveState = _deepLinkResumingSaveState, let emulatorCore = self.emulatorCore, emulatorCore.state == .running
        {
            emulatorCore.pause()
            
            do
            {
                try emulatorCore.load(saveState)
            }
            catch
            {
                print(error)
            }
            
            _deepLinkResumingSaveState = nil
            emulatorCore.resume()
        }
        
        if previousState == .stopped
        {
            self.emulatorCore?.updateCheats()
        }
        
        if self.emulatorCore?.state == .running
        {
            DatabaseManager.shared.performBackgroundTask { (context) in
                guard let game = self.game as? Game else { return }
                
                let backgroundGame = context.object(with: game.objectID) as! Game
                backgroundGame.playedDate = Date()
                
                context.saveWithErrorLogging()
            }
        }
    }
}

//MARK: - Emulation -
private extension GameViewController
{
    func quitEmulation()
    {
        if let presentedViewController = self.presentedViewController
        {
            presentedViewController.dismiss(animated: true) {
                self.quitEmulation()
            }
            
            return
        }
        
        self.updateAutoSaveState()
        
        self.emulatorCore?.stop()
        self.game = nil
        
        // Make sure split view controller doesn't accidentally re-appear.
        self.controllerView.resignFirstResponder()
        
        if self.isGameScene
        {
            guard let session = self.view.window?.windowScene?.session else { return }
            UIApplication.shared.requestSceneSessionDestruction(session, options: nil) { error in
                Logger.main.error("Failed to close game window. \(error.localizedDescription, privacy: .public)")
            }
        }
        else
        {
            self.performSegue(withIdentifier: "showGamesViewController", sender: nil)
        }
        
        self.stopGameActivity()
    }
}

//MARK: - Controllers -
private extension GameViewController
{
    @objc func updateControllers()
    {
        let firstActiveController = ExternalGameControllerManager.shared.connectedControllers.first(where: { $0.playerIndex != nil })
        if firstActiveController == nil && Settings.localControllerPlayerIndex == nil
        {
            Settings.localControllerPlayerIndex = 0
        }
        else if let index = Settings.localControllerPlayerIndex, ExternalGameControllerManager.shared.connectedControllers.contains(where: { $0.playerIndex == index })
        {
            // There is an active controller with same player index as local controller, so disable local controller.
            Settings.localControllerPlayerIndex = nil
        }
        
        // If Settings.localControllerPlayerIndex is non-nil, show controller view.
        if let index = Settings.localControllerPlayerIndex
        {
            self.controllerView.playerIndex = index
            self.controllerView.isHidden = false
        }
        else
        {
            if let game = self.game as? Game,
               let traits = self.controllerView.controllerSkinTraits,
               let firstActiveController,
               let _ = Settings.preferredControllerSkin(for: game, traits: traits, forExternalController: true)
            {
                self.controllerView.isHidden = false
                self.controllerView.playerIndex = firstActiveController.playerIndex // Give Controller View same playerIndex as first active connected controller if using external controller skin
            }
            else if let game = self.game,
                    let traits = self.controllerView.controllerSkinTraits,
                    let controllerSkin = DeltaCore.ControllerSkin.standardControllerSkin(for: game.type),
                    controllerSkin.hasTouchScreen(for: traits)
            {
                self.controllerView.isHidden = false
                self.controllerView.playerIndex = 0
            }
            else
            {
                self.controllerView.isHidden = true
                self.controllerView.playerIndex = nil
            }
        }
        
        if self.shouldShowVirtualController
        {
            self.virtualControllerView.playerIndex = Settings.localControllerPlayerIndex ?? 0
            self.virtualControllerView.isHidden = false
            self.virtualControllerView.alpha = 1.0
        }
        else
        {
            self.virtualControllerView.deactivateAllInputs()
            self.virtualControllerView.playerIndex = nil
            self.virtualControllerView.isHidden = true
        }
        
        self.view.setNeedsLayout()
        self.view.layoutIfNeeded()
        
        // Roundabout way of combining arrays to prevent rare runtime crash in + operator :(
        var controllers = [GameController]()
        controllers.append(self.controllerView)
        controllers.append(self.virtualControllerView)
        controllers.append(contentsOf: ExternalGameControllerManager.shared.connectedControllers)
        
        if let emulatorCore = self.emulatorCore, let game = self.game
        {
            for gameController in controllers
            {
                if gameController.playerIndex != nil
                {
                    let inputMapping: GameControllerInputMappingProtocol
                    
                    if let mapping = GameControllerInputMapping.inputMapping(forPlayer: gameController.playerIndex, gameType: game.type, controllerType: gameController.inputType, in: DatabaseManager.shared.viewContext)
                    {
                        inputMapping = mapping
                    }
                    else
                    {
                        inputMapping = DefaultInputMapping(gameController: gameController)
                    }
                    
                    gameController.addReceiver(self, inputMapping: inputMapping)
                    gameController.addReceiver(emulatorCore, inputMapping: inputMapping)
                }
                else
                {
                    gameController.removeReceiver(self)
                    gameController.removeReceiver(emulatorCore)
                }
            }
        }
        
        if self.shouldResetSustainedInputs
        {
            for controller in controllers
            {
                for input in controller.sustainedInputs.keys
                {
                    controller.unsustain(input)
                }
            }
            
            self.shouldResetSustainedInputs = false
        }
        
        self.controllerView.isButtonHapticFeedbackEnabled = Settings.isButtonHapticFeedbackEnabled
        self.controllerView.isThumbstickHapticFeedbackEnabled = Settings.isThumbstickHapticFeedbackEnabled
        self.virtualControllerView.isHapticFeedbackEnabled = Settings.isButtonHapticFeedbackEnabled
        
        self.updateVirtualControlsToggleButton()
        self.updateControllerSkin()
    }
    
    func updateControllerSkin()
    {
        guard let game = self.game as? Game, let window = self.view.window else { return }
        
        let traits = DeltaCore.ControllerSkin.Traits.defaults(for: window)
        let isExternalControllerConnected = ExternalGameControllerManager.shared.connectedControllers.contains(where: { $0.playerIndex != nil })
        
        if Settings.localControllerPlayerIndex != nil && !self.isFullScreen
        {
            // If there is both a local player and a connected controller with a controller skin, we prioritize local player's skin.
            // Even if the skin doesn't exist, we'll fall back to standard skin for local player.
            let controllerSkin = Settings.preferredControllerSkin(for: game, traits: traits, forExternalController: false) // Explicitly load non-external controller skin.
            self.controllerView.controllerSkin = controllerSkin
        }
        else if isExternalControllerConnected, let externalControllerSkin = Settings.preferredControllerSkin(for: game, traits: traits, forExternalController: true), !self.isFullScreen
        {
            // No local player, but user has selected an external controller skin, so show that instead.
            self.controllerView.controllerSkin = externalControllerSkin
        }
        else if let controllerSkin = DeltaCore.ControllerSkin.standardControllerSkin(for: game.type), controllerSkin.hasTouchScreen(for: traits)
        {
            var touchControllerSkin = TouchControllerSkin(controllerSkin: controllerSkin)
            
            if let scene = UIApplication.shared.externalDisplayScene, self.canUseExternalDisplay(scene)
            {
                // Only show touch screen if this game is on an external display.
                touchControllerSkin.screenPredicate = { $0.isTouchScreen }
            }
            
            if self.view.bounds.width > self.view.bounds.height
            {
                touchControllerSkin.screenLayoutAxis = .horizontal
            }
            else
            {
                touchControllerSkin.screenLayoutAxis = .vertical
            }
            
            self.controllerView.controllerSkin = touchControllerSkin
        }
        else
        {
            // TODO: Add this back once we've adopted modern keyboard input handling.
            // Until then, setting controllerSkin to nil breaks our legacy keyboard handling.
            // self.controllerView.controllerSkin = nil
        }
        
        self.updateExternalDisplay()
        
        if let pauseViewController
        {
            if let traits = self.controllerView.controllerSkinTraits, let menuInsets = self.controllerView.controllerSkin?.menuInsets(for: traits)
            {
                pauseViewController.menuInsets = menuInsets
            }
            else
            {
                pauseViewController.menuInsets = .zero
            }
        }
        
        // Reapply the saved offset for the current orientation, or reset it when controls are present.
        if self.repositionAnchor == nil
        {
            let distance = self.canRepositionGameScreen ? UserDefaults.standard.gameScreenOffset(for: traits) : 0
            
            switch traits.orientation
            {
            case .portrait: self.gameScreenOffset = CGPoint(x: 0, y: distance)
            case .landscape: self.gameScreenOffset = CGPoint(x: distance, y: 0)
            }
        }

        self.view.setNeedsLayout()
    }
    
    func updateGameViews()
    {
        if self.isContinuingHandoff
        {
            // Continuing from Handoff which may take a while, so hide all views.
            for gameView in self.gameViews
            {
                gameView.isEnabled = false
                gameView.isHidden = true
            }
        }
        else if let scene = UIApplication.shared.externalDisplayScene, self.canUseExternalDisplay(scene)
        {
            // AirPlaying, hide all (non-touch) screens.
            
            if let traits = self.controllerView.controllerSkinTraits,
               let supportedTraits = self.controllerView.controllerSkin?.supportedTraits(for: traits),
               let screens = self.controllerView.controllerSkin?.screens(for: supportedTraits)
            {
                for (screen, gameView) in zip(screens, self.gameViews)
                {
                    gameView.isEnabled = screen.isTouchScreen
                    
                    if gameView == self.gameView && !(screen.isTouchScreen && Settings.features.dsAirPlay.topScreenOnly)
                    {
                        // Always show AirPlay indicator on self.gameView, unless it is a touch screen AND we're only AirPlaying top screen.
                        gameView.isAirPlaying = true
                        gameView.isHidden = false
                    }
                    else
                    {
                        gameView.isAirPlaying = false
                        gameView.isHidden = !screen.isTouchScreen
                    }
                }
            }
            else
            {
                // Either self.controllerView.controllerSkin is `nil`, or it doesn't support these traits.
                // Most likely this system only has 1 screen, so just hide self.gameView.
                
                self.gameView.isEnabled = false
                self.gameView.isHidden = false
                self.gameView.isAirPlaying = true
            }
        }
        else
        {
            // Not AirPlaying, show all screens.
            
            if let traits = self.controllerView.controllerSkinTraits,
               let supportedTraits = self.controllerView.controllerSkin?.supportedTraits(for: traits),
               let screens = self.controllerView.controllerSkin?.screens(for: supportedTraits),
               ExperimentalFeatures.shared.reverseScreens.isEnabled
            {
                for (screen, gameView) in zip(screens, self.gameViews)
                {
                    gameView.isAirPlaying = false
                    
                    if let outputFrame = screen.outputFrame, outputFrame.isEmpty
                    {
                        // Frame is empty, so always disable it,
                        gameView.isEnabled = false
                        gameView.isHidden = true
                    }
                    else
                    {
                        gameView.isEnabled = true
                        gameView.isHidden = false
                    }
                }
            }
            else
            {
                for gameView in self.gameViews
                {
                    gameView.isEnabled = true
                    gameView.isHidden = false
                    gameView.isAirPlaying = false
                }
            }
        }
        
        // DeltaCore resets game view filters when updating game views, so re-apply custom filters.
        self.updateCustomFilters()
    }
}

//MARK: - Game Saves -
/// Game Saves
private extension GameViewController
{
    func updateGameSave()
    {
        guard let game = self.game as? Game else { return }
        
        DatabaseManager.shared.performBackgroundTask { (context) in
            do
            {
                let game = context.object(with: game.objectID) as! Game
                
                let hash = try RSTHasher.sha1HashOfFile(at: game.gameSaveURL)
                let previousHash = game.gameSave?.sha1
                
                guard hash != previousHash else { return }
                
                if let gameSave = game.gameSave
                {
                    gameSave.modifiedDate = Date()
                    gameSave.sha1 = hash
                }
                else
                {
                    let gameSave = GameSave(context: context)
                    gameSave.identifier = game.identifier
                    gameSave.sha1 = hash
                    
                    game.gameSave = gameSave
                }
                
                try context.save()
                
                if ExperimentalFeatures.shared.toastNotifications.gameSaveEnabled
                {
                    self.presentExperimentalToastView(NSLocalizedString("Game Data Saved", comment: ""))
                }
            }
            catch CocoaError.fileNoSuchFile
            {
                // Ignore
            }
            catch
            {
                print("Error updating game save.", error)
            }
        }
    }
}

//MARK: - Save States -
/// Save States
extension GameViewController: SaveStatesViewControllerDelegate
{
    private func updateAutoSaveState()
    {
        // Ensures game is non-nil and also a Game subclass
        guard let game = self.game as? Game else { return }
                
        guard let emulatorCore = self.emulatorCore, emulatorCore.state != .stopped, !emulatorCore.isWirelessMultiplayerActive && !self.isEventActive else { return }
        
        // If pausedSaveState exists and has already been saved, don't update auto save state
        // This prevents us from filling our auto save state slots with the same save state
        let savedPausedSaveState = self.pausedSaveState?.isSaved ?? false
        guard !savedPausedSaveState else { return }
        
        self.pausedSaveState?.isSaved = true
        
        // Must be done synchronously
        let backgroundContext = DatabaseManager.shared.newBackgroundContext()
        backgroundContext.performAndWait {
            
            let game = backgroundContext.object(with: game.objectID) as! Game
            
            let fetchRequest = SaveState.fetchRequest(for: game, type: .auto)
            fetchRequest.sortDescriptors = [NSSortDescriptor(key: #keyPath(SaveState.creationDate), ascending: true)]
            
            do
            {
                let saveStates = try fetchRequest.execute()
                
                if let saveState = saveStates.first, saveStates.count >= 2
                {
                    // If there are two or more auto save states, update the oldest one
                    self.update(saveState, with: self.pausedSaveState)
                    
                    // Tiny hack: SaveStatesViewController sorts save states by creation date, so we update the creation date too
                    // Simpler than deleting old save states ¯\_(ツ)_/¯
                    saveState.creationDate = saveState.modifiedDate
                }
                else
                {
                    // Otherwise, create a new one
                    let saveState = SaveState.insertIntoManagedObjectContext(backgroundContext)
                    saveState.type = .auto
                    saveState.game = game
                    
                    self.update(saveState, with: self.pausedSaveState)
                }
            }
            catch
            {
                print(error)
            }

            backgroundContext.saveWithErrorLogging()
        }
    }
    
    private func update(_ saveState: SaveState, with replacementSaveState: SaveStateProtocol? = nil)
    {
        let isRunning = (self.emulatorCore?.state == .running)
        
        if isRunning
        {
            self.pauseEmulation()
        }
        
        if let replacementSaveState = replacementSaveState
        {
            do
            {
                if FileManager.default.fileExists(atPath: saveState.fileURL.path)
                {
                    // Don't use replaceItem(), since that removes the original file as well
                    try FileManager.default.removeItem(at: saveState.fileURL)
                }
                
                try FileManager.default.copyItem(at: replacementSaveState.fileURL, to: saveState.fileURL)
            }
            catch
            {
                print(error)
            }
        }
        else
        {
            self.emulatorCore?.saveSaveState(to: saveState.fileURL)
        }
        
        if let snapshot = self.emulatorCore?.videoManager.snapshot(), let data = snapshot.pngData()
        {
            do
            {
                try data.write(to: saveState.imageFileURL, options: [.atomicWrite])
            }
            catch
            {
                print(error)
            }
        }
        
        saveState.modifiedDate = Date()
        saveState.coreIdentifier = self.emulatorCore?.deltaCore.identifier
        saveState.coreVersion = self.emulatorCore?.deltaCore.version
        
        if ExperimentalFeatures.shared.toastNotifications.stateSaveEnabled,
           saveState.type != .auto
        {
            self.presentExperimentalToastView(NSLocalizedString("Saved Save State", comment: ""))
        }
        
        if isRunning
        {
            self.resumeEmulation()
        }
    }
    
    private func load(_ saveState: SaveStateProtocol)
    {
        let isRunning = (self.emulatorCore?.state == .running)
        
        if isRunning
        {
            self.pauseEmulation()
        }
        
        // If we're loading the auto save state, we need to create a temporary copy of saveState.
        // Then, we update the auto save state, but load our copy so everything works out.
        var temporarySaveState: SaveStateProtocol? = nil
        
        if let autoSaveState = saveState as? SaveState, autoSaveState.type == .auto
        {
            let temporaryURL = FileManager.default.uniqueTemporaryURL()
            
            do
            {
                try FileManager.default.moveItem(at: saveState.fileURL, to: temporaryURL)
                temporarySaveState = DeltaCore.SaveState(fileURL: temporaryURL, gameType: saveState.gameType)
            }
            catch
            {
                print(error)
            }
        }
        
        self.updateAutoSaveState()
        
        do
        {
            if let temporarySaveState = temporarySaveState
            {
                try self.emulatorCore?.load(temporarySaveState)
                try FileManager.default.removeItem(at: temporarySaveState.fileURL)
            }
            else
            {
                try self.emulatorCore?.load(saveState)
            }
            
            if ExperimentalFeatures.shared.toastNotifications.stateLoadEnabled
            {
                self.presentExperimentalToastView(NSLocalizedString("Loaded Save State", comment: ""))
            }
        }
        catch EmulatorCore.SaveStateError.doesNotExist
        {
            print("Save State does not exist.")
        }
        catch let error as NSError
        {
            print(error)
        }
        
        self.achievementsTracker?.reset()
        
        if isRunning
        {
            self.resumeEmulation()
        }
    }
    
    //MARK: - SaveStatesViewControllerDelegate
    
    func saveStatesViewController(_ saveStatesViewController: SaveStatesViewController, updateSaveState saveState: SaveState)
    {
        let updatingExistingSaveState = FileManager.default.fileExists(atPath: saveState.fileURL.path)
        
        self.update(saveState)
        
        // Dismiss if updating an existing save state.
        // If creating a new one, don't dismiss.
        if updatingExistingSaveState
        {
            self.pauseViewController?.dismiss()
        }
    }
    
    func saveStatesViewController(_ saveStatesViewController: SaveStatesViewController, loadSaveState saveState: SaveStateProtocol)
    {
        self._isLoadingSaveState = true
        
        self.load(saveState)
        
        self.pauseViewController?.dismiss()
    }
}

//MARK: - Cheats -
/// Cheats
extension GameViewController: CheatsViewControllerDelegate
{
    func cheatsViewController(_ cheatsViewController: CheatsViewController, activateCheat cheat: Cheat)
    {
        self.emulatorCore?.activateCheatWithErrorLogging(cheat)
    }
    
    func cheatsViewController(_ cheatsViewController: CheatsViewController, deactivateCheat cheat: Cheat)
    {
        self.emulatorCore?.deactivate(cheat)
    }
}

//MARK: - Events -

extension GameViewController
{
    func activateEvent(_ event: Event)
    {
        do
        {
            guard let emulatorCore, let game = self.game as? Game, let eventGame = game.eventGame, let emulatorBridge = emulatorCore.deltaCore.emulatorBridge as? GBAEmulatorBridge else { throw EventError.unsupportedGame }
            
            if let minVersion = event.minVersion
            {
                guard let buildVersion = Bundle.main.object(forInfoDictionaryKey: kCFBundleVersionKey as String) as? String, buildVersion >= minVersion else {
                    throw EventError.deltaVersionNotSupported
                }
            }
            
            let eventURL = DatabaseManager.eventDirectoryURL(for: event)
            
            switch emulatorCore.state
            {
            case .running:
                emulatorCore.pause()
                emulatorCore.save()
                
            case .paused:
                emulatorCore.save()
                
            case .stopped:
                // Not running, do nothing.
                break
            }
            
            self.updateAutoSaveState()
            
            // Stop emulation so we can load new patched ROM with same save file.
            emulatorCore.stop()
            
            // Back up save file
            let gameSaveURL = game.gameSaveURL
            if FileManager.default.fileExists(atPath: gameSaveURL.path(percentEncoded: false))
            {
                do
                {
                    let backupURL = eventURL.appending(path: gameSaveURL.lastPathComponent)
                    
                    // We only want to back up save file once, in case they accidentally run it again, so shouldReplace = false
                    try FileManager.default.copyItem(at: gameSaveURL, to: backupURL, shouldReplace: false)
                }
                catch
                {
                    // Backing up save file is a convenience, so don't fail operation overall if it fails
                    Logger.main.error("Failed to back up save file for game \(game.name, privacy: .public) for event \(event.id). \(error.localizedDescription, privacy: .public)")
                }
            }
            
            // Create temporary copy of patch with same filename as Game so it is loaded automatically by the core.
            let patchURL = try EventManager.patchURL(for: event)
            let gamePatchURL = patchURL.deletingLastPathComponent().appendingPathComponent(game.filename).deletingPathExtension().appendingPathExtension(patchURL.pathExtension)
            try FileManager.default.copyItem(at: patchURL, to: gamePatchURL, shouldReplace: true)
            
            self.activeEvent = event
            
            emulatorBridge.patchesDirectoryURL = eventURL
            
            // DON'T reset emulation by re-assigning self.game, which could cause infinite loop.
            // It will be reset automatically when we return to game.
            // self.game = game
        }
        catch
        {
            func presentAlert()
            {
                let alertController = UIAlertController(title: String(localized: "Unable to Start DLC"), message: error.localizedDescription, preferredStyle: .alert)
                alertController.addAction(.ok)
                self.present(alertController, animated: true)
            }
            
            DispatchQueue.main.async {
                if let transitionCoordinator = self.transitionCoordinator
                {
                    transitionCoordinator.animate(alongsideTransition: nil) { (context) in
                        presentAlert()
                    }
                }
                else
                {
                    presentAlert()
                }
            }
        }
    }
    
    private func stopEvent()
    {
        func stop()
        {
            self.activeEvent = nil
            
            guard let emulatorCore, let emulatorBridge = self.emulatorCore?.deltaCore.emulatorBridge as? GBAEmulatorBridge else { return }
                    
            switch emulatorCore.state
            {
            case .running:
                emulatorCore.pause()
                emulatorCore.save()
                
            case .paused:
                emulatorCore.save()
                
            case .stopped:
                // Not running, do nothing.
                break
            }
            
            // Stop emulation so we can reset to vanilla ROM.
            emulatorCore.stop()
            
            emulatorBridge.patchesDirectoryURL = nil
            
            self.pauseViewController?.dismiss()
        }
        
        let alertController = UIAlertController(title: String(localized: "Are you sure you'd like to stop this DLC?"), message: String(localized: "Any unsaved changes will be lost."), preferredStyle: .alert)
        alertController.addAction(.cancel)
        alertController.addAction(UIAlertAction(title: String(localized: "Stop DLC"), style: .destructive) { _ in
            stop()
        })
        
        let presentingViewController = self.pauseViewController ?? self
        presentingViewController.present(alertController, animated: true, completion: nil)
    }
}

//MARK: - Audio -
/// Audio
private extension GameViewController
{
    func updateAudio()
    {
        self.emulatorCore?.audioManager.respectsSilentMode = Settings.respectSilentMode
        self.emulatorCore?.audioManager.mixesWithOtherAudio = Settings.mixWithOtherAudio
        self.emulatorCore?.audioManager.pausesOtherAudio = Settings.pauseOtherAudio
    }
}

private extension GameViewController
{
    var shouldAllowVirtualController: Bool {
        guard ExperimentalFeatures.shared.fullScreenVirtualControls.isEnabled else { return false }
        guard self.isFullScreen, self.game?.type == .ds, !self.isContinuingHandoff else { return false }
        guard Settings.localControllerPlayerIndex != nil else { return false }
        
        let isExternalControllerConnected = ExternalGameControllerManager.shared.connectedControllers.contains(where: { $0.playerIndex != nil })
        return !isExternalControllerConnected
    }
    
    var shouldShowVirtualController: Bool {
        return self.shouldAllowVirtualController && !self.isVirtualControllerHidden
    }
    
    func enterFullScreen()
    {
        guard !self.isFullScreen else { return }
        self.isFullScreen = true
        self.isVirtualControllerHidden = false
        
        self.updateControllers()
        self.showFullScreenButton()
    }
    
    func exitFullScreen()
    {
        guard self.isFullScreen else { return }
        self.isFullScreen = false
        self.isVirtualControllerHidden = false
        
        self.hideFullScreenButton()
        self.updateControllers()
    }
    
    func toggleVirtualControls()
    {
        guard self.shouldAllowVirtualController else { return }
        
        self.isVirtualControllerHidden.toggle()
        self.updateVirtualControlsToggleButton()
        self.showFullScreenButton()
        
        if self.shouldShowVirtualController
        {
            self.updateControllers()
            self.virtualControllerView.alpha = 0.0
            
            UIView.animate(withDuration: 0.2) {
                self.virtualControllerView.alpha = 1.0
            }
        }
        else
        {
            self.virtualControllerView.deactivateAllInputs()
            
            UIView.animate(withDuration: 0.2, animations: {
                self.virtualControllerView.alpha = 0.0
            }) { _ in
                self.updateControllers()
            }
        }
    }
    
    func updateVirtualControlsToggleButton()
    {
        guard self.isViewLoaded else { return }
        
        let allowVirtualControls = self.shouldAllowVirtualController
        self.virtualControlsToggleButton.isHidden = !allowVirtualControls
        
        // Center the full-screen toolbar when virtual controls are active so it does not overlap L/R shoulder buttons;
        // otherwise keep the original leading alignment so disabled behavior is unchanged.
        if allowVirtualControls
        {
            self.fullScreenControlsLeadingConstraint.isActive = false
            self.fullScreenControlsCenterXConstraint.isActive = true
        }
        else
        {
            self.fullScreenControlsCenterXConstraint.isActive = false
            self.fullScreenControlsLeadingConstraint.isActive = true
        }
        
        var configuration = self.virtualControlsToggleButton.configuration
        let symbolConfig = UIImage.SymbolConfiguration(scale: .large)
        
        if self.isVirtualControllerHidden
        {
            configuration?.image = UIImage(named: "gamecontroller.slash")?.withConfiguration(symbolConfig)
                ?? UIImage(systemName: "gamecontroller", withConfiguration: symbolConfig)
            self.virtualControlsToggleButton.accessibilityLabel = NSLocalizedString("Show Virtual Controls", comment: "")
        }
        else
        {
            configuration?.image = UIImage(systemName: "gamecontroller.fill", withConfiguration: symbolConfig)
            self.virtualControlsToggleButton.accessibilityLabel = NSLocalizedString("Hide Virtual Controls", comment: "")
        }
        
        self.virtualControlsToggleButton.configuration = configuration
    }
    
    func showFullScreenButton()
    {
        self.fullScreenButtonTimer?.invalidate()
        self.updateVirtualControlsToggleButton()
                
        let animator = UIViewPropertyAnimator(springTimingParameters: UISpringTimingParameters())
        animator.addAnimations {
            self.fullScreenControlsStackView.alpha = 1.0
        }
        animator.startAnimation()
        
        self.fullScreenButtonTimer = Timer.scheduledTimer(withTimeInterval: 4.0, repeats: false) { [weak self] _ in
            self?.hideFullScreenButton()
        }
    }
    
    func hideFullScreenButton()
    {
        self.fullScreenButtonTimer?.invalidate()
        
        let animator = UIViewPropertyAnimator(springTimingParameters: UISpringTimingParameters())
        animator.addAnimations {
            self.fullScreenControlsStackView.alpha = 0.0
        }
        animator.startAnimation()
    }
}

//MARK: - Sustain Buttons -
private extension GameViewController
{
    func showSustainButtonView()
    {
        guard let gameController = self.pausingGameController else { return }
        
        self.isSelectingSustainedButtons = true
        
        let sustainInputsMapping = SustainInputsMapping(gameController: gameController)
        gameController.addReceiver(self, inputMapping: sustainInputsMapping)
        
        let blurEffect = self.sustainButtonsBlurView.effect
        self.sustainButtonsBlurView.effect = nil
        
        self.sustainButtonsContentView.isHidden = false
        
        UIView.animate(withDuration: 0.4) {
            self.sustainButtonsBlurView.effect = blurEffect
            self.sustainButtonsBackgroundView.alpha = 1.0
        } completion: { _ in
            self.controllerView.becomeFirstResponder()
        }
    }
    
    func hideSustainButtonView()
    {
        guard let gameController = self.pausingGameController else { return }
        
        self.isSelectingSustainedButtons = false
        
        self.updateControllers()
        self.sustainInputsMapping = nil
        
        // Activate all sustained inputs, since they will now be mapped to game inputs.
        for (input, value) in self.inputsToSustain
        {
            gameController.sustain(input, value: value)
        }
        
        let blurEffect = self.sustainButtonsBlurView.effect
        
        UIView.animate(withDuration: 0.4, animations: {
            self.sustainButtonsBlurView.effect = nil
            self.sustainButtonsBackgroundView.alpha = 0.0
        }) { (finished) in
            self.sustainButtonsContentView.isHidden = true
            self.sustainButtonsBlurView.effect = blurEffect
        }
        
        self.inputsToSustain = [:]
    }
}

//MARK: - Cover -
/// Cover
@available(iOS 27.1, *)
private extension GameViewController
{
    struct LidMapping: GameControllerInputMappingProtocol
    {
        var name: String { "" }
        var gameControllerInputType: GameControllerInputType { .standard }
        
        func input(forControllerInput controllerInput: Input) -> Input?
        {
            // Map StandardGameControllerInput.r3 to DS lid input
            guard let standardInput = controllerInput as? StandardGameControllerInput, standardInput == .r3 else { return nil }
            return MelonDSGameInput.lid
        }
    }
    
    func hingeDidClose()
    {
        // Closed device, similar to closing a Nintendo DS.
        
        guard let emulatorCore else { return }
        
        self.showCover()
        
        if emulatorCore.game.type == .ds, emulatorCore.state == .running
        {
            // Activate DS `lid` input
            Logger.main.info("Device is closed, activating `lid` input.")
            
            LocalDeviceController.shared.addReceiver(emulatorCore, inputMapping: LidMapping())
            LocalDeviceController.shared.activate(StandardGameControllerInput.r3) // We map R3 to lid input above
            LocalDeviceController.shared.removeReceiver(emulatorCore)
        }
        
        // We pause emulation from coverWillWillShowCover(_:) to make sure we only pause if cover is actually shown.
        // self.pauseEmulation()
    }
    
    func hingeDidOpen()
    {
        // Opened device, similar to opening a Nintendo DS.
        
        self.hideCover()
        
        if let emulatorCore, emulatorCore.game.type == .ds
        {
            // Deactivate DS `lid` input
            Logger.main.info("Device is open, deactivating `lid` input.")
            
            LocalDeviceController.shared.addReceiver(emulatorCore, inputMapping: LidMapping())
            LocalDeviceController.shared.deactivate(StandardGameControllerInput.r3) // We map R3 to lid input above
            LocalDeviceController.shared.removeReceiver(emulatorCore)
        }
        
        self.resumeEmulation()
    }
    
    func showCover()
    {
        guard let game, !self.isShowingCover, Settings.showCoverSkins else { return }
        
        let traits = DeltaCore.ControllerSkin.Traits(device: .iphone, displayType: .cover, orientation: .landscape)
        
        let controllerSkin: any ControllerSkinProtocol
        
        if let skin = self.controllerView.controllerSkin, skin.supports(traits)
        {
            // The current skin supports cover skins, so use it.
            controllerSkin = skin
        }
        else if let standardSkin = DeltaCore.ControllerSkin.standardControllerSkin(for: game.type), standardSkin.supports(traits)
        {
            // The standard skin for this system supports cover skins, so use it.
            controllerSkin = standardSkin
        }
        else
        {
            return
        }
        
        self.isShowingCover = true
        
        self.setNeedsUpdateOfSupportedInterfaceOrientations()
        self.parent?.setNeedsUpdateOfSupportedInterfaceOrientations() // LaunchViewController
        
        let coverView = CoverView(controllerSkin: controllerSkin)
        coverView.delegate = self
        self.view.addSubview(coverView)
        
        self.view.layoutIfNeeded()
        
        coverView.showCover(animated: false)
        self.coverView = coverView
    }
    
    func hideCover()
    {
        guard self.isShowingCover else { return }
        self.isShowingCover = false
        
        self.coverView?.removeFromSuperview()
        self.coverView = nil
        
        self.setNeedsUpdateOfSupportedInterfaceOrientations()
        self.parent?.setNeedsUpdateOfSupportedInterfaceOrientations() // LaunchViewController
    }
    
    /// UIHingeInteraction
    func hingeDidUpdate(_ update: UIHingeInteraction.Update)
    {
        guard self.game != nil else { return }
        guard let hinge = update.hinge, hinge.status != .unknown else { return }
        
        guard self.previousHingeStatus != hinge.status else { return }
        self.previousHingeStatus = hinge.status
        
        if hinge.status == .closed
        {
            self.hingeDidClose()
        }
        else
        {
            self.hingeDidOpen()
        }
    }
}

extension GameViewController: CoverViewDelegate
{
    func coverViewWillShowCover(_ coverView: CoverView)
    {
        guard let emulatorCore else { return }
        
        if emulatorCore.game.type == .ds, emulatorCore.state == .running
        {
            // Delay pausing emulation so game can react to `lid` input.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                self.pauseEmulation()
            }
        }
        else
        {
            // Pause emulation immediately, only DS games can react to lid closing/opening.
            self.pauseEmulation()
        }
    }
    
    func coverViewDidHideCover(_ coverView: CoverView)
    {
        guard #available(iOS 27.1, *) else { return }
        
        Logger.main.info("Explicitly dismissed cover skin, treating device as if it's open.")
        
        // Treat explicitly hiding cover as equivalent to opening device.
        self.hingeDidOpen()
    }
}

//MARK: - Action Inputs -
/// Action Inputs
extension GameViewController
{
    @objc func performQuickSaveAction()
    {
        guard let game = self.game as? Game, let emulatorCore, !emulatorCore.isWirelessMultiplayerActive && !self.isEventActive else { return }
        
        let backgroundContext = DatabaseManager.shared.newBackgroundContext()
        backgroundContext.performAndWait {
            
            let game = backgroundContext.object(with: game.objectID) as! Game
            let fetchRequest = SaveState.fetchRequest(for: game, type: .quick)
            
            do
            {
                if let quickSaveState = try fetchRequest.execute().first
                {
                    self.update(quickSaveState)
                }
                else
                {
                    let saveState = SaveState(context: backgroundContext)
                    saveState.type = .quick
                    saveState.game = game
                    
                    self.update(saveState)
                }
            }
            catch
            {
                print(error)
            }
            
            backgroundContext.saveWithErrorLogging()
        }
    }
    
    @objc func performQuickLoadAction()
    {
        guard !self.isHardcoreModeActive else {
            // Disable loading save states when using RetroAchievements and Hardcore Mode
            return
        }
        
        guard let game = self.game as? Game, let emulatorCore, !emulatorCore.isWirelessMultiplayerActive && !self.isEventActive else { return }
        
        let fetchRequest = SaveState.fetchRequest(for: game, type: .quick)
        
        do
        {
            if let quickSaveState = try DatabaseManager.shared.viewContext.fetch(fetchRequest).first
            {
                self.load(quickSaveState)
            }
        }
        catch
        {
            print(error)
        }
    }
    
    func performFastForwardAction(activate: Bool)
    {
        guard let emulatorCore = self.emulatorCore, !emulatorCore.isWirelessMultiplayerActive else { return }
        
        if activate
        {
            // Per-game speed > system-wide per-system speed > maximum supported
            let speed: Double
            if let game = emulatorCore.game as? Game,
               let speedValue = game.settings[.fastForwardSpeed] as? Double
            {
                speed = speedValue
            }
            else if let preferredSpeed = Settings.features.customFastForward[emulatorCore.game.type]
            {
                speed = preferredSpeed.rawValue
            }
            else
            {
                speed = emulatorCore.deltaCore.supportedRates.upperBound
            }

            if speed <= emulatorCore.deltaCore.supportedRates.upperBound || Settings.features.customFastForward.allowUnrestrictedSpeeds
            {
                emulatorCore.rate = speed
            }
            else
            {
                emulatorCore.rate = emulatorCore.deltaCore.supportedRates.upperBound
            }

            if ExperimentalFeatures.shared.toastNotifications.fastForwardEnabled
            {
                self.presentExperimentalToastView(NSLocalizedString("Fast Forward Enabled", comment: ""))
            }
        }
        else
        {
            emulatorCore.rate = emulatorCore.deltaCore.supportedRates.lowerBound

            if ExperimentalFeatures.shared.toastNotifications.fastForwardEnabled
            {
                self.presentExperimentalToastView(NSLocalizedString("Fast Forward Disabled", comment: ""))
            }
        }
    }
    
    func performScreenshotAction()
    {
        guard let emulatorCore, let snapshot = emulatorCore.videoManager.snapshot() else { return }
        
        let minEdge = min(emulatorCore.videoManager.videoFormat.dimensions.width, emulatorCore.videoManager.videoFormat.dimensions.height)
        
        let imageScale: Double
        if minEdge >= 1080
        {
            // Screenshot is already at or above 1080p, so no need to scale it.
            imageScale = 1
        }
        else
        {
            // Determine integer scaling to ensure we reach 1080p.
            imageScale = (1080.0 / minEdge).rounded(.up)
        }
        
        let imageSize = CGSize(width: snapshot.size.width * imageScale, height: snapshot.size.height * imageScale)
        
        let screenshotData: Data
        if imageScale == 1, let data = snapshot.pngData()
        {
            // No need to redraw image because it's already the correct size.
            screenshotData = data
        }
        else
        {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            
            let renderer = UIGraphicsImageRenderer(size: imageSize, format: format)
            screenshotData = renderer.pngData { (context) in
                context.cgContext.interpolationQuality = .none
                snapshot.draw(in: CGRect(origin: .zero, size: imageSize))
            }
        }
        
        Task<Void, Never>(priority: .userInitiated) {
            do
            {
                try await PHPhotoLibrary.requestAuthorizationIfNeeded()
                try await PHPhotoLibrary.shared().saveScreenshotData(screenshotData)
                
                let toastView = RSTToastView(text: NSLocalizedString("Saved screenshot to Photos", comment: ""), detailText: nil)
                self.show(toastView, in: self.view.window)
            }
            catch
            {
                let toastView = RSTToastView(text: NSLocalizedString("Unable to Save Screenshot", comment: ""), detailText: error.localizedDescription)
                self.show(toastView, in: self.view.window)
            }
            
            self.pauseViewController?.screenshotItem?.isSelected = false
        }
    }
    
    func performReverseScreensAction()
    {
        guard let controllerSkin = self.controllerView.controllerSkin as? ControllerSkin else { return }
        controllerSkin.isReversingScreens.toggle()
        
        self.updateControllerSkin()
    }
}

private extension GameViewController
{
    // iOS 27+: Each game window registers its own scene accessory, so only use the external display scene presented for this window.
    // accessoryIdentifier is nil before iOS 27, where all game windows share a single external display scene.
    func canUseExternalDisplay(_ scene: ExternalDisplayScene) -> Bool
    {
        return scene.accessoryIdentifier == nil || scene.accessoryIdentifier == self.externalDisplayIdentifier
    }
    
    func connectExternalDisplay(for scene: ExternalDisplayScene)
    {
        guard self.canUseExternalDisplay(scene) else { return }
        
        // hasKeyboardFocus is false when enabling AirPlay via Control Center, so can't rely on that.
        // guard let windowScene = self.view.window?.windowScene, windowScene.hasKeyboardFocus else { return }
        
        // We need to receive gameViewController(_:didUpdateGameViews:) callback.
        scene.gameViewController.delegate = self
                
        self.updateControllerSkin()
        
        // Implicitly called from updateControllerSkin()
        // self.updateExternalDisplay()
        
        self.updateGameViews()
    }
    
    func updateExternalDisplay()
    {
        guard let scene = UIApplication.shared.externalDisplayScene, scene.gameViewController.delegate === self else { return }
        
        if scene.game?.fileURL != self.game?.fileURL
        {
            scene.game = self.game
        }
        
        var controllerSkin: ControllerSkinProtocol?
        
        if let game = self.game, let system = System(gameType: game.type), let traits = scene.gameViewController.controllerView.controllerSkinTraits
        {
            //TODO: Support per-game AirPlay skins
            if let preferredControllerSkin = Settings.preferredControllerSkin(for: system, traits: traits, forExternalController: false), preferredControllerSkin.supports(traits)
            {
                // Use preferredControllerSkin directly.
                controllerSkin = preferredControllerSkin
            }
            else if let standardSkin = DeltaCore.ControllerSkin.standardControllerSkin(for: game.type), standardSkin.supports(traits)
            {
                if standardSkin.hasTouchScreen(for: traits)
                {
                    // Only use TouchControllerSkin for standard controller skins with touch screens.
                    
                    var touchControllerSkin = DeltaCore.TouchControllerSkin(controllerSkin: standardSkin)
                    touchControllerSkin.screenLayoutAxis = Settings.features.dsAirPlay.layoutAxis

                    if Settings.features.dsAirPlay.topScreenOnly
                    {
                        touchControllerSkin.screenPredicate = { !$0.isTouchScreen }
                    }

                    controllerSkin = touchControllerSkin
                }
                else
                {
                    controllerSkin = standardSkin
                }
            }
        }
        
        scene.gameViewController.controllerView.controllerSkin = controllerSkin
        
        // Implicitly called when assigning controllerSkin.
        // self.updateExternalDisplayGameViews()
    }
    
    func updateExternalDisplayGameViews()
    {
        guard let scene = UIApplication.shared.externalDisplayScene, let emulatorCore = self.emulatorCore, scene.gameViewController.delegate === self else { return }
        
        for gameView in scene.gameViewController.gameViews
        {
            emulatorCore.add(gameView)
            gameView.exclusiveVideoManager = emulatorCore.videoManager
            
            // GameView must layout subviews after resetting EAGLContext before it can render frames.
            // Fixes external display screen sometimes not updating when switching back to paused game.
            gameView.setNeedsLayout()
            gameView.layoutIfNeeded()
        }
        
        // DeltaCore resets game view filters when updating game views, so re-apply custom filters.
        self.updateCustomFilters()
    }
    
    func disconnectExternalDisplay(for scene: ExternalDisplayScene)
    {
        if scene.gameViewController.delegate === self
        {
            scene.gameViewController.delegate = nil
        }
        
        for gameView in scene.gameViewController.gameViews
        {
            self.emulatorCore?.remove(gameView)
        }
        
        self.updateControllerSkin() // Reset TouchControllerSkin + GameViews
        self.updateGameViews() // Ensure we re-enable GameView and hide AirPlay message.
    }
}

//MARK: - GameViewControllerDelegate -
/// GameViewControllerDelegate
extension GameViewController: GameViewControllerDelegate
{
    func gameViewController(_ gameViewController: DeltaCore.GameViewController, handleMenuInputFrom gameController: GameController)
    {
        guard gameViewController == self else { return }
        
        guard !self.ignoreNextMenuInput else {
            self.ignoreNextMenuInput = false
            return
        }
        
        if let pausingGameController = self.pausingGameController
        {
            guard pausingGameController == gameController else { return }
        }
        
        if self.isSelectingSustainedButtons
        {
            self.hideSustainButtonView()
        }
        
        if let pauseViewController = self.pauseViewController, !self.isSelectingSustainedButtons
        {
            pauseViewController.dismiss()
        }
        else if self.presentedViewController == nil
        {
            self.pauseEmulation()
            self.controllerView.resignFirstResponder()
            
            self.performSegue(withIdentifier: "pause", sender: gameController)
        }
    }
    
    func gameViewControllerShouldPauseEmulation(_ gameViewController: DeltaCore.GameViewController) -> Bool
    {
        guard gameViewController == self else { return true }
        
        if let emulatorCore, emulatorCore.isWirelessMultiplayerActive
        {
            // Disable pausing game when wireless multiplayer is active.
            return false
        }
        
        return true
    }
    
    func gameViewControllerShouldResumeEmulation(_ gameViewController: DeltaCore.GameViewController) -> Bool
    {
        guard gameViewController == self else { return false }
        guard !self.isContinuingHandoff else { return false }
        guard !self.isPreparingAchievements else { return false }
        guard !self.isShowingCover else { return false }
        
        var result = false
        
        rst_dispatch_sync_on_main_thread {
            result = (self.presentedViewController == nil || self.presentedViewController?.isDisappearing == true) && !self.isSelectingSustainedButtons && self.view.window != nil
        }
        
        return result
    }
    
    func gameViewController(_ gameViewController: DeltaCore.GameViewController, didUpdateGameViews gameViews: [GameView])
    {
        // gameViewController could be `self` or ExternalDisplayScene.gameViewController.
        
        if gameViewController == self
        {
            self.updateGameViews()
        }
        else
        {
            self.updateExternalDisplayGameViews()
        }
    }
    
    func gameViewController(_ gameViewController: DeltaCore.GameViewController, optionsFor game: GameProtocol) -> [EmulatorCore.Option: Any]
    {
        if let game = game as? Game, game.type == .n64
        {
            if let useOpenGLES2 = game.settings[.openGLES2] as? Bool, useOpenGLES2
            {
                return [.openGLES2: true]
            }
            else
            {
                return [:]
            }
        }
        else
        {
            var options: [EmulatorCore.Option: Any] = [.metal: ExperimentalFeatures.shared.metal.isEnabled]
            
            if #available(iOS 18, macOS 15, *), ProcessInfo.processInfo.isiOSAppOnMac
            {
                // macOS 15 Sequoia no longer supports rendering bitmap CIImages with OpenGL ES,
                // so always render with Metal.
                options[.metal] = true
            }
            
            return options
        }
    }
}

//MARK: - Gestures -
/// Gestures
extension GameViewController
{
    private func makeMenuButtonGestureRecognizers() -> Set<UIGestureRecognizer>
    {
        var gestureRecognizers = Set<UIGestureRecognizer>()
        
        let fastForwardSwipeGestureRecognizer = UISwipeGestureRecognizer(target: self, action: #selector(GameViewController.handleSwipeGesture(_:)))
        fastForwardSwipeGestureRecognizer.delegate = self
        fastForwardSwipeGestureRecognizer.direction = [.left, .right]
        gestureRecognizers.insert(fastForwardSwipeGestureRecognizer)
        
        let quickLoadGestureRecognizer = UILongPressGestureRecognizer(target: self, action: #selector(GameViewController.handleQuickLoadGesture(_:)))
        quickLoadGestureRecognizer.delegate = self
        quickLoadGestureRecognizer.numberOfTapsRequired = 0
        gestureRecognizers.insert(quickLoadGestureRecognizer)
        
        let quickSaveGestureRecognizer = UITapGestureRecognizer(target: self, action: #selector(GameViewController.handleQuickSaveGesture(_:)))
        quickSaveGestureRecognizer.delegate = self
        quickSaveGestureRecognizer.numberOfTapsRequired = 2
        quickSaveGestureRecognizer.require(toFail: quickLoadGestureRecognizer)
        gestureRecognizers.insert(quickSaveGestureRecognizer)
        
        return gestureRecognizers
    }
    
    override func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool
    {
        guard super.gestureRecognizer(gestureRecognizer, shouldReceive: touch) else { return false }
        
        if gestureRecognizer == self.gameScreenRepositionGestureRecognizer
        {
            guard self.canRepositionGameScreen, !self.isMenuButtonHeldDown else { return false }
            
            if touch.view?.isDescendant(of: self.virtualControllerView) == true || touch.view?.isDescendant(of: self.fullScreenControlsStackView) == true
            {
                return false
            }

            let location = touch.location(in: self.view)

            // Begin only when touching a game screen (but not the DS touch screen).
            let isTouchingGameScreen: Bool
            if let traits = self.controllerView.controllerSkinTraits,
               let screens = self.controllerView.controllerSkin?.screens(for: traits)
            {
                isTouchingGameScreen = zip(screens, self.gameViews).contains { screen, gameView in
                    !screen.isTouchScreen && gameView.frame.contains(location)
                }
            }
            else
            {
                isTouchingGameScreen = self.gameViews.contains { $0.frame.contains(location) }
            }
            
            guard isTouchingGameScreen else { return false }

            self.repositionFeedbackGenerator.prepare()

            return true
        }
        else if gestureRecognizer == self.fullScreenTapGestureRecognizer
        {
            // Only allow full screen tap if we're already in full screen mode.
            guard self.isFullScreen, !self.isMenuButtonHeldDown else { return false }
            
            if touch.view?.isDescendant(of: self.virtualControllerView) == true || touch.view?.isDescendant(of: self.fullScreenControlsStackView) == true
            {
                return false
            }
            
            let location = touch.location(in: self.view)

            // Recognize touch only if NOT inside the DS touch screen.
            let isTouchingTouchScreen: Bool
            if let traits = self.controllerView.controllerSkinTraits,
               let screens = self.controllerView.controllerSkin?.screens(for: traits)
            {
                isTouchingTouchScreen = zip(screens, self.gameViews).contains { screen, gameView in
                    screen.isTouchScreen && gameView.frame.contains(location)
                }
            }
            else
            {
                isTouchingTouchScreen = false
            }
            
            guard !isTouchingTouchScreen else { return false }
        }

        if self.menuButtonGestureRecognizers.contains(gestureRecognizer) || self.menuButtonKeyboardGestureRecognizers.contains(gestureRecognizer)
        {
            let shouldBegin = self.isMenuButtonHeldDown && Settings.isQuickGesturesEnabled
            return shouldBegin
        }
        
        // Default to true, as if this method wasn't overridden.
        return true
    }
    
    @objc private func handleSwipeGesture(_ gestureRecognizer: UISwipeGestureRecognizer)
    {
        guard let emulatorCore = self.emulatorCore else { return }
        
        let isFastForwarding = (emulatorCore.rate != emulatorCore.deltaCore.supportedRates.lowerBound)
        self.performFastForwardAction(activate: !isFastForwarding)
        
        self.ignoreNextMenuInput = true
    }
    
    @objc private func handleQuickSaveGesture(_ gestureRecognizer: UITapGestureRecognizer)
    {
        self.performQuickSaveAction()
        self.ignoreNextMenuInput = true
    }
    
    @objc private func handleQuickLoadGesture(_ gestureRecognizer: UILongPressGestureRecognizer)
    {
        self.performQuickLoadAction()
        self.ignoreNextMenuInput = true
        
        // Cancel gesture to prevent additional callbacks
        gestureRecognizer.isEnabled = false
        gestureRecognizer.isEnabled = true
    }

    @objc private func handleGameScreenRepositionGesture(_ gestureRecognizer: UILongPressGestureRecognizer)
    {
        guard let traits = self.controllerView.controllerSkinTraits else { return }
        let location = gestureRecognizer.location(in: self.view)

        switch gestureRecognizer.state
        {
        case .began:
            self.repositionAnchor = location
            self.showRepositionResetButton()
            
            if #available(iOS 17.5, *)
            {
                self.repositionFeedbackGenerator.impactOccurred(at: location)
            }
            else
            {
                self.repositionFeedbackGenerator.impactOccurred()
            }

        case .changed:
            // Reposition screen through the offset (rather than moving the game view, which the layout would overwrite).
            let distance = self.gameScreenDistance(to: location, for: traits)
            
            switch traits.orientation
            {
            case .portrait: self.gameScreenOffset = CGPoint(x: 0, y: distance)
            case .landscape: self.gameScreenOffset = CGPoint(x: distance, y: 0)
            }
            
            self.view.setNeedsLayout()

        case .ended:
            let distance = self.gameScreenDistance(to: location, for: traits)
            UserDefaults.standard.setGameScreenOffset(distance, for: traits)
            self.repositionAnchor = nil
            self.hideRepositionResetButton(afterDelay: 3.0) // Match the toast auto-dismiss duration.

        case .cancelled, .failed:
            self.repositionAnchor = nil
            self.hideRepositionResetButton(afterDelay: 3.0)

        default: break
        }
    }
    
    @objc private func handleFullScreenTapGesture(_ gestureRecognizer: UITapGestureRecognizer)
    {
        if self.fullScreenControlsStackView.alpha == 0.0
        {
            self.showFullScreenButton()
        }
        else
        {
            self.hideFullScreenButton()
        }
    }
}

private extension GameViewController
{
    // True when on-screen controls are hidden (for DS, via TouchControllerSkin).
    var canRepositionGameScreen: Bool
    {
        return self.controllerView.isHidden || self.controllerView.controllerSkin is TouchControllerSkin
    }

    // Distance the game view has been dragged along its movable axis, clamped within the screen bounds.
    func gameScreenDistance(to location: CGPoint, for traits: DeltaCore.ControllerSkin.Traits) -> CGFloat
    {
        guard let anchor = self.repositionAnchor else { return 0 }

        // Union of all game views (so the clamp accounts for both screens on DS).
        let gameSize = self.gameViews.reduce(CGRect.null) { $0.union($1.frame) }.size
        let screenSize = self.view.bounds.size

        let distance: CGFloat
        let maxDistance: CGFloat
        switch traits.orientation
        {
        case .portrait:
            distance = UserDefaults.standard.gameScreenOffset(for: traits) + (location.y - anchor.y)
            maxDistance = (screenSize.height - gameSize.height) / 2
        case .landscape:
            distance = UserDefaults.standard.gameScreenOffset(for: traits) + (location.x - anchor.x)
            maxDistance = (screenSize.width - gameSize.width) / 2
        }

        return min(max(distance, -maxDistance), maxDistance)
    }

    func resetGameScreenPosition()
    {
        self.hideRepositionResetButton()

        guard let traits = self.controllerView.controllerSkinTraits else { return }

        UserDefaults.standard.setGameScreenOffset(0, for: traits)
        self.repositionAnchor = nil

        self.gameScreenOffset = .zero
        self.view.setNeedsLayout()

        UIView.animate(withDuration: 0.3) {
            self.view.layoutIfNeeded()
        }
    }

    func showRepositionResetButton()
    {
        self.repositionResetButtonTimer?.invalidate()

        self.repositionResetButton.isHidden = false
        UIView.animate(withDuration: 0.2) {
            self.repositionResetButton.alpha = 1.0
        }
    }

    func hideRepositionResetButton(afterDelay delay: TimeInterval = 0)
    {
        self.repositionResetButtonTimer?.invalidate()
        
        self.repositionResetButtonTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            guard let self else { return }
            
            UIView.animate(withDuration: 0.2) {
                self.repositionResetButton.alpha = 0.0
            } completion: { finished in
                if finished
                {
                    self.repositionResetButton.isHidden = true
                }
            }
        }
    }

    func show(_ toastView: RSTToastView, in superview: UIView? = nil, duration: TimeInterval = 3.0)
    {
        let superview = superview ?? self.view!
        
        toastView.textLabel.textAlignment = .center
        toastView.presentationEdge = .top
        toastView.show(in: superview, duration: duration)
    }
    
    func showJITEnabledAlert()
    {
        guard !self.presentedJITAlert, self.presentedViewController == nil, self.game != nil else { return }
        self.presentedJITAlert = true
        
        func presentToastView()
        {
            let detailText: String?
            let duration: TimeInterval
            
            if UserDefaults.standard.jitEnabledAlertCount < 3
            {
                detailText = NSLocalizedString("You can now Fast Forward DS games up to 3x speed.", comment: "")
                duration = 5.0
            }
            else
            {
                detailText = nil
                duration = 2.0
            }
            
            let toastView = RSTToastView(text: NSLocalizedString("JIT Compilation Enabled", comment: ""), detailText: detailText)
            toastView.edgeOffset.vertical = 8
            self.show(toastView, duration: duration)
            
            UserDefaults.standard.jitEnabledAlertCount += 1
        }
        
        DispatchQueue.main.async {
            if let transitionCoordinator = self.transitionCoordinator
            {
                transitionCoordinator.animate(alongsideTransition: nil) { (context) in
                    presentToastView()
                }
            }
            else
            {
                presentToastView()
            }
        }
    }
    
    @available(iOS 15, *)
    func chooseWFCServer()
    {
        let viewController = WFCServersView.makeViewController()
        
        let navigationController = UINavigationController(rootViewController: viewController)
        navigationController.isModalInPresentation = true
        
        func finish()
        {
            if let preferredWFCServer = Settings.preferredWFCServer
            {
                var message = NSLocalizedString("Please restart this game to apply your changes.", comment: "")
                
                if FileManager.default.fileExists(atPath: MelonDSEmulatorBridge.shared.firmwareURL.path)
                {
                    message += "\n\n"
                    message += NSLocalizedString("You may need to also “Erase Nintendo WFC Configuration” in-game.", comment: "")
                }
                
                let alertController = UIAlertController(title: NSLocalizedString("Restart Required", comment: ""), message: message, preferredStyle: .alert)
                alertController.addAction(UIAlertAction(title: NSLocalizedString("Restart", comment: ""), style: .destructive) { _ in
                    if let emulatorBridge = self.emulatorCore?.deltaCore.emulatorBridge as? MelonDSEmulatorBridge
                    {
                        emulatorBridge.wfcDNS = preferredWFCServer
                    }
                    
                    self.emulatorCore?.stop()
                    self.emulatorCore?.start()
                    
                    navigationController.dismiss(animated: true)
                })
                alertController.addAction(UIAlertAction(title: NSLocalizedString("Later", comment: ""), style: .cancel) { _ in
                    self.emulatorCore?.resume()
                    navigationController.dismiss(animated: true)
                })
                
                viewController.present(alertController, animated: true)
            }
            else
            {
                // No changes, so just resume + dismiss navigationController.
                self.emulatorCore?.resume()
                navigationController.dismiss(animated: true)
            }
        }
        
        let doneButton = UIBarButtonItem(systemItem: .done, primaryAction: UIAction { _ in
            finish()
        })
        viewController.navigationItem.rightBarButtonItem = doneButton
        
        self.present(navigationController, animated: true)
    }
}

//MARK: - Handoff -
extension GameViewController: NSUserActivityDelegate
{
    func prepareForHandoff()
    {
        guard !self.isContinuingHandoff else { return }
        self.isContinuingHandoff = true
        
        self.updateControllers()
        self.updateGameViews()
        
        self.handoffPlaceholderView.alpha = 1.0
        self.handoffPlaceholderView.isHidden = false
    }
    
    func finishHandoff()
    {
        guard self.isContinuingHandoff else { return }
        self.isContinuingHandoff = false
        
        self.updateControllers()
        self.updateGameViews()
        
        UIView.animate(withDuration: 0.4) {
            self.handoffPlaceholderView.alpha = 0.0
        } completion: { _ in
            self.handoffPlaceholderView.isHidden = true
        }
    }
    
    func startGameActivity()
    {
        if let userActivity = self.view.window?.windowScene?.userActivity, userActivity.activityType == NSUserActivity.playGameActivityType,
           let gameID = userActivity.userInfo?[NSUserActivity.gameIDKey] as? String, let game = self.game as? Game, game.identifier == gameID
        {
            // There is an existing activity for this game, so make it the current activity.
            userActivity.becomeCurrent()
        }
        else if let game = self.game as? Game
        {
            // No existing activity, or activity is different type, so create new activity.
            
            let userActivity = NSUserActivity(game: game)
            userActivity.delegate = self
            userActivity.isEligibleForHandoff = true
            userActivity.supportsContinuationStreams = true
            userActivity.userInfo?[NSUserActivity.isSaveStateAvailable] = true // Allow transferring save states via Handoff
            userActivity.requiredUserInfoKeys?.insert(NSUserActivity.isSaveStateAvailable)
            userActivity.becomeCurrent()
            self.view.window?.windowScene?.userActivity = userActivity
        }
        else
        {
            // No game, so stop current activity instead.
            self.stopGameActivity()
        }
    }
    
    func pauseGameActivity()
    {
        guard let userActivity = self.view.window?.windowScene?.userActivity, userActivity.activityType == NSUserActivity.playGameActivityType else { return }
        userActivity.resignCurrent()
    }
    
    func stopGameActivity()
    {
        self.pauseGameActivity()
        self.view.window?.windowScene?.userActivity = nil
    }
    
    func userActivity(_ userActivity: NSUserActivity, didReceive inputStream: InputStream, outputStream: OutputStream)
    {
        inputStream.open()
        outputStream.open()
        
        let isRunning = (self.emulatorCore?.state == .running)
        if isRunning
        {
            self.pauseEmulation()
        }
        
        let temporaryURL = FileManager.default.uniqueTemporaryURL()
        self.emulatorCore?.saveSaveState(to: temporaryURL)
        
        Task<Void, Never> {
            do
            {
                if #available(iOS 16, *)
                {
                    // Wait for save state to flush to disk (necessary for N64).
                    try await Task.sleep(for: .seconds(0.5))
                }

                defer {
                    try? FileManager.default.removeItem(at: temporaryURL)
                }
                
                let data = try Data(contentsOf: temporaryURL)
                try await outputStream.send(data)
                
                self.quitEmulation()
            }
            catch
            {
                Logger.main.error("Failed to send save state for Handoff. \(error.localizedDescription, privacy: .public)")
                
                if isRunning
                {
                    self.resumeEmulation()
                }
            }
            
            inputStream.close()
            outputStream.close()
        }
    }
}

//MARK: - RetroAchievements
private extension GameViewController
{
    var isHardcoreModeActive: Bool {
        guard let game = self.game as? Game, AchievementsManager.shared.isAuthenticated,
              game.settings[.retroAchievementsEnabled] as? Bool ?? true, Settings.features.retroAchievements.isHardcoreModeEnabled
        else { return false }
        // Restrict until we know the game has no achievements.
        return self.hasGameAchievements ?? true
    }
    
    func startTrackingAchievements()
    {
        NotificationCenter.default.removeObserver(self, name: AchievementsTracker.didUnlockAchievementNotification, object: self.achievementsTracker)
        
        self.hasGameAchievements = nil // Clear previous game's value
        
        guard let emulatorCore, let game = self.game as? Game, AchievementsManager.shared.isAuthenticated, game.settings[.retroAchievementsEnabled] as? Bool ?? true
        else { return }
        
        self.isPreparingAchievements = true
        
        Task<Void, Never> {
            do
            {
                let tracker = try AchievementsManager.shared.makeTracker(for: emulatorCore)
                let gameInfo = try await tracker.start()
                
                NotificationCenter.default.addObserver(self, selector: #selector(GameViewController.didUnlockAchievement(with:)), name: AchievementsTracker.didUnlockAchievementNotification, object: tracker)
                
                self.achievementsTracker = tracker
                self.hasGameAchievements = tracker.hasAchievementsOrLeaderboards
                
                if #available (iOS 26.0, *)
                {
                    let toastView = AchievementToastView {
                        AchievementGameBanner(game: gameInfo)
                    }
                    toastView.show(in: self.view, duration: 4.0)
                }
            }
            catch let error as AchievementsError where error.errorCode == AchievementsError.unsupportedGame
            {
                // RetroAchievements has no achievements for this game (version), so don't apply hardcore restrictions, but let user know so they can switch games.
                self.hasGameAchievements = false
                Logger.main.info("Not tracking achievements for game \(game.name). \(error.localizedDescription, privacy: .public)")
                
                let toastView = RSTToastView(text: String(localized: "Achievements Unavailable"), detailText: error.message)
                self.show(toastView)
            }
            catch
            {
                Logger.main.error("Failed to start tracking achievements for game \(game.name). \(error.localizedDescription, privacy: .public)")
                
                let toastView = RSTToastView(text: NSLocalizedString("Unable to Track Achievements", comment: ""), detailText: error.localizedDescription)
                self.show(toastView)
            }
            
            self.isPreparingAchievements = false
            
            DispatchQueue.global(qos: .userInitiated).async {
                // Call from non-main thread to avoid potential deadlock.
                self.resumeEmulation()
            }
        }
    }
}

//MARK: - Notifications -
private extension GameViewController
{
    @objc func didEnterBackground(with notification: Notification)
    {
        self.virtualControllerView.deactivateAllInputs()
        self.updateAutoSaveState()
        
        if let emulatorCore, emulatorCore.isWirelessMultiplayerActive
        {
            self.onlineBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "Online Background Connection") { [weak self] in
                guard let self, let taskID = self.onlineBackgroundTaskID else { return }
                UIApplication.shared.endBackgroundTask(taskID)
                self.onlineBackgroundTaskID = nil
            }
        }
    }
    
    @objc func managedObjectContextDidChange(with notification: Notification)
    {
        guard let deletedObjects = notification.userInfo?[NSDeletedObjectsKey] as? Set<NSManagedObject> else { return }
        guard let game = self.game as? Game else { return }
        
        if deletedObjects.contains(game)
        {
            self.emulatorCore?.gameViews.forEach { $0.inputImage = nil }
            self.game = nil
        }
    }
    
    @objc func settingsDidChange(with notification: Notification)
    {
        guard let settingsName = notification.userInfo?[Settings.NotificationUserInfoKey.name] as? Settings.Name else { return }
        
        switch settingsName
        {
        case .localControllerPlayerIndex, .isButtonHapticFeedbackEnabled, .isThumbstickHapticFeedbackEnabled:
            self.updateControllers()

        case .preferredControllerSkin:
            guard
                let system = notification.userInfo?[Settings.NotificationUserInfoKey.system] as? System,
                let traits = notification.userInfo?[Settings.NotificationUserInfoKey.traits] as? DeltaCore.ControllerSkin.Traits
            else { return }
                        
            if system.gameType == self.game?.type && traits.orientation == self.controllerView.controllerSkinTraits?.orientation
            {
                self.updateControllerSkin()
            }
            
        case .translucentControllerSkinOpacity:
            self.controllerView.translucentControllerSkinOpacity = Settings.translucentControllerSkinOpacity
            self.virtualControllerView.controlsAlpha = Settings.translucentControllerSkinOpacity
            
        case .respectSilentMode, .mixWithOtherAudio, .pauseOtherAudio:
            self.updateAudio()
                
        case .syncingService, .isAltJITEnabled: break
            
        case Settings.features.dsAirPlay.$topScreenOnly.settingsKey: fallthrough
        case Settings.features.dsAirPlay.$layoutAxis.settingsKey:
            self.updateExternalDisplay()
        
        case ExperimentalFeatures.shared.airPlaySkins.settingsKey: fallthrough
        case _ where settingsName.rawValue.hasPrefix(ExperimentalFeatures.shared.airPlaySkins.settingsKey.rawValue):
            // Update whenever any of the AirPlay skins have changed.
            self.updateExternalDisplay()
            
        case _ where settingsName.rawValue.hasPrefix(ExperimentalFeatures.shared.customFilters.settingsKey.rawValue):
            // Update whenever Custom Filters is toggled (including removing filters when disabled) or any system's filter changes.
            self.updateCustomFilters()
            
        case ExperimentalFeatures.shared.fullScreenVirtualControls.settingsKey:
            self.updateControllers()
            
        case .pauseWhileInactive: self.automaticallyPausesWhileInactive = Settings.pauseWhileInactive
        case .supportsExternalDisplays:
            if #available(iOS 27.0, *)
            {
                // Update before checking for a connected scene, so the system knows whether to present the accessory when a display connects.
                self.displayRegistration?.isEnabled = Settings.supportsExternalDisplays
            }
            
            // May return nil if Settings.supportsExternalDisplays is false
            // guard let externalDisplayScene = UIApplication.shared.externalDisplayScene else { break }
            
            guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? ExternalDisplayScene }).first(where: { $0.session.role == .windowExternalDisplay }) else { break }
            
            if Settings.supportsExternalDisplays /*, scene.hasKeyboardFocus */ // Connect all scenes, not just one with keyboard focus.
            {
                self.connectExternalDisplay(for: scene)
            }
            else
            {
                self.disconnectExternalDisplay(for: scene)
            }
            
            
        default: break
        }
    }
    
    @objc func deepLinkControllerWillLaunchGame(with notification: Notification)
    {
        guard let game = notification.userInfo?[DeepLink.Key.game] as? Game, let scene = notification.userInfo?[DeepLink.Key.scene] as? UIScene, scene == self.view.window?.windowScene else { return }
        
        // Game won't start until we call finishHandoff()
        self.game = game
        self.prepareForHandoff()
        
        self.returnToGameViewController()
    }
    
    @objc func deepLinkControllerLaunchGame(with notification: Notification)
    {
        guard let game = notification.userInfo?[DeepLink.Key.game] as? Game, let scene = notification.userInfo?[DeepLink.Key.scene] as? UIScene, scene == self.view.window?.windowScene else { return }
        
        let previousGame = self.game
        self.game = game
        
        if self.isContinuingHandoff
        {
            let error = notification.userInfo?[DeepLink.Key.error] as? Error
            self.finishHandoff()
            
            if let saveState = notification.userInfo?[DeepLink.Key.saveState] as? SaveStateProtocol
            {
                // Included save state with deep link, so load it when emulator core is started.
                // Note: Will be automatically deleted when loaded, so make a copy if it's important.
                _deepLinkResumingSaveState = saveState
            }
            
            if let error
            {
                let toastView = RSTToastView(text: NSLocalizedString("Handoff Failed", comment: ""), detailText: error.localizedDescription)
                self.show(toastView)
            }
        }
        else if let pausedSaveState = self.pausedSaveState, game == (previousGame as? Game)
        {
            // Launching current game via deep link, so we store a copy of the paused save state to resume when emulator core is started.
            
            do
            {
                let temporaryURL = FileManager.default.uniqueTemporaryURL()
                try FileManager.default.copyItem(at: pausedSaveState.fileURL, to: temporaryURL)
                
                _deepLinkResumingSaveState = DeltaCore.SaveState(fileURL: temporaryURL, gameType: game.type)
            }
            catch
            {
                Logger.main.error("Failed to resume save state after deep link. \(error.localizedDescription, privacy: .public)")
            }
        }
                
        self.returnToGameViewController() {
            self.resumeEmulation()
        }
    }
    
    internal func returnToGameViewController(completion: (() -> Void)? = nil)
    {
        if let pauseViewController = self.pauseViewController
        {
            let segue = UIStoryboardSegue(identifier: "unwindFromPauseMenu", source: pauseViewController, destination: self)
            self.unwindFromPauseViewController(segue)
        }
        else if
            let navigationController = self.presentedViewController as? UINavigationController,
            let pageViewController = navigationController.topViewController?.children.first as? UIPageViewController,
            let gameCollectionViewController = pageViewController.viewControllers?.first as? GameCollectionViewController
        {
            let segue = UIStoryboardSegue(identifier: "unwindFromGames", source: gameCollectionViewController, destination: self)
            self.unwindFromGamesViewController(with: segue)
        }
        
        if let presentedViewController = self.presentedViewController
        {
            presentedViewController.dismiss(animated: true, completion: completion)
        }
        else
        {
            completion?()
        }
    }
    
    @objc func didActivateGyro(with notification: Notification)
    {
        self.isGyroActive = true
        
        if #available(iOS 16, *)
        {
            DispatchQueue.main.async {
                self.setNeedsUpdateOfSupportedInterfaceOrientations()
                self.parent?.setNeedsUpdateOfSupportedInterfaceOrientations() // LaunchViewController
            }
        }
        
        guard !self.presentedGyroAlert else { return }
        
        self.presentedGyroAlert = true
        
        func presentToastView()
        {
            let toastView = RSTToastView(text: NSLocalizedString("Autorotation Disabled", comment: ""), detailText: NSLocalizedString("Pause game to change orientation.", comment: ""))
            self.show(toastView)
        }
        
        DispatchQueue.main.async {
            if let transitionCoordinator = self.transitionCoordinator
            {
                transitionCoordinator.animate(alongsideTransition: nil) { (context) in
                    presentToastView()
                }
            }
            else
            {
                presentToastView()
            }
        }
    }
    
    @objc func didDeactivateGyro(with notification: Notification)
    {
        self.isGyroActive = false
        
        if #available(iOS 16, *)
        {
            DispatchQueue.main.async {
                self.setNeedsUpdateOfSupportedInterfaceOrientations()
                self.parent?.setNeedsUpdateOfSupportedInterfaceOrientations() // LaunchViewController
            }
        }
    }
    
    @objc func didConnectOnline(with notification: Notification)
    {
        guard let bridge = notification.object as? EmulatorBridging, bridge.gameURL == self.game?.fileURL else { return }
        
        guard let emulatorCore, !emulatorCore.isWirelessMultiplayerActive else { return }
        
        if Settings.preferredWFCServer == nil && !UserDefaults.standard.didShowChooseWFCServerAlert, #available(iOS 15, *)
        {
            // Ask user to choose preferred WFC server before connecting online.
            
            DispatchQueue.main.async {
                emulatorCore.pause()
                
                let alertController = UIAlertController(title: NSLocalizedString("Choose WFC Server", comment: ""), message: NSLocalizedString("You must choose a 3rd-party WFC server to use Nintendo DS online features.", comment: ""), preferredStyle: .alert)
                alertController.addAction(UIAlertAction(title: NSLocalizedString("Later", comment: ""), style: .cancel) { _ in
                    emulatorCore.resume()
                })
                alertController.addAction(UIAlertAction(title: NSLocalizedString("Choose Server", comment: ""), style: .default) { _ in
                    self.chooseWFCServer()
                })
                
                self.present(alertController, animated: true)
                UserDefaults.standard.didShowChooseWFCServerAlert = true
            }
            
            return
        }
        
        emulatorCore.isWirelessMultiplayerActive = true
        emulatorCore.rate = 1.0 // Disable FF in case it is currently enabled.
        
        DispatchQueue.main.async {
            let toastView = RSTToastView(text: NSLocalizedString("Connecting to Nintendo WFC…", comment: ""), detailText: NSLocalizedString("Some features will be disabled while playing online.", comment: ""))
            self.show(toastView, in: self.view.window, duration: 5.0) // Show in window to fix not receiving touches 🤷‍♂️
            self.onlineConnectionDate = Date()
        }
    }
    
    @objc func didDisconnectFromOnline(with notification: Notification)
    {
        guard let bridge = notification.object as? EmulatorBridging, bridge.gameURL == self.game?.fileURL else { return }
        
        guard let emulatorCore, emulatorCore.isWirelessMultiplayerActive else { return }
        emulatorCore.isWirelessMultiplayerActive = false
        
        DispatchQueue.main.async {
            let toastView = RSTToastView(text: NSLocalizedString("Disconnected from Nintendo WFC", comment: ""), detailText: nil)
            var duration = 3.0
            
            if let onlineConnectionDate = self.onlineConnectionDate, Date().timeIntervalSince(onlineConnectionDate) < 30
            {
                // If we're disconnecting within 30 seconds of connecting, show troubleshooting message.
                toastView.detailTextLabel.text = NSLocalizedString("⚠️ Tap to view our Troubleshooting Guide.", comment: "")
                
                let action = UIAction { _ in
                    let troubleshootingGuideURL = URL(string: "https://faq.deltaemulator.com/using-delta/online-multiplayer")!
                    UIApplication.shared.open(troubleshootingGuideURL, options: [:])
                }
                toastView.addAction(action, for: .touchUpInside)
                
                duration = 5.0
            }
            
            self.show(toastView, in: self.view.window, duration: duration) // Show in window to fix not receiving touches 🤷‍♂️
            self.onlineConnectionDate = nil
        }
    }
    
    @objc func didUnlockAchievement(with notification: Notification)
    {
        guard let achievement = notification.userInfo?[AchievementsTracker.achievementUserInfoKey] as? Achievement else { return }
        
        DispatchQueue.main.async {
            if #available (iOS 26.0, *) {
                let toastView = AchievementToastView {
                    AchievementNotification(achievement: achievement)
                }
                toastView.show(in: self.view, duration: 4.0, useAutoLayout: false)
            } else {
                let title = String(format: NSLocalizedString("✅ Achievement Unlocked", comment: ""))
                let message = String(AttributedString(localized: "\(achievement.title) (^[\(achievement.points) \("point")](inflect: true))").characters)
                
                let toastView = RSTToastView(text: title, detailText: message)
                toastView.detailTextLabel.textAlignment = .center
                self.show(toastView)
            }
        }
    }
    
    @objc func gbaDidEnableSaving(with notification: Notification)
    {
        DispatchQueue.main.async {
            let toastView = RSTToastView(text: NSLocalizedString("Saving Enabled", comment: ""), detailText: NSLocalizedString("You can resume saving your game normally.", comment: ""))
            self.show(toastView, duration: 5.0)
        }
    }
    
    @objc func gbaDidDisableSaving(with notification: Notification)
    {
        DispatchQueue.main.async {
            let toastView = RSTToastView(text: NSLocalizedString("Saving Disabled", comment: ""), detailText: NSLocalizedString("Complete the DLC to resume saving your game.", comment: ""))
            self.show(toastView, duration: 5.0)
        }
    }
    
    @objc func didEnableJIT(with notification: Notification)
    {
        DispatchQueue.main.async {
            self.showJITEnabledAlert()
        }
        
        DispatchQueue.global(qos: .utility).async {
            guard let emulatorCore = self.emulatorCore, let emulatorBridge = emulatorCore.deltaCore.emulatorBridge as? MelonDSEmulatorBridge, !emulatorBridge.isJITEnabled
            else { return }
            
            guard emulatorCore.state != .stopped else {
                // Emulator core is not running, which means we can set
                // isJITEnabled to true without resetting the core.
                emulatorBridge.isJITEnabled = true
                return
            }
            
            let isVideoEnabled = emulatorCore.videoManager.isEnabled
            emulatorCore.videoManager.isEnabled = false
            
            let isRunning = (emulatorCore.state == .running)
            if isRunning
            {
                self.pauseEmulation()
            }
            
            let temporaryFileURL = FileManager.default.uniqueTemporaryURL()
            
            let saveState = emulatorCore.saveSaveState(to: temporaryFileURL)
            emulatorCore.stop()
            
            emulatorBridge.isJITEnabled = true
            
            emulatorCore.start()
            emulatorCore.pause()
            
            do
            {
                try emulatorCore.load(saveState)
            }
            catch
            {
                print("Failed to load save state after enabling JIT.", error)
            }
            
            if isRunning
            {
                self.resumeEmulation()
            }
            
            emulatorCore.videoManager.isEnabled = isVideoEnabled
        }
    }
    
    @objc func emulationDidQuit(with notification: Notification)
    {
        guard let emulatorCore = notification.object as? EmulatorCore, emulatorCore == self.emulatorCore else { return }
        
        DispatchQueue.main.async {
            guard self.presentedViewController == nil else { return }
            
            // Wait for emulation to stop completely before performing segue.
            var token: NSKeyValueObservation?
            token = self.emulatorCore?.observe(\.state, options: [.initial]) { (emulatorCore, change) in
                guard emulatorCore.state == .stopped else { return }
                
                DispatchQueue.main.async {
                    self.quitEmulation()
                }
                
                token?.invalidate()
            }
        }
    }
    
    @objc func sceneWillConnect(with notification: Notification)
    {
        guard let scene = notification.object as? ExternalDisplayScene, Settings.supportsExternalDisplays else { return }
        
        if #available(iOS 27.0, *)
        {
            // ExternalDisplaySceneDelegate may not have stored the scene's accessoryIdentifier yet,
            // so wait until the scene finishes connecting before connectExternalDisplay(for:) checks it.
            DispatchQueue.main.async {
                self.connectExternalDisplay(for: scene)
            }
        }
        else
        {
            self.connectExternalDisplay(for: scene)
        }
    }
    
    @objc func sceneDidDisconnect(with notification: Notification)
    {
        // Always allow disconnecting external displays.
        // guard Settings.supportsExternalDisplays else { return }
        
        guard let scene = notification.object as? ExternalDisplayScene else { return }
        self.disconnectExternalDisplay(for: scene)
    }
    
    @objc func sceneSessionWillQuit(with notification: Notification)
    {
        guard let session = notification.object as? UISceneSession, let windowScene = self.view.window?.windowScene, session.scene == windowScene else { return }
        Logger.main.info("Discarding current scene session, quitting emulation for game \((self.game as? Game)?.identifier ?? "nil", privacy: .public)")
        
        self.updateAutoSaveState()
        self.emulatorCore?.stop() // Required to ensure data isn't corrupted due to starting new game before previous EmulatorBridge state is reset.
    }
    
    @objc func sceneKeyboardFocusDidChange(with notification: Notification)
    {
        guard let scene = notification.object as? UIWindowScene, scene == self.view.window?.windowScene else { return }
        guard let externalDisplayScene = UIApplication.shared.externalDisplayScene else { return }
        
        if scene.hasKeyboardFocus
        {
            self.connectExternalDisplay(for: externalDisplayScene)
            
            if self.presentedViewController == nil
            {
                self.startGameActivity()
            }
        }
        else
        {
            // DON'T disconnect, only connect when active (so it stays connected to last active scene)
        }
    }
    
    @objc func keyboardDidShow(with notification: Notification)
    {
        guard let inputView = self.controllerView.inputView else { return }
        
        // Using keyboard game controller, so add gesture recognizers to keyboard.
        for gestureRecognizer in self.menuButtonKeyboardGestureRecognizers
        {
            inputView.addGestureRecognizer(gestureRecognizer)
        }
    }
    
    @objc func keyboardDidChangeFrame(with notification: Notification)
    {
        self.keyboardDidShow(with: notification)
    }
}

private extension UserDefaults
{
    @NSManaged var desmumeDeprecatedAlertCount: Int
    
    @NSManaged var jitEnabledAlertCount: Int

    // Offset of the game screen (from center) along its movable axis when a controller is connected.
    @NSManaged var gameScreenOffsetPortrait: CGFloat
    @NSManaged var gameScreenOffsetLandscape: CGFloat

    func gameScreenOffset(for traits: DeltaCore.ControllerSkin.Traits) -> CGFloat
    {
        switch traits.orientation
        {
        case .portrait: return self.gameScreenOffsetPortrait
        case .landscape: return self.gameScreenOffsetLandscape
        }
    }

    func setGameScreenOffset(_ offset: CGFloat, for traits: DeltaCore.ControllerSkin.Traits)
    {
        switch traits.orientation
        {
        case .portrait: self.gameScreenOffsetPortrait = offset
        case .landscape: self.gameScreenOffsetLandscape = offset
        }
    }
}
