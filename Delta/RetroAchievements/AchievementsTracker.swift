//
//  AchievementsTracker.swift
//  Delta
//
//  Created by Riley Testut on 3/5/25.
//  Copyright © 2025 Riley Testut. All rights reserved.
//

import Foundation

import DeltaCore
import rcheevos

extension AchievementsTracker
{
    static let didUnlockAchievementNotification = Notification.Name("DLTADidUnlockAchievementNotification")
    
    static let achievementUserInfoKey: String = "achievement"
    
    // RetroAchievements identifies unsupported game versions (e.g. incompatible hashes) with "virtual" game IDs greater than this.
    private static let minimumVirtualGameID: UInt32 = 1_000_000_000
}

final class AchievementsTracker
{
    let emulatorCore: EmulatorCore
    private let gameURL: URL
    
    private let client: OpaquePointer
    private let userData: UnsafeMutablePointer<AchievementsManager.UserData>
    
    internal init(emulatorCore: EmulatorCore, authenticatedClient: OpaquePointer) throws
    {
        self.emulatorCore = emulatorCore
        self.gameURL = emulatorCore.game.fileURL // Copy fileURL so we can reference from any thread.
        
        guard let authUserInfo = rc_client_get_user_info(authenticatedClient) else {
            throw AchievementsError(errorCode: AchievementsError.notAuthenticated, message: NSLocalizedString("User is not logged in.", comment: ""))
        }
        
        self.client = rc_client_create({ address, buffer, numberOfBytes, client in
            AchievementsManager.read(address: address, buffer: buffer, numberOfBytes: numberOfBytes, client: client)
        }, { request, callback, callbackData, client in
            AchievementsManager.send(request: request, callback: callback, callbackData: callbackData, client: client)
        })
        
        // Copy user info from authenticatedClient so we don't need to authenticate again.
        rc_client_set_user_info(self.client, authUserInfo)
        
        rc_client_enable_logging(self.client, Int32(RC_CLIENT_LOG_LEVEL_VERBOSE)) { message, client in
            AchievementsManager.log(message: message, client: client)
        }
        
        rc_client_set_event_handler(self.client) { event, client in
            AchievementsManager.handleEvent(event: event, client: client)
        }
        
        if Settings.features.retroAchievements.isHardcoreModeEnabled
        {
            rc_client_set_hardcore_enabled(self.client, 1)
        }
        else
        {
            rc_client_set_hardcore_enabled(self.client, 0)
        }
        
        self.userData = UnsafeMutablePointer<AchievementsManager.UserData>.allocate(capacity: 1)
        self.userData.initialize(to: AchievementsManager.UserData(tracker: self))
        rc_client_set_userdata(self.client, self.userData)
        
        let updateHandler = self.emulatorCore.updateHandler
        self.emulatorCore.updateHandler = { [weak self] emulatorCore in
            self?.didRenderFrame()
            updateHandler?(emulatorCore)
        }
    }
    
    deinit
    {
        // Must go before userData.deallocate() since userData may be referenced during the call.
        rc_client_destroy(self.client)
        
        self.userData.deallocate()
    }
}

extension AchievementsTracker
{
    // Hardcore mode only matters if there's something to earn.
    var hasAchievementsOrLeaderboards: Bool {
        return rc_client_has_achievements(self.client) != 0 || rc_client_has_leaderboards(self.client) != 0
    }
    
