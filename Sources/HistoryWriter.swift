import AppKit
import CoreData
import Foundation

struct ImportFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

func attribute(_ entity: NSEntityDescription, _ name: String) -> NSAttributeDescription? {
    entity.attributesByName.values.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
}

func relationship(_ entity: NSEntityDescription, _ name: String) -> NSRelationshipDescription? {
    entity.relationshipsByName.values.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
}

func assign(_ record: NSManagedObject, _ name: String, _ value: Any?) {
    if let field = attribute(record.entity, name) {
        record.setValue(value, forKey: field.name)
    }
}

func loadModel(_ folder: URL, _ database: URL) throws -> NSManagedObjectModel {
    let metadata = try NSPersistentStoreCoordinator.metadataForPersistentStore(
        ofType: NSSQLiteStoreType, at: database, options: [NSReadOnlyPersistentStoreOption: true]
    )
    let candidates = try FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil
    ).filter { $0.pathExtension == "mom" }.sorted { $0.lastPathComponent < $1.lastPathComponent }

    for file in candidates {
        guard let model = NSManagedObjectModel(contentsOf: file),
              model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) else {
            continue
        }
        // Work with Core Data's base class; the app's classes live in its process.
        for entity in model.entities {
            entity.managedObjectClassName = NSStringFromClass(NSManagedObject.self)
        }
        guard model.isConfiguration(withName: nil, compatibleWithStoreMetadata: metadata) else {
            throw ImportFailure("The model became incompatible after selecting the Core Data base class.")
        }
        return model
    }
    throw ImportFailure("This history does not match any model bundled with the installed Shazam app.")
}

func requireShazamClosed() throws {
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.shazam.mac.Shazam")
    if running.contains(where: { !$0.isTerminated }) {
        throw ImportFailure("Quit the App Store Shazam app from its menu bar gear, then click Import again.")
    }
}

func addSongs(_ songs: [Song], database: URL, snapshot: URL, modelFolder: URL) throws -> [Song] {
    try requireShazamClosed()
    let model = try loadModel(modelFolder, snapshot)
    guard let tagEntity = model.entitiesByName["SHTagResultMO"],
          let artistEntity = model.entitiesByName["SHArtistMO"],
          let dateField = attribute(tagEntity, "date"),
          dateField.attributeType == .dateAttributeType,
          let titleField = attribute(tagEntity, "trackName"),
          titleField.attributeType == .stringAttributeType,
          attribute(tagEntity, "tagId")?.attributeType == .stringAttributeType,
          let trackKey = attribute(tagEntity, "privateTrackKey"),
          trackKey.attributeType == .stringAttributeType,
          attribute(artistEntity, "name")?.attributeType == .stringAttributeType,
          let artistLink = relationship(artistEntity, "tagResult"),
          !artistLink.isToMany,
          artistLink.destinationEntity?.name == tagEntity.name else {
        throw ImportFailure("The model does not have the expected tag, artist, and date fields.")
    }

    let coordinator = NSPersistentStoreCoordinator(managedObjectModel: model)
    let store = try coordinator.addPersistentStore(
        ofType: NSSQLiteStoreType, configurationName: nil, at: database,
        options: [
            NSMigratePersistentStoresAutomaticallyOption: false,
            NSInferMappingModelAutomaticallyOption: false
        ]
    )
    defer { try? coordinator.remove(store) }
    let context = NSManagedObjectContext(concurrencyType: .privateQueueConcurrencyType)
    context.persistentStoreCoordinator = coordinator

    return try context.performAndWait {
        let sampleRequest = NSFetchRequest<NSManagedObject>(entityName: "SHTagResultMO")
        sampleRequest.predicate = NSPredicate(format: "%K != nil", titleField.name)
        sampleRequest.sortDescriptors = [NSSortDescriptor(key: dateField.name, ascending: false)]
        sampleRequest.fetchLimit = 1
        guard let sample = try context.fetch(sampleRequest).first else {
            throw ImportFailure("Identify one song in the App Store app first so there is a local sample.")
        }

        let sampleTagID = attribute(tagEntity, "tagId").flatMap { sample.value(forKey: $0.name) as? String }
        let tagIDIsNumeric = sampleTagID.flatMap { Int64($0) } != nil
        let idFields = ["privateTrackKey", "privateTrackId", "shazamServerTrackURL"]
            .compactMap { attribute(tagEntity, $0) }
        let requiresTrackID = idFields.contains { !$0.isOptional && $0.defaultValue == nil }
        let writableSongs = requiresTrackID ? songs.filter { $0.shazamID != nil } : songs
        guard !writableSongs.isEmpty else { return [] }

        let collectionLink = relationship(tagEntity, "collection")
        let makeCollections = collectionLink.map {
            sample.value(forKey: $0.name) != nil || !$0.isOptional
        } ?? false
        if makeCollections, collectionLink?.isToMany != false {
            throw ImportFailure("The tag collection relationship differs from the expected model.")
        }
        let classification = ["type", "origin", "webOrigin"].compactMap { name -> (String, Any)? in
            guard let key = attribute(tagEntity, name)?.name, let value = sample.value(forKey: key) else {
                return nil
            }
            return (key, value)
        }

        for song in writableSongs {
            let tag = NSManagedObject(entity: tagEntity, insertInto: context)
            assign(tag, "trackName", song.title)
            assign(tag, "date", song.date)
            assign(tag, "subtitle", song.artist)
            assign(tag, "tagId", (tagIDIsNumeric ? song.shazamID : nil) ?? song.recognitionID)
            if let shazamID = song.shazamID {
                assign(tag, "privateTrackKey", shazamID)
                if let number = Int64(shazamID) {
                    assign(tag, "privateTrackId", NSNumber(value: number))
                }
                assign(tag, "shazamServerTrackURL", "https://www.shazam.com/track/\(shazamID)")
            }
            assign(tag, "isAuto", NSNumber(value: false))
            for (key, value) in classification {
                tag.setValue(value, forKey: key)
            }

            let artist = NSManagedObject(entity: artistEntity, insertInto: context)
            assign(artist, "name", song.artist)
            assign(artist, "order", NSNumber(value: 0))
            artist.setValue(tag, forKey: artistLink.name)

            if makeCollections, let link = collectionLink, let entity = link.destinationEntity {
                let collection = NSManagedObject(entity: entity, insertInto: context)
                assign(collection, "date", song.date)
                assign(collection, "grouped", NSNumber(value: false))
                assign(collection, "syncId", song.recognitionID)
                if attribute(entity, "title")?.isOptional == false {
                    assign(collection, "title", song.title)
                }
                tag.setValue(collection, forKey: link.name)
            }
        }

        try requireShazamClosed()
        try context.save()
        return writableSongs
    }
}
