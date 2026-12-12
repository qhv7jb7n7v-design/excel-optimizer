/// Why a container was rejected or could not be read.
public enum ZipStructureError: Error, Sendable, Equatable {
    case corrupted(ZipDefect)
    case unsupported(ZipUnsupported)
    case io(errno: Int32)
}

public enum ZipDefect: String, Sendable, Codable {
    case fileTooSmall, endRecordNotFound, zip64LocatorMissing, zip64EndInvalid
    case centralDirectoryOutOfBounds, centralRecordInvalid, centralDirectoryTrailingBytes
    case zip64ExtraMissing, zip64ExtraTruncated, invalidUTF8Name
    case localHeaderOutOfBounds, localHeaderSignature, localNameMismatch, localMethodMismatch
    case entryDataOutOfBounds, overlappingStructures, dataDescriptorMismatch
    case duplicatePartName, arithmeticOverflow
    case truncatedRecord  // a fixed-layout record ends before its last field
    case readOutOfBounds  // a read past the end of the file, or the file shrank while open
}

public enum ZipUnsupported: String, Sendable, Codable {
    case multiDisk, tooManyEntries, centralDirectoryTooLarge, encryptedEntry, compressionMethod, interleavedPieces
}
