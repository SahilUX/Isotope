import Foundation

/// Reads the one thing Isotope needs from `URLSession` resume data: the name of
/// the partial file it belongs to. The format is undocumented and has changed
/// before, so anything but the two known forms yields nil.
public enum ResumeData {
    static let nameKey = "NSURLSessionResumeInfoTempFileName"
    /// The top-level keys of the keyed-archived form.
    static let archiveRootKeys = ["NSKeyedArchiveRootObjectKey", NSKeyedArchiveRootObjectKey]
    /// Real resume data is a few kilobytes: two archived requests and some numbers.
    static let maximumBytes = 1 << 20

    /// A name without any path, or nil when it can't be read for certain.
    public static func partialFileName(in data: Data) -> String? {
        guard data.count <= maximumBytes, data.starts(with: Data("bplist00".utf8)),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil),
              let dictionary = plist as? [String: Any] else { return nil }
        let fields = dictionary["$archiver"] == nil ? dictionary : unarchived(data, top: dictionary["$top"])
        guard let name = fields?[nameKey] as? String, isPartialFileName(name) else { return nil }
        return name
    }

    private static func unarchived(_ data: Data, top: Any?) -> [String: Any]? {
        guard let keys = (top as? [String: Any])?.keys, keys.count == 1, let key = keys.first,
              archiveRootKeys.contains(key),
              let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        defer { unarchiver.finishDecoding() }
        let classes: [AnyClass] = [NSDictionary.self, NSArray.self, NSString.self, NSNumber.self,
                                   NSData.self, NSDate.self, NSURL.self]
        unarchiver.decodingFailurePolicy = .setErrorAndReturn
        let object = unarchiver.decodeObject(of: classes, forKey: key)
        return unarchiver.error == nil ? object as? [String: Any] : nil
    }

    /// Exactly `CFNetworkDownload_<ASCII letters and digits>.tmp`.
    static func isPartialFileName(_ name: String) -> Bool {
        let prefix = "CFNetworkDownload_", suffix = ".tmp"
        let bytes = Array(name.utf8)
        guard bytes.count > prefix.utf8.count + suffix.utf8.count, bytes.count <= 100,
              bytes.starts(with: prefix.utf8), bytes.suffix(suffix.utf8.count).elementsEqual(suffix.utf8)
        else { return false }
        return bytes.dropFirst(prefix.utf8.count).dropLast(suffix.utf8.count).allSatisfy { byte in
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "A")...UInt8(ascii: "Z"),
                 UInt8(ascii: "a")...UInt8(ascii: "z"): return true
            default: return false
            }
        }
    }
}
