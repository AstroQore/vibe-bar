import CoreFoundation
import Foundation

enum ProviderCount {
    static func exact(_ raw: Any?) -> Int? {
        if let text = raw as? String { return Int(text) }
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let integer = number.intValue
        return number.compare(NSNumber(value: integer)) == .orderedSame ? integer : nil
    }
}
