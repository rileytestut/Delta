//
//  DownloadableSkinsView.swift
//  Delta
//
//  Created by Natalie Pekker on 11/3/26.
//  Copyright © 2026 Riley Testut. All rights reserved.
//

import SwiftUI

import DeltaCore
import Roxas

import ZIPFoundation

private extension URL
{
    #if STAGING
    static let downloadableSkins = URL(string: "https://f000.backblazeb2.com/file/deltaemulator-staging/skins/remote-skins.json")!
    #else
    static let downloadableSkins = URL(string: "https://cdn.altstore.io/file/deltaemulator/skins/remote-skins.json")!
    #endif
}

extension DownloadableSkinsView
{
    struct Skin: Identifiable
    {
        var identifier: String
        var name: String
        
        var previewURL: URL
        var downloadURL: URL
        
        var id: String { self.identifier }
    }
    
    // remote-skins.json
    fileprivate struct Catalog: Decodable
    {
        struct Entry: Decodable
        {
            var identifier: String
            var name: String
            var url: URL // info.json
            var downloadURL: URL
        }
        
        var skins: [String: [Entry]] // Keyed by game type.
    }
    
    // The parts of a skin's info.json we need.
    fileprivate struct SkinInfo: Decodable
    {
        struct Representation: Decodable
        {
            var assets: [String: String] // Background image filename for each size.
            var items: [Item]?
        }
        
        struct Item: Decodable
        {
            struct Asset: Decodable
            {
                var name: String?
            }
            
            var asset: Asset?
            var thumbstick: Asset?
        }
        
        // Device -> display type -> orientation, e.g. representations["iphone"]?["edgeToEdge"]?["portrait"].
        var representations: [String: [String: [String: Representation]]]
    }
}

extension DownloadableSkinsView
{
    @Observable
    fileprivate class ViewModel
    {
        private(set) var skins: [Skin]?
        private(set) var previewImages: [String: UIImage] = [:]
        private(set) var installedSkinIDs: Set<String> = []
        private(set) var downloadingSkinIDs: Set<String> = []
        private(set) var error: Error?
        private(set) var installError: Error?
        
        var isShowingErrorAlert: Bool = false
        
        @MainActor
        func fetchSkins(for system: System, traits: DeltaCore.ControllerSkin.Traits) async
        {
            guard self.skins == nil else { return }
            
            do
            {
                let catalogData = try await self.fetchData(from: .downloadableSkins)
                let catalog = try JSONDecoder().decode(Catalog.self, from: catalogData)
                
                var skins = [Skin]()
                
                for entry in catalog.skins[system.gameType.rawValue] ?? []
                {
                    do
                    {
                        guard let skin = try await self.fetchSkin(for: entry, traits: traits) else { continue }
                        skins.append(skin)
                    }
                    catch
                    {
                        // Skip skins that fail to load, rather than failing the whole list.
                        Logger.main.error("Failed to fetch downloadable skin \(entry.identifier, privacy: .public). \(error.localizedDescription, privacy: .public)")
                    }
                }
                
                let predicate = NSPredicate(format: "%K == %@", #keyPath(ControllerSkin.gameType), system.gameType.rawValue)
                let installedSkins = ControllerSkin.instancesWithPredicate(predicate, inManagedObjectContext: DatabaseManager.shared.viewContext, type: ControllerSkin.self)
                self.installedSkinIDs = Set(installedSkins.map(\.identifier))
                
                self.skins = skins
            }
            catch
            {
                Logger.main.error("Failed to fetch downloadable skins for \(system.gameType.rawValue, privacy: .public). \(error.localizedDescription, privacy: .public)")
                
                self.error = error
            }
        }
        
        @MainActor
        func loadPreviewImage(for skin: Skin) async
        {
            guard self.previewImages[skin.id] == nil else { return }
            
            do
            {
                let data = try await self.fetchData(from: skin.previewURL)
                
                // Background images are either PNGs or PDFs.
                if skin.previewURL.pathExtension.lowercased() == "pdf"
                {
                    // Renders at the largest size that fits on screen, keeping the PDF's aspect ratio.
                    self.previewImages[skin.id] = UIImage.image(withPDFData: data, targetSize: UIScreen.main.bounds.size)
                }
                else
                {
                    self.previewImages[skin.id] = UIImage(data: data)
                }
            }
            catch
            {
                Logger.main.error("Failed to load preview image for downloadable skin \(skin.identifier, privacy: .public). \(error.localizedDescription, privacy: .public)")
            }
        }
        
        // Returns whether skin was installed successfully.
        @MainActor
        func install(_ skin: Skin) async -> Bool
        {
            self.downloadingSkinIDs.insert(skin.id)
            
            defer {
                self.downloadingSkinIDs.remove(skin.id)
            }
            
            do
            {
                let (fileURL, response) = try await URLSession.shared.download(from: skin.downloadURL)
                if let response = response as? HTTPURLResponse, response.statusCode >= 400
                {
                    let code: URLError.Code = response.statusCode == 404 ? .fileDoesNotExist : .badServerResponse
                    throw URLError(code, userInfo: [NSURLErrorKey: skin.downloadURL])
                }
                
                defer {
                    try? FileManager.default.removeItem(at: fileURL)
                }
                
                let errors = await withCheckedContinuation { continuation in
                    DatabaseManager.shared.importControllerSkins(at: [fileURL]) { (_, errors) in
                        continuation.resume(returning: errors)
                    }
                }
                
                if let error = errors.first
                {
                    throw error
                }
                
                self.installedSkinIDs.insert(skin.id)
                
                return true
            }
            catch
            {
                Logger.main.error("Failed to install downloadable skin \(skin.identifier, privacy: .public). \(error.localizedDescription, privacy: .public)")
                
                self.installError = error
                self.isShowingErrorAlert = true
                
                return false
            }
        }
        
        // Returns nil if the skin doesn't support traits.
        private func fetchSkin(for entry: Catalog.Entry, traits: DeltaCore.ControllerSkin.Traits) async throws -> Skin?
        {
            let infoData = try await self.fetchData(from: entry.url)
            let info = try JSONDecoder().decode(SkinInfo.self, from: infoData)
            
            guard
                let representation = info.representations[traits.device.rawValue]?[traits.displayType.rawValue]?[traits.orientation.rawValue],
                let previewFilename = representation.assets["large"] ?? representation.assets.values.first
                    else { return nil }
            
            let previewURL = entry.url.deletingLastPathComponent().appending(path: previewFilename)
            
            let skin = Skin(identifier: entry.identifier, name: entry.name, previewURL: previewURL, downloadURL: entry.downloadURL)
            return skin
        }
        
        // Throws if the server responds with an error (e.g. 404), rather than returning the error page as data.
        private func fetchData(from url: URL) async throws -> Data
        {
            let (data, response) = try await URLSession.shared.data(from: url)
            
            if let response = response as? HTTPURLResponse, response.statusCode >= 400
            {
                let code: URLError.Code = response.statusCode == 404 ? .fileDoesNotExist : .badServerResponse
                throw URLError(code, userInfo: [NSURLErrorKey: url])
            }
            
            return data
        }
    }
}

struct DownloadableSkinsView: View
{
    var system: System
    var traits: DeltaCore.ControllerSkin.Traits
    
