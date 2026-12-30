import ComposableArchitecture
import ComposableDiagnosticsTCA
import Foundation

/// No network, real user input, or production credentials. A has a longer
/// deterministic latency than B, making the stale-response race reproducible.
struct MockSearch: Sendable {
  var search: @Sendable (String) async throws -> [String]

  static let synthetic = Self { query in
    @Dependency(\.continuousClock) var clock
    try await clock.sleep(for: query == "A" ? .seconds(2) : .milliseconds(250))
    return Self.results(for: query)
  }

  static func results(for query: String) -> [String] {
    ["\(query) — item 1", "\(query) — item 2"]
  }
}

private enum MockSearchKey: DependencyKey {
  static let liveValue = MockSearch.synthetic
  static let testValue = MockSearch.synthetic
}

extension DependencyValues {
  var demoSearch: MockSearch {
    get { self[MockSearchKey.self] }
    set { self[MockSearchKey.self] = newValue }
  }
}

@Reducer
struct DemoFeature {
  @ObservableState
  struct State: Codable, Equatable, Sendable {
    var count = 0
    var query = ""
    var resultQuery = ""
    var results: [String] = []
    var pending = 0

    // A debug archive's public state schema should not expose the
    // observation macro's synthesized backing fields or registrar.
    private enum CodingKeys: String, CodingKey {
      case count, query, resultQuery, results, pending
    }

    init() {}

    init(from decoder: any Decoder) throws {
      self.init()
      let values = try decoder.container(keyedBy: CodingKeys.self)
      count = try values.decode(Int.self, forKey: .count)
      query = try values.decode(String.self, forKey: .query)
      resultQuery = try values.decode(String.self, forKey: .resultQuery)
      results = try values.decode([String].self, forKey: .results)
      pending = try values.decode(Int.self, forKey: .pending)
    }

    func encode(to encoder: any Encoder) throws {
      var values = encoder.container(keyedBy: CodingKeys.self)
      try values.encode(count, forKey: .count)
      try values.encode(query, forKey: .query)
      try values.encode(resultQuery, forKey: .resultQuery)
      try values.encode(results, forKey: .results)
      try values.encode(pending, forKey: .pending)
    }

    var isStale: Bool {
      !query.isEmpty && !resultQuery.isEmpty && resultQuery != query
    }
  }

  enum Action: Codable, Sendable {
    case increment
    case decrement
    case searchTapped(String)
    case searchResponse(query: String, results: [String])
    case searchFailed(query: String)
    case debug(DiagnosticControl)

    var diagnosticName: String {
      switch self {
      case .increment: "increment"
      case .decrement: "decrement"
      case .searchTapped: "searchTapped"
      case .searchResponse: "searchResponse"
      case .searchFailed: "searchFailed"
      case .debug: "debug"
      }
    }
  }

  @Dependency(\.demoSearch) var backend

  var body: some ReducerOf<Self> {
    Reduce { state, action in
      switch action {
      case .increment:
        state.count += 1
        return .none
      case .decrement:
        state.count -= 1
        return .none
      case let .searchTapped(query):
        state.query = query
        state.pending += 1
        return .diagnosticRun(name: "mock.search") { [backend] send in
          do {
            let results = try await DiagnosticDependency.call(name: "mock.search", input: query) {
              try await backend.search(query)
            }
            await send(.searchResponse(query: query, results: results))
          } catch is CancellationError {
            // Restoring a snapshot cancels in-flight effects. Never emit a
            // response from an effect that has already been canceled.
          } catch {
            await send(.searchFailed(query: query))
          }
        }
      case let .searchResponse(query, results):
        state.pending -= 1
        // Deliberate bug: A can arrive after B and overwrite B's result even
        // though the selected query is still B. Do not "fix" this example.
        state.resultQuery = query
        state.results = results
        return .none
      case .searchFailed:
        state.pending -= 1
        return .none
      case .debug:
        // The diagnostic wrapper intercepts debug actions; no app mutation.
        return .none
      }
    }
  }
}
