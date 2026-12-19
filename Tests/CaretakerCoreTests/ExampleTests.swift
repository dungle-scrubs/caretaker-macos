import Testing
@testable import CaretakerCore

@Test func incidentExampleForDocumentation() throws {
    var series = Series(policy: .defaults)
    var steady = Row(pid: 42, name: "log-writer")
    var burst = Row(pid: 43, name: "build")
    series.step([steady, burst])
    burst.disk = 600_000_000
    for _ in 0..<60 {
        steady.disk += 10_000_000
        series.step([steady, burst])
    }
    #expect(series.active.count == 1)
    #expect(series.active.first?.writes?.process.name == "log-writer")
    print(incidentsText(series.active))
}