    @discardableResult
    func start() async throws -> AchievementsManager.Game
    {
        if self.emulatorCore.state == .stopped
        {
            // Emulator core must be started before we can load game.
            self.emulatorCore.start()
            self.emulatorCore.pause()
        }
        
        let consoleType = switch System(gameType: self.emulatorCore.deltaCore.gameType) {
        case .nes: RC_CONSOLE_NINTENDO
        case .snes: RC_CONSOLE_SUPER_NINTENDO
        case .n64: RC_CONSOLE_NINTENDO_64
        case .gbc: RC_CONSOLE_GAMEBOY_COLOR // TODO: Differentiate regular Game Boy games
        case .gba: RC_CONSOLE_GAMEBOY_ADVANCE
        case .ds: RC_CONSOLE_NINTENDO_DS
        case .genesis: RC_CONSOLE_MEGA_DRIVE
        case nil: throw AchievementsError(errorCode: AchievementsError.unsupportedSystem, message: NSLocalizedString("System is not yet supported.", comment: ""))
        }
        
        final class UserData
        {
            var continuation: CheckedContinuation<AchievementsManager.Game, Error>?
            
            init(continuation: CheckedContinuation<AchievementsManager.Game, Error>? = nil)
            {
                self.continuation = continuation
            }
        }
        
        let callback: @convention(c) (Int32, UnsafePointer<CChar>?, OpaquePointer?, UnsafeMutableRawPointer?) -> Void = { (result, errorMessage, client, userData) in
            guard let userData = userData?.assumingMemoryBound(to: UserData.self).pointee, let continuation = userData.continuation else { return }
            
            if result == RC_OK
            {
                guard let client, let gameInfo = rc_client_get_game_info(client) else {
                    continuation.resume(throwing: AchievementsError(errorCode: AchievementsError.unknown, message: String(localized: "Failed to retrieve RetroAchievements game info.")))
                    return
                }
                
                guard gameInfo.pointee.id <= AchievementsTracker.minimumVirtualGameID else {
                    // Server returned a placeholder "Unsupported Game Version" game with a single warning achievement, so treat as unsupported.
                    continuation.resume(throwing: AchievementsError(errorCode: AchievementsError.unsupportedGame, message: String(localized: "This version of the game is not supported by RetroAchievements.")))
                    return
                }
                
                let title = String(cString: gameInfo.pointee.title)
                let avatarURL = URL { buffer, size in
                    rc_client_game_get_image_url(gameInfo, buffer, size)
                }
                
                var summary = rc_client_user_game_summary_t()
                withUnsafeMutablePointer(to: &summary) { pointer in
                    rc_client_get_user_game_summary(client, pointer)
                }
                
                let game = AchievementsManager.Game(title: title,
                                                    imageURL: avatarURL,
                                                    unlockedAchievements: Int(summary.num_unlocked_achievements),
                                                    totalAchievements: Int(summary.num_core_achievements),
                                                    currentPoints: Int(summary.points_unlocked))
                continuation.resume(returning: game)
            }
            else if result == RC_NO_GAME_LOADED
            {
                continuation.resume(throwing: AchievementsError(errorCode: AchievementsError.unsupportedGame, message: String(localized: "This game is not recognized by RetroAchievements.")))
            }
            else
            {
                let errorMessage = errorMessage.map { String(cString: $0) }
                continuation.resume(throwing: AchievementsError(errorCode: Int(result), message: errorMessage))
            }
        }
        
        let userData = UnsafeMutablePointer<UserData>.allocate(capacity: 1)
        
        let game = try await withCheckedThrowingContinuation { continuation in
            userData.initialize(to: .init(continuation: continuation))
            rc_client_begin_identify_and_load_game(self.client, UInt32(consoleType), (self.gameURL as NSURL).fileSystemRepresentation, nil, 0, callback, userData)
        }
        
        userData.deallocate()
        
        if rc_client_is_processing_required(self.client) == 0
        {
            // Game has no achievements or leaderboard, so disable hardcore mode.
            rc_client_set_hardcore_enabled(self.client, 0)
        }
        
        return game
    }
    
    func reset()
    {
        rc_client_deserialize_progress_sized(self.client, nil, 0)
    }
}

internal extension AchievementsTracker
{
    func process(_ achievement: Achievement)
    {
        NotificationCenter.default.post(name: AchievementsTracker.didUnlockAchievementNotification, object: self, userInfo: [AchievementsTracker.achievementUserInfoKey: achievement])
    }

    func readBytes(at address: Int, into buffer: UnsafeMutablePointer<UInt8>, size: Int) -> Int
    {
        autoreleasepool {
            guard let data = self.emulatorCore.deltaCore.emulatorBridge.readMemory?(at: address, size: size) else { return 0 }
            
            data.withUnsafeBytes { bytes in
                _ = memcpy(buffer, bytes.baseAddress, data.count)
            }
            
            return data.count
        }
    }
}

private extension AchievementsTracker
{
    func didRenderFrame()
    {
        rc_client_do_frame(self.client)
    }
}
