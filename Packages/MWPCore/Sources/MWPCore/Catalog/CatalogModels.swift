import Foundation

public enum AudioFormat: String, Codable, Sendable {
  case m4a, mp3
}

public struct Catalog: Codable, Sendable, Equatable {
  public var version: Int
  public var collections: [StoryCollection]
  public var seasons: [Season]
  public var episodes: [Episode]

  public init(
    version: Int, collections: [StoryCollection], seasons: [Season], episodes: [Episode]
  ) {
    self.version = version
    self.collections = collections
    self.seasons = seasons
    self.episodes = episodes
  }
}

public struct StoryCollection: Codable, Sendable, Equatable, Identifiable {
  public var id: String
  public var title: String
  public var subtitle: String?
  public var description: String?
  public var artwork: String?
  public var accentColor: String?
  public var order: Int

  public init(
    id: String, title: String, subtitle: String? = nil, description: String? = nil,
    artwork: String? = nil, accentColor: String? = nil, order: Int
  ) {
    self.id = id
    self.title = title
    self.subtitle = subtitle
    self.description = description
    self.artwork = artwork
    self.accentColor = accentColor
    self.order = order
  }
}

public struct Season: Codable, Sendable, Equatable, Identifiable {
  public var id: String
  public var collectionId: String
  public var number: Int
  public var title: String
  public var description: String?
  public var artwork: String?
  public var order: Int
  public var sizeBytes: Int64

  public init(
    id: String, collectionId: String, number: Int, title: String, description: String? = nil,
    artwork: String? = nil, order: Int, sizeBytes: Int64
  ) {
    self.id = id
    self.collectionId = collectionId
    self.number = number
    self.title = title
    self.description = description
    self.artwork = artwork
    self.order = order
    self.sizeBytes = sizeBytes
  }
}

public struct Episode: Codable, Sendable, Equatable, Identifiable {
  public var id: String
  public var seasonId: String
  public var number: Int
  public var title: String
  public var description: String?
  public var durationSec: Double
  public var audioPath: String
  public var format: AudioFormat
  public var sizeBytes: Int64
  public var sha256: String
  public var artwork: String?
  public var order: Int

  public init(
    id: String, seasonId: String, number: Int, title: String, description: String? = nil,
    durationSec: Double, audioPath: String, format: AudioFormat, sizeBytes: Int64,
    sha256: String, artwork: String? = nil, order: Int
  ) {
    self.id = id
    self.seasonId = seasonId
    self.number = number
    self.title = title
    self.description = description
    self.durationSec = durationSec
    self.audioPath = audioPath
    self.format = format
    self.sizeBytes = sizeBytes
    self.sha256 = sha256
    self.artwork = artwork
    self.order = order
  }
}

extension Catalog {
  public static func decode(from data: Data) throws -> Catalog {
    try JSONDecoder().decode(Catalog.self, from: data)
  }
}
