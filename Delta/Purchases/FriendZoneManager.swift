//
//  FriendZoneManager.swift
//  Delta
//
//  Created by Riley Testut on 11/12/24.
//  Copyright © 2024 Riley Testut. All rights reserved.
//

import Foundation
import CloudKit

private extension URL
{
    #if STAGING
    static let patreonInfo = URL(string: "https://f000.backblazeb2.com/file/deltaemulator-staging/delta/patreon.json")!
    #else
    static let patreonInfo = URL(string: "https://cdn.altstore.io/file/deltaemulator/delta/patreon.json")!
    #endif
}

extension FriendZoneManager
{
    static let didUpdatePatronsNotification = Notification.Name("com.rileytestut.Delta.didUpdateFriendZonePatrons")

    private static let icloudContainerID = "iCloud.com.rileytestut.Delta"
    
    private struct Response: Decodable
    {
        var version: Int
        var accessToken: String
        var refreshID: String
        
        var disableExternalPurchaseLink: Bool?
        var disableExternalPurchaseAlert: Bool?
        var externalPurchaseLink: URL?
    }
}

@Observable @MainActor
class FriendZoneManager
{
    static let shared = FriendZoneManager()
    
    private(set) var updatePatronsResult: Result<Void, Error>?
    
    private var updatePatronsTask: Task<Void, Never>?
}

@available(iOS 17.5, *)
extension FriendZoneManager
{
    func updatePatronsIfNeeded()
    {
        guard self.updatePatronsTask == nil else { return }
        
        self.updatePatronsResult = nil
        self.updatePatronsTask = Task { [weak self] in
            do
            {
                try await self?.updatePatrons()
                self?.updatePatronsResult = .success(())
            }
            catch
            {
                Logger.main.error("Failed to update Friend Zone patrons. \(error.localizedDescription, privacy: .public)")
                self?.updatePatronsResult = .failure(error)
            }
            
            self?.updatePatronsTask = nil
            NotificationCenter.default.post(name: FriendZoneManager.didUpdatePatronsNotification, object: self)
        }
    }
    
    func updateRevenueCatPatrons() async throws
    {
        let context = DatabaseManager.shared.newBackgroundContext()
        _ = try await self.fetchRevenueCatPatrons(in: context)
        
        try await context.perform(schedule: .enqueued) {
            try context.save()
        }
        
        NotificationCenter.default.post(name: FriendZoneManager.didUpdatePatronsNotification, object: self)
    }
}

@available(iOS 17.5, *)
private extension FriendZoneManager
{
    func updatePatrons() async throws
    {
        let (data, urlResponse) = try await URLSession.shared.data(from: .patreonInfo)
        
        if let response = urlResponse as? HTTPURLResponse
        {
            guard response.statusCode != 404 else {
                throw URLError(.fileDoesNotExist, userInfo: [NSURLErrorKey: URL.patreonInfo])
            }
        }
                
        let response = try JSONDecoder().decode(Response.self, from: data)
        Keychain.shared.patreonCreatorAccessToken = response.accessToken
        
        let disableExternalPurchaseLink = response.disableExternalPurchaseLink ?? false
        UserDefaults.standard.isExternalPurchaseLinkDisabled = disableExternalPurchaseLink
        
        let disableExternalPurchaseAlert = response.disableExternalPurchaseAlert ?? false
        UserDefaults.standard.isExternalPurchaseAlertDisabled = disableExternalPurchaseAlert
        
        UserDefaults.standard.externalPurchaseLink = response.externalPurchaseLink
        
        let context = DatabaseManager.shared.newBackgroundContext()
        
        let allPatrons = try await self.fetchCloudKitPatrons(in: context)
        
        try await context.perform {
            let patronIDs = allPatrons.map(\.identifier)
            let nonFriendZonePredicate = NSPredicate(format: "NOT (%K IN %@)", #keyPath(ManagedPatron.identifier), patronIDs)
            
            let nonFriendZonePatrons = ManagedPatron.instancesWithPredicate(nonFriendZonePredicate, inManagedObjectContext: context, type: ManagedPatron.self)
            for managedPatron in nonFriendZonePatrons
            {
                context.delete(managedPatron)
            }
            
            try context.save()
        }
        
        Logger.main.notice("Updated all Friend Zone patrons! Refresh ID: \(response.refreshID, privacy: .public)")
    }
    
    func fetchCloudKitPatrons(in context: NSManagedObjectContext) async throws -> [ManagedPatron]
    {
        do
        {
            let database = CKContainer(identifier: FriendZoneManager.icloudContainerID).publicCloudDatabase
            let desiredKeys: [CKRecord.FieldKey] = ["name", "identifier", "type"]
            
            let query = CKQuery(recordType: "FriendZonePatron", predicate: NSPredicate(value: true))
            query.sortDescriptors = [NSSortDescriptor(key: "name", ascending: true)]
            
            var results = [(CKRecord.ID, Result<CKRecord, Error>)]()
            
            // Page through all results until there is no cursor left.
            var (matchResults, cursor) = try await database.records(matching: query, desiredKeys: desiredKeys, resultsLimit: CKQueryOperation.maximumResults)
            results += matchResults
            
            while let queryCursor = cursor
            {
                (matchResults, cursor) = try await database.records(continuingMatchFrom: queryCursor, desiredKeys: desiredKeys, resultsLimit: CKQueryOperation.maximumResults)
                results += matchResults
            }
            
            let records = results.compactMap { (recordID, result) in
                do
                {
                    let record = try result.get()
                    return record
                }
                catch
                {
                    Logger.main.error("Failed to fetch FriendZonePatron record \(recordID.recordName, privacy: .public). \(error.localizedDescription, privacy: .public)")
                    return nil
                }
            }
            
            return await context.perform {
                let patrons = records.compactMap { (record) -> ManagedPatron? in
                    guard let name = record["name"] as? String, let identifier = record["identifier"] as? String else { return nil }
                    
                    let type = (record["type"] as? Int) ?? 0
                    let isPatreonPatron = (type == 0)
                    
                    let patron = ManagedPatron(name: name, identifier: identifier, isPatreonPatron: isPatreonPatron, context: context)
                    return patron
                }
                
                return patrons
            }
        }
        catch
        {
            Logger.main.error("Failed to update CloudKit Friend Zone patrons. \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }
    
    func fetchPatreonPatrons(in context: NSManagedObjectContext) async throws -> [ManagedPatron]
    {
        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[ManagedPatron], Error>) in
            PatreonAPI.shared.fetchPatrons { (result) in
                context.perform {
                    do
                    {
                        let patrons = try result.get()
                        
                        let managedPatrons = patrons.compactMap { ManagedPatron(name: $0.name, identifier: $0.identifier, isPatreonPatron: true, context: context) }
                        continuation.resume(returning: managedPatrons)
                    }
                    catch let error as NSError
                    {
                        Logger.main.error("Failed to update Patreon Friend Zone patrons. \(error.localizedDescription, privacy: .public)")
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }
    
    func fetchRevenueCatPatrons(in context: NSManagedObjectContext) async throws -> [ManagedPatron]
    {
        do
        {
            let users = try await RevenueCatManager.shared.fetchFriendZoneUsers()
            
            let managedPatrons = await context.perform {
                return users.compactMap { ManagedPatron(name: $0.name, identifier: $0.id, isPatreonPatron: false, context: context) }
            }
            
            return managedPatrons
        }
        catch
        {
            Logger.main.error("Failed to update RevenueCat Friend Zone patrons. \(error.localizedDescription, privacy: .public)")
            throw error
        }
    }
}
