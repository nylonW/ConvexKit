internal import ConvexKitBindings

/// The query results an optimistic update can read and change.
///
/// You get one in the `optimisticUpdate` closure of
/// ``ConvexClient/mutation(_:_:optimisticUpdate:)``. It only works inside
/// that closure. Afterwards, reads find nothing and writes do nothing.
public struct OptimisticLocalStore: Sendable {
    let store: FfiLocalStore

    /// Returns the result of `query` called with `args`.
    ///
    /// Returns `nil` if the client isn't subscribed to the query, if its
    /// result hasn't loaded yet, or if the query failed.
    public func getQuery<Args, Output>(
        _ query: QueryReference<Args, Output>, _ args: Args
    ) throws -> Output? {
        let args = try encodeArgs(args, for: query.name)
        guard let value = store.getQuery(name: query.name, args: args) else { return nil }
        return try ConvexDecoder().decode(Output.self, from: ConvexValue(value))
    }

    /// Returns the arguments and result of every subscription to `query`
    /// that has a result.
    ///
    /// The result is `nil` for a subscription whose query failed. Use this
    /// for updates that have to change many results of one function, like
    /// the pages of a paginated list.
    public func getAllQueries<Args: Decodable, Output>(
        _ query: QueryReference<Args, Output>
    ) throws -> [(args: Args, value: Output?)] {
        try store.getAllQueries(name: query.name).map { entry in
            let args = try ConvexDecoder().decode(Args.self, from: ConvexValue(.object(fields: entry.args)))
            let value = try entry.value.map { try ConvexDecoder().decode(Output.self, from: ConvexValue($0)) }
            return (args, value)
        }
    }

    /// Returns the raw arguments and result of every subscription to the
    /// function named `name` that has a result.
    ///
    /// Useful for cross-module extensions (such as `ConvexKitAgent`) that need
    /// to inspect queries with dynamic or partial arguments.
    public func getAllQueries(named name: String) -> [(args: [String: ConvexValue], value: ConvexValue?)] {
        store.getAllQueries(name: name).map { entry in
            (
                args: entry.args.mapValues(ConvexValue.init),
                value: entry.value.map(ConvexValue.init)
            )
        }
    }

    /// Sets the result of `query` called with `args`.
    ///
    /// Pass `nil` to make the query look like it's still loading.
    ///
    /// This does nothing while the client isn't subscribed to the query. If
    /// it subscribes before the mutation completes, the result set here
    /// shows up right away.
    public func setQuery<Args, Output: Encodable>(
        _ query: QueryReference<Args, Output>, _ args: Args, _ value: Output?
    ) throws {
        let args = try encodeArgs(args, for: query.name)
        let value = try value.map { try ConvexEncoder().encode($0).ffi }
        store.setQuery(name: query.name, args: args, value: value)
    }
}

extension OptimisticLocalStore {
    /// Returns the result of a query that takes no arguments.
    public func getQuery<Output>(_ query: QueryReference<NoArgs, Output>) throws -> Output? {
        try getQuery(query, NoArgs())
    }

    /// Sets the result of a query that takes no arguments.
    public func setQuery<Output: Encodable>(_ query: QueryReference<NoArgs, Output>, _ value: Output?) throws {
        try setQuery(query, NoArgs(), value)
    }
}

/// Runs the app's update closure when the Rust core asks for it.
final class OptimisticUpdate: FfiOptimisticUpdate {
    let mutation: String
    let update: @Sendable (OptimisticLocalStore) throws -> Void

    init(mutation: String, update: @escaping @Sendable (OptimisticLocalStore) throws -> Void) {
        self.mutation = mutation
        self.update = update
    }

    /// Returns whether the update ran through. If it didn't, the core takes
    /// back whatever it changed before it threw.
    func apply(store: FfiLocalStore) -> Bool {
        do {
            try update(OptimisticLocalStore(store: store))
            return true
        } catch {
            warn("The optimistic update of \(mutation) threw, so it was skipped: \(error)")
            return false
        }
    }
}
