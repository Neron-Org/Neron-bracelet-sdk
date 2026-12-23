import NeronBracelet
import SwiftUI

/// A small screen to start from: find the bracelet, connect, read the last week.
public struct BraceletDemoView: View {
  @StateObject private var model = BraceletDemoModel()
  public init() {}
  public var body: some View {
    List {
      Section {
        Text(model.status)
        if model.simulated { Text("This data is made up.").foregroundColor(.orange) }
        Button("Search for my bracelet") { model.search() }.disabled(model.busy)
        Button("Try with made-up data") { model.simulate() }.disabled(model.busy)
        ForEach(model.found) { f in Button("Connect \(f.name)") { model.connect(f) } }
      }
      ForEach(model.days, id: \.date) { d in
        VStack(alignment: .leading) {
          Text(d.date).font(.headline)
          Text(d.totalSteps.map { "\($0) steps" } ?? "No steps read")
          Text(d.nights.first.map { "Slept \($0.asleepMinutes / 60) h \($0.asleepMinutes % 60) min" } ?? "No sleep read")
          Text(d.heart.isEmpty ? "No heart rate read" : "Heart rate \(d.heart.map(\.bpm).min()!) to \(d.heart.map(\.bpm).max()!)")
        }
      }
    }
  }
}

@MainActor final class BraceletDemoModel: ObservableObject {
  @Published var status = "Not connected"
  @Published var found: [FoundBracelet] = []
  @Published var days: [Day] = []
  @Published var busy = false
  @Published var simulated = false
  private lazy var central = BraceletCentral()
  private var searching: Task<Void, Never>?

  func search() {
    searching?.cancel()
    found = []
    status = "Searching…"
    let results = central.scan()
    searching = Task {
      do {
        for try await f in results where !found.contains(where: { $0.id == f.id }) { found.append(f) }
      } catch { status = "Could not search: \(error)" }
    }
  }
  func connect(_ bracelet: FoundBracelet) {
    searching?.cancel()
    found = []
    simulated = false
    read { try await self.central.connect(bracelet) }
  }
  func simulate() { searching?.cancel(); simulated = true; read { BraceletClient(SimulatedBracelet()) } }

  private func read(_ open: @escaping () async throws -> BraceletClient) {
    busy = true
    status = "Reading…"
    Task {
      do {
        let r = try await open().sync()
        days = r.days.reversed()
        status = "Battery \(r.battery.map { "\($0.level) %" } ?? "unknown")" + (r.missing.isEmpty ? "" : ". No answer about: " + r.missing.map(\.rawValue).sorted().joined(separator: ", "))
      } catch { status = "Did not work: \(error)" }
      busy = false
    }
  }
}
