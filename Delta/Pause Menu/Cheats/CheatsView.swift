//
//  CheatsView.swift
//  Delta
//
//  Created by Natalie Pekker on 3/19/26.
//  Copyright © 2026 Riley Testut. All rights reserved.
//

import SwiftUI
import CoreData

import DeltaCore
import MelonDSDeltaCore

@available(iOS 26, *)
extension CheatsView
{
    class HostingController: UIHostingController<AnyView>, EditCheatViewControllerDelegate
    {
        var game: Game
        
        var activateCheat: ((Cheat) -> Void)?
        var deactivateCheat: ((Cheat) -> Void)?
        
        required dynamic init?(coder aDecoder: NSCoder)
        {
            fatalError("init(coder:) has not been implemented")
        }
        
        init(game: Game)
        {
            self.game = game
            
            super.init(rootView: AnyView(EmptyView()))
            
            let cheatsView = CheatsView(hostingViewController: self)
                .environment(\.managedObjectContext, DatabaseManager.shared.viewContext)
            self.rootView = AnyView(cheatsView)
            self.view.backgroundColor = .clear
        }
        
        @IBAction private func unwindFromEditCheatViewController(_ segue: UIStoryboardSegue) { }
        
        func editCheatViewController(_ editCheatViewController: EditCheatViewController, activateCheat cheat: Cheat, previousCheat: Cheat?) {
            self.activateCheat?(cheat)
            
            if let previousCheat = previousCheat {
                self.deactivateCheat?(previousCheat)
            }
        }
        
        func editCheatViewController(_ editCheatViewController: EditCheatViewController, deactivateCheat cheat: Cheat) {
            self.deactivateCheat?(cheat)
        }
    }
}

@available(iOS 26, *)
extension CheatsView
{
    enum Sorting: String, CaseIterable
    {
        case name
        case dateAdded
        case modifiedDate
        
        var localizedName: String {
            switch self {
            case .name: return String(localized: "Name")
            case .dateAdded: return String(localized: "Date Added")
            case .modifiedDate: return String(localized: "Date Modified")
            }
        }
    }
}

@available(iOS 26, *)
struct CheatsView: View
{
    @FetchRequest
    private var cheats: FetchedResults<Cheat>
    
    fileprivate var hostingViewController: HostingController
    
    @SwiftUI.State
    private var sorting: Sorting = .name
    
    @SwiftUI.State
    private var prefersDescending: Bool = false
    
    @SwiftUI.State
    private var isVisible: Bool = false
    
    @SwiftUI.State
    private var cheatBaseCheats: [CheatMetadata]?
    
