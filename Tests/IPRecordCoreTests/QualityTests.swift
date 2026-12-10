import Foundation
import Testing

@testable import IPRecordCore

private final class QualityStubProtocol: URLProtocol, @unchecked Sendable {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let mode = request.value(forHTTPHeaderField: "X-Quality-Mode") ?? "auto-ippure"
    let host = request.url?.host ?? ""
    if mode == "timeout" {
      client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
      return
    }
    if mode == "redirect" {
      client?.urlProtocol(
        self, wasRedirectedTo: URLRequest(url: URL(string: "https://other.test/")!),
        redirectResponse: HTTPURLResponse(
          url: request.url!, statusCode: 302, httpVersion: "HTTP/1.1",
          headerFields: ["Location": "https://other.test/"])!)
      return
    }
    if mode == "rate-limit" {
      client?.urlProtocol(
        self,
        didReceive: HTTPURLResponse(
          url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: [:])!,
        cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    if mode == "oversized" {
      client?.urlProtocol(
        self,
        didReceive: HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
        cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(repeating: 65, count: 65_537))
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    if mode == "fallback-ipquery", host == "my.ippure.com" {
      client?.urlProtocol(
        self,
        didReceive: HTTPURLResponse(
          url: request.url!, statusCode: 429, httpVersion: "HTTP/1.1", headerFields: [:])!,
        cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    if mode == "mismatch-fallback", host == "my.ippure.com" {
      client?.urlProtocol(
        self,
        didReceive: HTTPURLResponse(
          url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
        cacheStoragePolicy: .notAllowed)
      let json = #"{"ip":"2606:4700:4700::1111","asn":13335,"asOrganization":"Cloudflare","fraudScore":15,"isResidential":false,"isBroadcast":false}"#
      client?.urlProtocol(self, didLoad: Data(json.utf8))
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(
        url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:])!,
      cacheStoragePolicy: .notAllowed)
    let payload: String
    if host == "my.ippure.com" {
      payload = #"{"ip":"61.228.219.124","asn":3462,"asOrganization":"Chunghwa Telecom","fraudScore":4,"isResidential":true,"isBroadcast":false}"#
    } else if host == "api.ipapi.is" {
      payload = #"{"ip":"187.13.197.43","is_mobile":false,"is_datacenter":true,"is_tor":false,"is_proxy":false,"is_vpn":true,"is_abuser":false,"company":{"name":"PacketHub S.A.","abuser_score":"0.0117 (Elevated)","type":"hosting"},"asn":{"asn":212238,"org":"Datacamp Limited","type":"hosting","abuser_score":"0.0029 (Low)"}}"#
    } else {
      payload = #"{"ip":"8.8.8.8","isp":{"asn":"AS15169","org":"Google LLC","isp":"Google LLC"},"risk":{"is_mobile":false,"is_vpn":false,"is_tor":false,"is_proxy":false,"is_datacenter":true,"risk_score":0}}"#
    }
    client?.urlProtocol(self, didLoad: Data(payload.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

private func stubQualityProbe(_ mode: String) -> IPQualityProbe {
  IPQualityProbe(configuration: {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [QualityStubProtocol.self]
    config.httpAdditionalHeaders = ["X-Quality-Mode": mode]
    return config
  })
}

@Test func qualityParsingCoversAllProvidersAndEdgeCases() {
  let homeIP = IPAddress("61.228.219.124")!
  let ippureJSON = #"{"ip":"61.228.219.124","asn":3462,"asOrganization":"Chunghwa Telecom","fraudScore":4,"isResidential":true,"isBroadcast":false}"#
  let homeResult = IPQualityProbe.parse(
    Data(ippureJSON.utf8), provider: .ippure, targetAddress: homeIP,
    safeEndpoint: "https://my.ippure.com/v1/info")
  #expect(homeResult.status == "confirmed")
  #expect(homeResult.networkType == .residential)
  #expect(homeResult.purityScore == 96)
  #expect(homeResult.fraudScore == 4)
  #expect(homeResult.isResidential == true)
  #expect(homeResult.isBroadcast == false)
  #expect(homeResult.asn == "AS3462")
  #expect(homeResult.attributeBadges == ["原生 IP"])

  let dcIP = IPAddress("8.8.8.8")!
  let ipqueryJSON = #"{"ip":"8.8.8.8","isp":{"asn":"AS15169","org":"Google LLC","isp":"Google LLC"},"risk":{"is_mobile":false,"is_vpn":false,"is_tor":false,"is_proxy":false,"is_datacenter":true,"risk_score":0}}"#
  let dcResult = IPQualityProbe.parse(
    Data(ipqueryJSON.utf8), provider: .ipquery, targetAddress: dcIP,
    safeEndpoint: "https://api.ipquery.io/8.8.8.8")
  #expect(dcResult.status == "confirmed")
  #expect(dcResult.networkType == .datacenter)
  #expect(dcResult.isDatacenter == true)
  #expect(dcResult.isResidential == false)
  #expect(dcResult.purityScore == 75)
  #expect(dcResult.asn == "AS15169")

  let vpnIP = IPAddress("187.13.197.43")!
  let ipapiJSON = #"{"ip":"187.13.197.43","is_mobile":false,"is_datacenter":true,"is_tor":false,"is_proxy":false,"is_vpn":true,"is_abuser":false,"company":{"name":"PacketHub S.A.","abuser_score":"0.0117 (Elevated)","type":"hosting"},"asn":{"asn":212238,"org":"Datacamp Limited","type":"hosting","abuser_score":"0.0029 (Low)"}}"#
  let vpnResult = IPQualityProbe.parse(
    Data(ipapiJSON.utf8), provider: .ipapi, targetAddress: vpnIP,
    safeEndpoint: "https://api.ipapi.is/")
  #expect(vpnResult.status == "confirmed")
  #expect(vpnResult.networkType == .datacenter)
  #expect(vpnResult.isVPN == true)
  #expect(vpnResult.isDatacenter == true)
  #expect(vpnResult.asn == "AS212238")
  #expect(vpnResult.purityScore == 38)
  #expect(vpnResult.attributeBadges == ["VPN"])
}

@Test func qualityTransportFallbackAndKeyStripping() async {
  let homeIP = IPAddress("61.228.219.124")!
  let direct = await stubQualityProbe("auto-ippure").probe(homeIP, config: QualityConfig())
  #expect(direct.status == "confirmed")
  #expect(direct.provider == "ippure")
  #expect(direct.purityScore == 96)

  let dcIP = IPAddress("8.8.8.8")!
  let fallback = await stubQualityProbe("fallback-ipquery").probe(dcIP, config: QualityConfig())
  #expect(fallback.status == "confirmed")
  #expect(fallback.provider == "ipquery")
  #expect(fallback.networkType == .datacenter)

  let mismatchFallback = await stubQualityProbe("mismatch-fallback").probe(
    dcIP, config: QualityConfig())
  #expect(mismatchFallback.status == "confirmed")
  #expect(mismatchFallback.provider == "ipquery")

  let strictMismatch = await stubQualityProbe("mismatch-fallback").probe(
    dcIP, config: QualityConfig(mode: .ippure))
  #expect(strictMismatch.status == "failed")
  #expect(strictMismatch.error == "addressMismatch")

  let vpnIP = IPAddress("187.13.197.43")!
  let ipapiResult = await stubQualityProbe("ipapi").probe(
    vpnIP, config: QualityConfig(mode: .ipapi, ipapiKey: "secret-key-123"))
  #expect(ipapiResult.status == "confirmed")
  #expect(ipapiResult.provider == "ipapi.is")
  #expect(ipapiResult.endpoint?.contains("secret-key-123") == false)

  let missingKey = await stubQualityProbe("ipapi").probe(
    vpnIP, config: QualityConfig(mode: .ipapi, ipapiKey: "  "))
  #expect(missingKey.status == "failed")
  #expect(missingKey.error == "missingApiKey")

  for (mode, err) in [
    ("rate-limit", "rateLimited"), ("redirect", "redirect"), ("oversized", "oversized"),
    ("timeout", "timeout"),
  ] {
    let failed = await stubQualityProbe(mode).probe(dcIP, config: QualityConfig(mode: .ipquery))
    #expect(failed.status == "failed")
    #expect(failed.error == err)
  }
}

private actor CountingQualityProbe: IPQualityProbing {
  var calls: [String] = []
  var score = 96
  var type: IPNetworkType = .residential
  func setNext(score: Int, type: IPNetworkType) {
    self.score = score
    self.type = type
  }
  func probe(_ address: IPAddress, config: QualityConfig) async -> IPQualityResult {
    calls.append(address.text)
    return IPQualityResult(
      status: "confirmed", provider: "ippure", endpoint: "https://my.ippure.com/v1/info",
      networkType: type, purityScore: score, fraudScore: 100 - score,
      isResidential: type == .residential, isDatacenter: type == .datacenter,
      isBroadcast: false, asn: "AS3462", organization: "TestISP")
  }
}

private actor SequencedIPProbe: IPProbing {
  var currentV4 = "61.228.219.124"
  func setV4(_ ip: String) { currentV4 = ip }
  func probe(_ family: Family) async -> ProbeResult {
    if family == .v4 {
      return ProbeResult(family: .v4, status: "confirmed", address: IPAddress(currentV4))
    }
    return ProbeResult(family: .v6, status: "failed", error: "timeout")
  }
}

@Test func engineCachesQualityPerIPAndRecheckUpdatesHistory() async throws {
  let dir = FileManager.default.temporaryDirectory.appendingPathComponent(
    "IPRecord-quality-" + UUID().uuidString)
  try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
  defer { try? FileManager.default.removeItem(at: dir) }

  let url = dir.appendingPathComponent("history.sqlite")
  let store = HistoryStore(url: url)
  let ipProbe = SequencedIPProbe()
  let qualityProbe = CountingQualityProbe()
  let input = SimulationInputs()
  let engine = RecordingEngine(
    store: store, geo: GeoResolver(directory: dir), probe: ipProbe, qualityProbe: qualityProbe,
    qualityConfig: QualityConfig(enabled: true, mode: .auto), systemEvents: false,
    clock: { input.clock() }, snapshot: { _ in input.snapshot() })

  await engine.start(paused: false)
  for _ in 0..<200 {
    if await engine.status().rounds == 1 { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(await qualityProbe.calls == ["61.228.219.124"])
  #expect(await engine.status().saved?.observation.v4.quality?.purityScore == 96)

  input.set(time: 400)
  await engine.checkNow()
  for _ in 0..<200 {
    if await engine.status().rounds == 2 { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(await qualityProbe.calls == ["61.228.219.124"])

  await qualityProbe.setNext(score: 72, type: .datacenter)
  await engine.recheckQuality()
  #expect(await qualityProbe.calls == ["61.228.219.124", "61.228.219.124"])
  #expect(await engine.status().saved?.observation.v4.quality?.purityScore == 72)
  #expect(await engine.status().saved?.observation.v4.quality?.networkType == .datacenter)

  let reader = HistoryReader(url: url)
  #expect(try await reader.count(filter: .init(search: "机房")) == 1)

  await ipProbe.setV4("8.8.8.8")
  input.set(time: 800)
  await engine.checkNow()
  for _ in 0..<200 {
    if await engine.status().rounds == 3 { break }
    try await Task.sleep(for: .milliseconds(10))
  }
  #expect(await qualityProbe.calls == ["61.228.219.124", "61.228.219.124", "8.8.8.8"])

  let csv = dir.appendingPathComponent("quality.csv")
  _ = try await reader.export(to: csv, format: "csv", filter: .init())
  let csvText = String(decoding: try Data(contentsOf: csv), as: UTF8.self)
  #expect(csvText.contains("v4_network_type"))
  #expect(csvText.contains("v4_purity_score"))
  #expect(csvText.contains("datacenter"))
  #expect(csvText.contains("AS3462"))

  await engine.stop()
}

@Test func legacyObservationWithoutQualityDecodesCleanly() throws {
  let legacyJSON = """
    {
      "completedAt": 1000000,
      "consistency": "stable",
      "contextID": "ctx-1",
      "epoch": 0,
      "network": {
        "addresses": [],
        "dns": [],
        "dnsCoverage": "partial",
        "gateways": [],
        "path": "satisfied",
        "proxy": {"source": "system", "status": "notObserved", "values": {}}
      },
      "schemaVersion": 1,
      "startedAt": 1000000,
      "timezoneOffset": 28800,
      "triggers": ["start"],
      "uptime": 10,
      "v4": {
        "completedAt": 1000000,
        "endpoint": "https://api.ipify.org",
        "family": 4,
        "startedAt": 1000000,
        "status": "confirmed"
      },
      "v6": {
        "completedAt": 1000000,
        "endpoint": "https://api6.ipify.org",
        "family": 6,
        "startedAt": 1000000,
        "status": "failed"
      }
    }
    """
  let decoded = try jsonDecoder().decode(Observation.self, from: Data(legacyJSON.utf8))
  #expect(decoded.v4.quality == nil)
  #expect(decoded.v6.quality == nil)
}

@Test func purityColorTierThresholdsAndEngineState() {
  #expect(PurityColorTier(score: 100) == .green)
  #expect(PurityColorTier(score: 80) == .green)
  #expect(PurityColorTier(score: 79) == .yellow)
  #expect(PurityColorTier(score: 50) == .yellow)
  #expect(PurityColorTier(score: 49) == .red)
  #expect(PurityColorTier(score: 0) == .red)
  #expect(PurityColorTier(score: -1) == nil)

  var v4 = ProbeResult(family: .v4, status: "confirmed", address: IPAddress("8.8.8.8"))
  v4.quality = IPQualityResult(status: "confirmed", provider: "ippure", purityScore: 82)
  var v6 = ProbeResult(family: .v6, status: "confirmed", address: IPAddress("2606:4700::1111"))
  v6.quality = IPQualityResult(status: "confirmed", provider: "ipquery", purityScore: 30)
  let obs = Observation(
    contextID: "c", epoch: 1, startedAt: Date(), completedAt: Date(), triggers: ["test"],
    network: NetworkSnapshot(path: "satisfied"), v4: v4, v6: v6)

  var state = EngineState()
  state.currentConfirmed = true
  state.saved = SavedState(observation: obs, activeRecordID: 1, savedAt: Date())
  #expect(state.purityTier == .green)

  state.paused = true
  #expect(state.purityTier == nil)
  state.paused = false
  state.currentConfirmed = false
  #expect(state.purityTier == nil)

  state.currentConfirmed = true
  var noV4Quality = obs
  noV4Quality.v4.quality = IPQualityResult(status: "failed", provider: "ippure", error: "timeout")
  state.saved = SavedState(observation: noV4Quality, activeRecordID: 1, savedAt: Date())
  #expect(state.purityTier == .red)
}
