/// "Launch at login" as one step: the system call and what the switch shows afterwards.
public enum LoginItem {
    /// Applies the user's choice with at most one system call and returns what the switch should show. A failed call
    /// is answered with the system's own state, never with a second call.
    public static func apply(_ wanted: Bool, current: Bool, register: () throws -> Void, unregister: () throws -> Void,
                             isEnabled: () -> Bool) -> Bool {
        guard wanted != current else { return current }
        do {
            if wanted { try register() } else { try unregister() }
            return wanted
        } catch {
            return isEnabled()
        }
    }
}
