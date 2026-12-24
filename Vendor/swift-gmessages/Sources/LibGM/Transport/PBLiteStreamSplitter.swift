import Foundation

/// Cuts the long-poll byte stream (`[[<msg1>,<msg2>,...]]`) into complete JSON arrays.
///
/// Tracking the nesting depth means each message is parsed once, when it is known to be complete.
struct PBLiteStreamSplitter {
    enum Output: Equatable {
        case needMore
        case message(Data)
        case end
    }

    enum StreamError: Error {
        case badOpening
        case messageTooLarge
    }

    private static let maxMessageSize = 32 * 1024 * 1024

    private var openingBytes = 0
    private var buffer = Data()
    private var depth = 0
    private var inString = false
    private var escaped = false

    mutating func append(_ byte: UInt8) throws -> Output {
        if openingBytes < 2 {
            guard byte == UInt8(ascii: "[") else { throw StreamError.badOpening }
            openingBytes += 1
            return .needMore
        }

        if depth == 0 {
            switch byte {
            case UInt8(ascii: "["):
                depth = 1
                buffer.append(byte)
                return .needMore
            case UInt8(ascii: "]"):
                return .end
            default:
                // Separators and whitespace between messages.
                return .needMore
            }
        }

        buffer.append(byte)
        guard buffer.count <= Self.maxMessageSize else { throw StreamError.messageTooLarge }

        if inString {
            if escaped {
                escaped = false
            } else if byte == UInt8(ascii: "\\") {
                escaped = true
            } else if byte == UInt8(ascii: "\"") {
                inString = false
            }
            return .needMore
        }

        switch byte {
        case UInt8(ascii: "\""):
            inString = true
        case UInt8(ascii: "["), UInt8(ascii: "{"):
            depth += 1
        case UInt8(ascii: "]"), UInt8(ascii: "}"):
            depth -= 1
            if depth == 0 {
                let message = buffer
                buffer = Data()
                return .message(message)
            }
        default:
            break
        }
        return .needMore
    }
}
