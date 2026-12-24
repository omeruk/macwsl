import CMawSystem
import Foundation

/// Opens a pseudo-terminal pair as the daemon does, which asks again when macOS refuses one
/// because another test opens or closes a terminal at the same moment.
public func openTerminalPair(
    rows: UInt16 = 0, columns: UInt16 = 0
) throws -> (primary: Int32, secondary: Int32) {
    var primary: Int32 = -1
    var secondary: Int32 = -1
    let error = maw_open_pty(&primary, &secondary, rows, columns)
    guard error == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
    return (primary, secondary)
}
