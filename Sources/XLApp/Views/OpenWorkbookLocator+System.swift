import AppKit
import CoreServices

extension OpenWorkbookLocator {
    private static let bundleIdentifier = "com.microsoft.Excel"

    /// How long Excel may think about one question, in seconds.
    static let patience: TimeInterval = 5

    /// The Excel of this Mac. The event goes to a process, not to a bundle identifier: it cannot launch anything.
    static var system: OpenWorkbookLocator {
        OpenWorkbookLocator(
            isInstalled: { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleIdentifier) != nil },
            process: {
                let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
                    .filter { !$0.isTerminated }
                return (running.first(where: \.isActive) ?? running.first)?.processIdentifier
            },
            permission: { process in
                let target = NSAppleEventDescriptor(processIdentifier: process)
                guard let address = target.aeDesc else { return Int(paramErr) }
                return withExtendedLifetime(target) {
                    Int(AEDeterminePermissionToAutomateTarget(address, coreSuite, getData, true))
                }
            },
            ask: { process, property in
                do {
                    // `neverInteract`: Excel must not put up a window because of a question
                    let reply = try question(property, to: process)
                        .sendEvent(options: [.waitForReply, .neverInteract], timeout: patience)
                    return answer(reply)
                } catch {
                    return .error((error as NSError).code)
                }
            })
    }

    // MARK: The event

    private static let coreSuite = code("core")
    private static let getData = code("getd")
    private static let directObject = code("----")

    static func code(_ letters: String) -> FourCharCode {
        letters.utf8.reduce(0) { $0 << 8 | FourCharCode($1) }
    }

    /// `get full name of active workbook`: the only event the app sends, always "get data".
    static func question(_ property: Property, to process: pid_t) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: coreSuite, eventID: getData,
            targetDescriptor: NSAppleEventDescriptor(processIdentifier: process),
            returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
        // the codes are those of Excel.sdef
        let workbook = specifier("1172", of: .null())
        let name =
            switch property {
            case .fullName: "1773"
            case .saved: "1842"
            }
        event.setParam(specifier(name, of: workbook), forKeyword: directObject)
        return event
    }

    /// The specifier of a property of `container`; the null descriptor is the application itself.
    private static func specifier(_ property: String, of container: NSAppleEventDescriptor) -> NSAppleEventDescriptor {
        let record = NSAppleEventDescriptor.record()
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code("prop")), forKeyword: code("want"))
        record.setDescriptor(NSAppleEventDescriptor(enumCode: code("prop")), forKeyword: code("form"))
        record.setDescriptor(NSAppleEventDescriptor(typeCode: code(property)), forKeyword: code("seld"))
        record.setDescriptor(container, forKeyword: code("from"))
        // a record with these keys is an object specifier; the coercion of a record to it always exists
        return record.coerce(toDescriptorType: code("obj ")) ?? record
    }

    static func answer(_ reply: NSAppleEventDescriptor) -> Answer {
        if let error = reply.paramDescriptor(forKeyword: code("errn"))?.int32Value, error != 0 {
            return .error(Int(error))
        }
        guard let value = reply.paramDescriptor(forKeyword: directObject) else { return .nothing }
        switch value.descriptorType {
        case code("true"), code("fals"), code("bool"):
            return .flag(value.booleanValue)
        case code("null"), code("type"):
            return .nothing  // "missing value" is a type code
        default:
            return value.stringValue.map(Answer.text) ?? .nothing
        }
    }
}
