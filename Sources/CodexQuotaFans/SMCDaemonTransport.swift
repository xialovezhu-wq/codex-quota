// XPC protocol and long-lived lease connection adapted from FanFan v2.4.0.
// Copyright (c) 2026 hoobnn. MIT; see ThirdPartyLicenses/FanFan-LICENSE.txt.
import Foundation
@preconcurrency import XPC

public struct FanHelperConfiguration: Sendable {
    public static let serviceName = "com.xiazhibin.codexquota.fan-helper"
    public static let plistName = serviceName + ".plist"
    public static let helperIdentifier = serviceName
    public let daemonRequirement: String?
    public var canAuthenticate: Bool { daemonRequirement?.isEmpty == false }

    public init(daemonRequirement: String?) { self.daemonRequirement = daemonRequirement }

    public static func bundled(in bundle: Bundle = .main) -> FanHelperConfiguration {
        guard let url = bundle.url(forResource: "FanHelperSecurity", withExtension: "plist"),
              let data = try? Data(contentsOf: url),
              let value = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              value["ControlEnabled"] as? Bool == true,
              let requirement = value["DaemonRequirement"] as? String else {
            return .init(daemonRequirement: nil)
        }
        return .init(daemonRequirement: requirement)
    }
}

/// The only unchecked boundary is this queue-confined C XPC transport.
/// All connection state lives on ioQueue; all reply data is protected by ReplyBox's lock.
/// Waiting for C callbacks never blocks the main actor or the telemetry reader.
public final class SMCDaemonTransport: FanCommandTransport, @unchecked Sendable {
    private let configuration: FanHelperConfiguration
    private let ioQueue = DispatchQueue(label: "com.xiazhibin.codexquota.fan-xpc-io", qos: .userInitiated)
    private let replyQueue = DispatchQueue(label: "com.xiazhibin.codexquota.fan-xpc-replies")
    private var connection: xpc_connection_t?
    private var connectionID: UUID?

    public init(configuration: FanHelperConfiguration = .bundled()) {
        self.configuration = configuration
    }

    public func send(_ command: FanCommand) async -> FanReply {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                guard self.configuration.canAuthenticate, let connection = self.currentConnection() else {
                    continuation.resume(returning: FanReply(nil))
                    return
                }
                let message = xpc_dictionary_create_empty()
                xpc_dictionary_set_string(message, "line", command.line)
                let result = ReplyBox()
                let done = DispatchSemaphore(value: 0)
                xpc_connection_send_message_with_reply(connection, message, self.replyQueue) { reply in
                    if xpc_get_type(reply) == XPC_TYPE_DICTIONARY,
                       let string = xpc_dictionary_get_string(reply, "reply") {
                        result.set(String(cString: string))
                    }
                    done.signal()
                }
                let timeout: Int = command == .ping || command == .renew ? 15 : 20
                if done.wait(timeout: .now() + .seconds(timeout)) != .success {
                    // Do not leave a possibly successful SET leased after losing its reply.
                    xpc_connection_cancel(connection)
                    self.connection = nil
                    self.connectionID = nil
                    continuation.resume(returning: FanReply(nil))
                } else {
                    continuation.resume(returning: FanReply(result.get()))
                }
            }
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { continuation in
            ioQueue.async {
                if let connection = self.connection { xpc_connection_cancel(connection) }
                self.connection = nil
                self.connectionID = nil
                continuation.resume()
            }
        }
    }

    private func currentConnection() -> xpc_connection_t? {
        if let connection { return connection }
        guard let requirement = configuration.daemonRequirement else { return nil }
        let candidate = xpc_connection_create_mach_service(FanHelperConfiguration.serviceName, replyQueue,
                                                          UInt64(XPC_CONNECTION_MACH_SERVICE_PRIVILEGED))
        // No DEBUG bypass. Every build enforces the package's actual signing identity.
        guard xpc_connection_set_peer_code_signing_requirement(candidate, requirement) == 0 else {
            xpc_connection_cancel(candidate)
            return nil
        }
        let id = UUID()
        xpc_connection_set_event_handler(candidate) { [weak self] event in
            guard xpc_get_type(event) == XPC_TYPE_ERROR else { return }
            self?.ioQueue.async { [weak self] in
                // An old connection's delayed error must not clear its replacement.
                guard self?.connectionID == id else { return }
                self?.connection = nil
                self?.connectionID = nil
            }
        }
        xpc_connection_resume(candidate)
        connection = candidate
        connectionID = id
        return candidate
    }
}

private final class ReplyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var text: String?
    func set(_ value: String) { lock.lock(); text = value; lock.unlock() }
    func get() -> String? { lock.lock(); defer { lock.unlock() }; return text }
}