    init(hostingViewController: HostingController)
    {
        self.hostingViewController = hostingViewController
        _cheats = FetchRequest(
            sortDescriptors: [NSSortDescriptor(keyPath: \Cheat.name, ascending: true)],
            predicate: NSPredicate(format: "%K == %@", #keyPath(Cheat.game), hostingViewController.game)
        )
    }
    
    var body: some View {
        Group {
            // Delay fetching + displaying cheats until after view is visible to fix deadlock.
            if isVisible
            {
                list
            }
            else
            {
                EmptyView()
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                sortingMenu
            }
            
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            
            ToolbarItem(placement: .topBarTrailing) {
                addCheatButton
            }
        }
        .navigationTitle("Cheats")
        .scrollContentBackground(.hidden)
        .onAppear(perform: loadSortPreferences)
        .onChange(of: sorting) {
            applySorting()
        }
        .onChange(of: prefersDescending) {
            applySorting()
        }
        .task { @MainActor in
            isVisible = true // View is now on screen, so we can load cheats without deadlock.
            
            await fetchCheatBaseCheats()
        }
    }
    
    private var list: some View {
        List(cheats, id: \.self) { cheat in
            CheatsButton(cheat: cheat, onEdit: { edit(cheat) }, onToggle: { toggle(cheat) })
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button {
                        edit(cheat)
                    } label: {
                        Label("Edit", systemImage: "pencil")
                    }
                    .tint(.gray)
                    
                    Button(role: .destructive) {
                        delete(cheat)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
        }
        .overlay {
            if cheats.isEmpty
            {
                ContentUnavailableView("No Cheats",
                                       image: "CheatCodes",
                                       description: Text("You can add a new cheat by pressing the + button in the top right."))
            }
        }
    }
    
    private var sortingMenu: some View {
        Menu {
            ForEach(Sorting.allCases, id: \.self) { option in
                Button {
                    toggleSort(for: option)
                } label: {
                    Label {
                        Text(option.localizedName)
                    } icon: {
                        if sorting == option {
                            Image(systemName: prefersDescending ? "chevron.down" : "chevron.up")
                        }
                    }
                }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
    }
    
    @ViewBuilder
    private var addCheatButton: some View {
        // CheatBase only contains DS cheats for now, so hide option completely for other systems.
        if hostingViewController.game.type == .ds
        {
            let hasNoCheatBaseCheats = cheatBaseCheats?.isEmpty == true
            
            Menu {
                Button {
                    add()
                } label: {
                    Label("New Cheat Code", systemImage: "square.and.pencil")
                }
                
                Button {
                    searchCheatBase()
                } label: {
                    Label(hasNoCheatBaseCheats ? "No Cheats in CheatBase" : "Search CheatBase", systemImage: "magnifyingglass")
                }
                .disabled(hasNoCheatBaseCheats)
            } label: {
                Image(systemName: "plus")
            }
        }
        else
        {
            Button {
                add()
            } label: {
                Image(systemName: "plus")
            }
        }
    }
}

@available(iOS 26, *)
private extension CheatsView
{
    func sortDescriptors(for sorting: Sorting, descending: Bool) -> [NSSortDescriptor]
    {
        let ascending = !descending
        
        switch sorting {
        case .name: return [NSSortDescriptor(keyPath: \Cheat.name, ascending: ascending)]
        case .dateAdded:
            return [
                NSSortDescriptor(keyPath: \Cheat.creationDate, ascending: ascending),
                NSSortDescriptor(keyPath: \Cheat.name, ascending: true)
            ]
        case .modifiedDate:
            return [
                NSSortDescriptor(keyPath: \Cheat.modifiedDate, ascending: ascending),
                NSSortDescriptor(keyPath: \Cheat.name, ascending: true)
            ]
        }
    }
    
    func loadSortPreferences()
    {
        if let savedSorting = Sorting(rawValue: Settings.cheatSorting) {
            sorting = savedSorting
        }
        
        prefersDescending = Settings.cheatSortDescending
        applySorting()
    }
    
    func applySorting()
    {
        cheats.nsSortDescriptors = sortDescriptors(for: sorting, descending: prefersDescending)
    }
    
    func toggleSort(for option: Sorting)
    {
        if sorting == option {
            prefersDescending.toggle()
        } else {
            sorting = option
            prefersDescending = false
        }
        
        Settings.cheatSorting = sorting.rawValue
        Settings.cheatSortDescending = prefersDescending
    }
    
    func toggle(_ cheat: Cheat)
    {
        let backgroundContext = DatabaseManager.shared.newBackgroundContext()
        backgroundContext.performAndWait() {
            let temporaryCheat = backgroundContext.object(with: cheat.objectID) as! Cheat
            temporaryCheat.isEnabled.toggle()
            
            if temporaryCheat.isEnabled {
                hostingViewController.activateCheat?(temporaryCheat)
            } else {
                hostingViewController.deactivateCheat?(temporaryCheat)
            }
            
            backgroundContext.saveWithErrorLogging()
        }
    }
    
    func delete(_ cheat: Cheat)
    {
        hostingViewController.deactivateCheat?(cheat)
        
        DatabaseManager.shared.performBackgroundTask { (context) in
            let temporaryCheat = context.object(with: cheat.objectID)
            context.delete(temporaryCheat)
            context.saveWithErrorLogging()
        }
    }
    
    func edit(_ cheat: Cheat)
    {
        let editCheatViewController = UIStoryboard(name: "PauseMenu", bundle: nil).instantiateViewController(withIdentifier: "editCheatViewController") as! EditCheatViewController
        editCheatViewController.delegate = hostingViewController
        editCheatViewController.cheat = cheat
        editCheatViewController.game = hostingViewController.game

        let navigationController = UINavigationController(rootViewController: editCheatViewController)
        hostingViewController.present(navigationController, animated: true, completion: nil)
    }
    
    func add()
    {
        let editCheatViewController = UIStoryboard(name: "PauseMenu", bundle: nil).instantiateViewController(withIdentifier: "editCheatViewController") as! EditCheatViewController
        editCheatViewController.delegate = hostingViewController
        editCheatViewController.game = hostingViewController.game

        let navigationController = UINavigationController(rootViewController: editCheatViewController)
        hostingViewController.present(navigationController, animated: true, completion: nil)
    }
    
    func fetchCheatBaseCheats() async
    {
        // CheatBase only contains DS cheats for now.
        guard hostingViewController.game.type == .ds, cheatBaseCheats == nil else { return }
        
        do
        {
            let cheatBase = try CheatBase()
            cheatBaseCheats = try await cheatBase.cheats(for: hostingViewController.game) ?? []
        }
        catch
        {
            Logger.main.error("Failed to prefetch cheats from CheatBase. \(error, privacy: .public)")
        }
    }
    
    func searchCheatBase()
    {
        var rootView = CheatBaseView(game: hostingViewController.game, cheats: cheatBaseCheats)
        rootView.cancellationHandler = {
            hostingViewController.presentedViewController?.dismiss(animated: true)
        }
        
        rootView.selectionHandler = { cheatMetadata in
            // Save after dismissing so any error alert can be presented.
            hostingViewController.presentedViewController?.dismiss(animated: true) {
                saveCheatMetadata(cheatMetadata)
            }
        }
        
        let cheatBaseViewController = UIHostingController(rootView: rootView)
        hostingViewController.present(cheatBaseViewController, animated: true, completion: nil)
    }
    
    func saveCheatMetadata(_ cheatMetadata: CheatMetadata)
    {
        DatabaseManager.shared.performBackgroundTask { context in
            do
            {
                guard let cheatType = cheatMetadata.device.cheatType, let cheatFormat = cheatMetadata.device.cheatFormat else { throw CheatValidator.Error.unknownCheatType }
                
                let cheat = Cheat(context: context)
                cheat.name = cheatMetadata.name
                cheat.type = cheatType
                cheat.isEnabled = true
                
                let sanitizedCode = cheatMetadata.code.components(separatedBy: .whitespacesAndNewlines).joined()
                let formattedCode = sanitizedCode.formatted(with: cheatFormat)
                cheat.code = formattedCode
                
                let game = context.object(with: hostingViewController.game.objectID) as! Game
                cheat.game = game
                
                let validator = CheatValidator(format: cheatFormat, managedObjectContext: context)
                try validator.validate(cheat)
                
                hostingViewController.activateCheat?(cheat)
                
                try context.save()
            }
            catch
            {
                DispatchQueue.main.async {
                    let alertController = UIAlertController(title: String(localized: "Unable to Add Cheat"), error: error)
                    hostingViewController.present(alertController, animated: true, completion: nil)
                }
            }
        }
    }
}
