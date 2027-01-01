import Foundation
import KoeTransport

// Optional compatibility seam; ordinary runners need not adopt diagnostics.
public protocol ProbeNativeConnectionDiagnosing: Sendable {
    func nativeConnectionDiagnostic() async -> BluetoothConnectionDiagnostic?
}
public extension ProbeNativeConnectionDiagnosing {
    func nativeConnectionDiagnostic() async -> BluetoothConnectionDiagnostic? { nil }
}
