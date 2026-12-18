public struct SessionEnvironmentEntry: Equatable, Sendable {
  public let key: String
  public let value: String

  public init(key: String, value: String) {
    self.key = key
    self.value = value
  }
}

public struct SessionDescriptor: Equatable, Sendable {
  /// Minimum encoded size: 16 (id) + 4 (pid) + 8 (tty) + 4 (cwd len) + 1 (attached) + 4 (meta count).
  public static let minimumEncodedSize = 37

  public let identifier: SessionIdentifier
  public let shellProcessID: Int32
  public let ttyDevice: UInt64
  public let workingDirectory: String
  public let isAttached: Bool
  public let metadata: [SessionEnvironmentEntry]

  public init(
    identifier: SessionIdentifier,
    shellProcessID: Int32,
    ttyDevice: UInt64,
    workingDirectory: String,
    isAttached: Bool,
    metadata: [SessionEnvironmentEntry] = []
  ) {
    self.identifier = identifier
    self.shellProcessID = shellProcessID
    self.ttyDevice = ttyDevice
    self.workingDirectory = workingDirectory
    self.isAttached = isAttached
    self.metadata = metadata
  }

  public func value(forMetadataKey key: String) -> String? {
    metadata.first { $0.key == key }?.value
  }

  public func encode(into writer: inout SessionByteWriter) {
    writer.writeIdentifier(identifier)
    writer.writeInt32(shellProcessID)
    writer.writeUInt64(ttyDevice)
    writer.writeString(workingDirectory)
    writer.writeUInt8(isAttached ? 1 : 0)
    writer.writeEntries(metadata)
  }

  public static func decode(from reader: inout SessionByteReader) throws -> SessionDescriptor {
    try SessionDescriptor(
      identifier: reader.readIdentifier(),
      shellProcessID: reader.readInt32(),
      ttyDevice: reader.readUInt64(),
      workingDirectory: reader.readString(),
      isAttached: reader.readUInt8() == 1,
      metadata: reader.readEntries())
  }

  public static func encodeList(_ descriptors: [SessionDescriptor]) -> [UInt8] {
    var writer = SessionByteWriter()
    writer.writeUInt32(UInt32(descriptors.count))
    for descriptor in descriptors {
      descriptor.encode(into: &writer)
    }
    return writer.bytes
  }

  public static func decodeList(_ payload: [UInt8]) throws -> [SessionDescriptor] {
    var reader = SessionByteReader(payload)
    let count = try Int(reader.readUInt32())
    guard count <= payload.count / minimumEncodedSize else {
      throw SessionProtocolError.malformedPayload
    }
    var descriptors: [SessionDescriptor] = []
    descriptors.reserveCapacity(count)
    for _ in 0..<count {
      try descriptors.append(SessionDescriptor.decode(from: &reader))
    }
    return descriptors
  }
}

public enum SessionIdentifierPayload {
  public static func encode(_ identifier: SessionIdentifier) -> [UInt8] {
    var writer = SessionByteWriter()
    writer.writeIdentifier(identifier)
    return writer.bytes
  }

  public static func decode(_ payload: [UInt8]) throws -> SessionIdentifier {
    var reader = SessionByteReader(payload)
    return try reader.readIdentifier()
  }
}
