import Foundation

/// Redaction by "sensitivity marks": custom options (extensions of FieldOptions, MessageOptions or
/// MethodOptions) whose presence on a field, message or method marks it as sensitive.
public final class SensitiveOptions {
    /// Names that could not be used (unknown extension, or one that does not extend a supported options message).
    public let warnings: [String]
    private let fieldNumbers: Set<Int>
    private let messageNumbers: Set<Int>
    private let methodNumbers: Set<Int>

    public init(extensionNames: [String], pool: DescriptorPool) {
        var warnings: [String] = []
        var fields = Set<Int>(), messages = Set<Int>(), methods = Set<Int>()
        for rawName in extensionNames {
            let name = rawName.hasPrefix(".") ? String(rawName.dropFirst()) : rawName
            guard let declaration = pool.extensionDeclaration(name) else {
                warnings.append("sensitivity option \(name) is not declared in the loaded descriptors")
                continue
            }
            switch declaration.extendee {
            case "google.protobuf.FieldOptions": fields.insert(declaration.number)
            case "google.protobuf.MessageOptions": messages.insert(declaration.number)
            case "google.protobuf.MethodOptions": methods.insert(declaration.number)
            default:
                warnings.append("sensitivity option \(name) extends \(declaration.extendee), not FieldOptions, MessageOptions or MethodOptions")
            }
        }
        self.warnings = warnings
        fieldNumbers = fields
        messageNumbers = messages
        methodNumbers = methods
    }

    public func isSensitive(method: MethodDescriptor) -> Bool {
        Self.contains(method.options, anyOf: methodNumbers)
    }

    public func isSensitive(field: FieldDescriptor) -> Bool {
        Self.contains(field.options, anyOf: fieldNumbers)
    }

    public func isSensitive(message: MessageDescriptor) -> Bool {
        Self.contains(message.options, anyOf: messageNumbers)
    }

    /// True when the raw options bytes hold a field with one of the numbers (any wire type, any value).
    private static func contains(_ options: Data, anyOf numbers: Set<Int>) -> Bool {
        guard !numbers.isEmpty, !options.isEmpty else { return false }
        var reader = ProtoReader(options)
        do {
            while let (number, _) = try reader.next() {
                if numbers.contains(number) { return true }
            }
        } catch {
            return false
        }
        return false
    }
}