    @State
    private var viewModel = ViewModel()
    
    @State
    private var skinToDownload: Skin?
    
    @Environment(\.dismiss)
    private var dismiss
    
    var body: some View {
        NavigationStack {
            List {
                Section {
                    // No rows, just the footer as an intro above the skins.
                } footer: {
                    Text("Tap a skin to download it to your library.")
                }
                
                ForEach(viewModel.skins ?? []) { skin in
                    section(for: skin)
                }
            }
            .navigationTitle("Download Skins")
            .navigationBarTitleDisplayMode(.inline)
            .overlay {
                if let error = viewModel.error
                {
                    ContentUnavailableView("Unable to Load Skins", systemImage: "exclamationmark.triangle", description: Text(error.localizedDescription).font(.body))
                }
                else if let skins = viewModel.skins
                {
                    if skins.isEmpty
                    {
                        ContentUnavailableView("No Skins", systemImage: "arrow.down.circle.dotted", description: Text("There are currently no skins available for this system and orientation. Please check back again later.").font(.body))
                    }
                }
                else
                {
                    ProgressView()
                }
            }
            .alert("Unable to Download Skin", isPresented: $viewModel.isShowingErrorAlert, presenting: viewModel.installError) { _ in
                Button("OK", role: .cancel) {}
            } message: { error in
                Text(error.localizedDescription)
            }
            .alert("Download “\(skinToDownload?.name ?? "")”?", item: $skinToDownload) { skin in
                Button("Download") {
                    Task {
                        // Return to skin picker, which now lists the new skin.
                        if await viewModel.install(skin)
                        {
                            dismiss()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
                
                Button("Cancel", role: .cancel) {}
            }
            .toolbar {
                if #available(iOS 26, *)
                {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(role: .close) {
                            dismiss()
                        }
                    }
                }
                else
                {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(RSTSystemLocalizedString("Done")) {
                            dismiss()
                        }
                    }
                }
            }
        }
        .onAppear {
            Task {
                await viewModel.fetchSkins(for: system, traits: traits)
            }
        }
    }
}

private extension DownloadableSkinsView
{
    func section(for skin: Skin) -> some View
    {
        let isInstalled = viewModel.installedSkinIDs.contains(skin.id)
        let isDownloading = viewModel.downloadingSkinIDs.contains(skin.id)
        
        return Section {
            Button {
                skinToDownload = skin
            } label: {
                if let image = viewModel.previewImages[skin.id]
                {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .opacity(isDownloading ? 0.5 : 1.0)
                }
                else
                {
                    ZStack(alignment: .center) {
                        ProgressView()
                    }
                    .frame(height: 200)
                    .frame(maxWidth: .infinity)
                }
            }
            .disabled(isInstalled || isDownloading)
            .accessibilityLabel(Text(skin.name))
            .listRowInsets(EdgeInsets())
            .onAppear {
                Task {
                    await viewModel.loadPreviewImage(for: skin)
                }
            }
        } header: {
            HStack {
                Text(skin.name)
                
                Spacer()
                
                if isDownloading
                {
                    ProgressView()
                }
                else if isInstalled
                {
                    Image(systemName: "checkmark.circle.fill")
                        .accessibilityLabel("Installed")
                }
            }
        }
    }
}
