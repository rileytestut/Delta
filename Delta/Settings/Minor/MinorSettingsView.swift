//
//  MinorSettingsView.swift
//  Delta
//
//  Created by Caroline Moore on 3/30/26.
//  Copyright © 2026 Riley Testut. All rights reserved.
//

import SwiftUI

// Access UIDevice.isDuo
@_spi(Internal) import DeltaCore

struct MinorSettingsView: View
{
    @AppStorage(Settings.Name.isPreviewsEnabled.rawValue)
    private var isPreviewsEnabled: Bool = true

    @AppStorage(Settings.Name.pauseMenuToolbarPlacement.rawValue)
    private var pauseMenuToolbarPlacement: Settings.PauseMenuToolbarPlacement = .bottom
    
    @AppStorage(Settings.Name.gameOrientation.rawValue)
    private var gameOrientation: Settings.GameOrientation = .automatic
    
    @AppStorage(Settings.Name.showCoverSkins.rawValue)
    private var showCoverSkins: Bool = true
    
    @AppStorage(Settings.Name.showFavorites.rawValue)
    private var showFavorites: Bool = true
    
    @AppStorage(Settings.Name.showRecentlyPlayed.rawValue)
    private var showRecentlyPlayed: Bool = true

    var body: some View {
        Form {
            if UIDevice.current.isDuo
            {
                Section {
                    Toggle("Show Lid When Closed", isOn: $showCoverSkins)
                        .onChange(of: showCoverSkins) { _, newValue in
                            Settings.showCoverSkins = newValue
                        }
                } footer: {
                    Text("Show a lid upon closing your device, if supported by the controller skin.")
                }
            }
            
            Section {
                Toggle("Context Menu Previews", isOn: $isPreviewsEnabled)
                    .onChange(of: isPreviewsEnabled) { _, newValue in
                        Settings.isPreviewsEnabled = newValue
                    }
            } footer: {
                Text("Preview games and save states when using context menus.")
            }
            
            Section {
                Toggle("Show Favorites", isOn: $showFavorites)
                    .onChange(of: showFavorites) { _, newValue in
                        Settings.showFavorites = newValue
                    }
                
                Toggle("Show Recently Played", isOn: $showRecentlyPlayed)
                    .onChange(of: showRecentlyPlayed) { _, newValue in
                        Settings.showRecentlyPlayed = newValue
                    }
            } header: {
                Text("Game Library")
            } footer: {
                Text("Customize which pages appear in your game library.")
            }

            Section {
                Picker("Game Orientation", selection: $gameOrientation) {
                    Text("Automatic").tag(Settings.GameOrientation.automatic)
                    Text("Portrait").tag(Settings.GameOrientation.portrait)
                    Text("Landscape").tag(Settings.GameOrientation.landscape)
                }
                .onChange(of: gameOrientation) { _, newValue in
                    Settings.gameOrientation = newValue
                }
            } footer: {
                Text("Lock games to a specific orientation, regardless of how you hold your device.")
            }

            Section {
                Picker("Button Placement", selection: $pauseMenuToolbarPlacement) {
                    Text("Top").tag(Settings.PauseMenuToolbarPlacement.top)
                    Text("Bottom").tag(Settings.PauseMenuToolbarPlacement.bottom)
                }
                .onChange(of: pauseMenuToolbarPlacement) { _, newValue in
                    Settings.pauseMenuToolbarPlacement = newValue
                }
            } header: {
                Text("Pause Menu")
            } footer: {
                Text("Choose where the Resume and Home buttons appear in the pause menu.")
            }
        }
        .tint(.accentColor)
        .navigationTitle("Lil’ Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}
