import Foundation

public protocol IPQualityProbing: Sendable {
  func probe(_ address: IPAddress, config: QualityConfig) async -> IPQualityResult
}

public struct IPQualityProbe: IPQualityProbing {
  public enum Provider: String, Sendable {
    case ippure
    case ipquery
    case ipapi = "ipapi.is"
  }
  public typealias EndpointBuilder = @Sendable (Provider, IPAddress, String) -> URL?
  private let configuration: @Sendable () -> URLSessionConfiguration
  private let endpointBuilder: EndpointBuilder
  public init(
    configuration: @escaping @Sendable () -> URLSessionConfiguration = {
      URLSessionConfiguration.ephemeral
    },
    endpointBuilder: @escaping EndpointBuilder = { provider, address, apiKey in
      Self.defaultURL(for: provider, address: address, apiKey: apiKey)
    }
  ) {
    self.configuration = configuration
    self.endpointBuilder = endpointBuilder
  }
  public static func defaultURL(for provider: Provider, address: IPAddress, apiKey: String) -> URL? {
    let encodedIP = address.text.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? address.text
    switch provider {
    case .ippure:
      return URL(string: "https://my.ippure.com/v1/info")
    case .ipquery:
      return URL(string: "https://api.ipquery.io/\(encodedIP)")
    case .ipapi:
      let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmedKey.isEmpty else { return nil }
      var components = URLComponents(string: "https://api.ipapi.is/")
      components?.queryItems = [
        URLQueryItem(name: "q", value: address.text),
        URLQueryItem(name: "key", value: trimmedKey),
      ]
      return components?.url
    }
  }
  private static func displayEndpoint(for provider: Provider, url: URL) -> String {
    guard provider == .ipapi, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
      return url.absoluteString
    }
    components.queryItems = components.queryItems?.filter { $0.name != "key" }
    if components.queryItems?.isEmpty == true { components.queryItems = nil }
    return components.string ?? "https://api.ipapi.is/"
  }
  private static func providers(for config: QualityConfig) -> [Provider] {
    let hasKey = !config.ipapiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    switch config.mode {
    case .auto:
      return hasKey ? [.ippure, .ipapi, .ipquery] : [.ippure, .ipquery]
    case .ippure:
      return [.ippure]
    case .ipquery:
      return [.ipquery]
    case .ipapi:
      return [.ipapi]
    }
  }
  public func probe(_ address: IPAddress, config: QualityConfig) async -> IPQualityResult {
    guard address.isPublic else {
      return IPQualityResult(status: "failed", provider: config.mode.rawValue, error: "nonPublic")
    }
    let candidates = Self.providers(for: config)
    var lastFailure: IPQualityResult?
    for provider in candidates {
      if Task.isCancelled {
        return lastFailure
          ?? IPQualityResult(status: "cancelled", provider: provider.rawValue, error: "cancelled")
      }
      if provider == .ipapi,
        config.ipapiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      {
        lastFailure = IPQualityResult(
          status: "failed", provider: provider.rawValue, error: "missingApiKey")
        continue
      }
      guard let url = endpointBuilder(provider, address, config.ipapiKey) else {
        lastFailure = IPQualityResult(
          status: "failed", provider: provider.rawValue, error: "noEndpoint")
        continue
      }
      let safeEndpoint = Self.displayEndpoint(for: provider, url: url)
      let request = QualityRequest(
        provider: provider, address: address, url: url, safeEndpoint: safeEndpoint,
        configuration: configuration())
      let result = await withTaskCancellationHandler {
        await request.run()
      } onCancel: {
        request.cancel()
      }
      if result.status == "confirmed" || result.status == "cancelled" { return result }
      lastFailure = result
      if Task.isCancelled { return result }
    }
    return lastFailure
      ?? IPQualityResult(status: "failed", provider: config.mode.rawValue, error: "connection")
  }
  public static func parse(
    _ data: Data, provider: Provider, targetAddress: IPAddress, safeEndpoint: String
  ) -> IPQualityResult {
    guard data.count <= 65_536 else {
      return IPQualityResult(
        status: "failed", provider: provider.rawValue, endpoint: safeEndpoint, error: "oversized")
    }
    switch provider {
    case .ippure:
      return parseIPPure(data, targetAddress: targetAddress, safeEndpoint: safeEndpoint)
    case .ipquery:
      return parseIPQuery(data, targetAddress: targetAddress, safeEndpoint: safeEndpoint)
    case .ipapi:
      return parseIPApiIs(data, targetAddress: targetAddress, safeEndpoint: safeEndpoint)
    }
  }
  private struct IPPurePayload: Decodable {
    let ip: String
    let asn: Int?
    let asOrganization: String?
    let fraudScore: Double?
    let isResidential: Bool?
    let isBroadcast: Bool?
  }
  private static func parseIPPure(
    _ data: Data, targetAddress: IPAddress, safeEndpoint: String
  ) -> IPQualityResult {
    guard let payload = try? JSONDecoder().decode(IPPurePayload.self, from: data),
      let returnedIP = IPAddress(payload.ip)
    else {
      return IPQualityResult(
        status: "failed", provider: Provider.ippure.rawValue, endpoint: safeEndpoint,
        error: "invalidResponse")
    }
    guard returnedIP == targetAddress else {
      return IPQualityResult(
        status: "failed", provider: Provider.ippure.rawValue, endpoint: safeEndpoint,
        error: "addressMismatch")
    }
    let fraud = payload.fraudScore.map { min(100, max(0, Int($0.rounded()))) }
    let effectiveFraud = fraud ?? (payload.isResidential == true ? 10 : 40)
    let purity = max(0, min(100, 100 - effectiveFraud))
    let networkType: IPNetworkType =
      payload.isResidential == true ? .residential : (payload.isResidential == false ? .datacenter : .unknown)
    return IPQualityResult(
      status: "confirmed", provider: Provider.ippure.rawValue, endpoint: safeEndpoint,
      networkType: networkType, purityScore: purity, fraudScore: fraud,
      isResidential: payload.isResidential,
      isDatacenter: payload.isResidential.map { !$0 },
      isBroadcast: payload.isBroadcast,
      asn: payload.asn.map { "AS\($0)" },
      organization: payload.asOrganization?.nonEmpty)
  }
  private struct IPQueryPayload: Decodable {
    struct ISP: Decodable {
      let asn: String?
      let org: String?
      let isp: String?
    }
    struct Risk: Decodable {
      let is_mobile: Bool?
      let is_vpn: Bool?
      let is_tor: Bool?
      let is_proxy: Bool?
      let is_datacenter: Bool?
      let risk_score: Double?
    }
    let ip: String?
    let isp: ISP?
    let risk: Risk?
  }
  private static func parseIPQuery(
    _ data: Data, targetAddress: IPAddress, safeEndpoint: String
  ) -> IPQualityResult {
    guard let payload = try? JSONDecoder().decode(IPQueryPayload.self, from: data),
      let risk = payload.risk
    else {
      return IPQualityResult(
        status: "failed", provider: Provider.ipquery.rawValue, endpoint: safeEndpoint,
        error: "invalidResponse")
    }
    if let ipText = payload.ip, let returnedIP = IPAddress(ipText), returnedIP != targetAddress {
      return IPQualityResult(
        status: "failed", provider: Provider.ipquery.rawValue, endpoint: safeEndpoint,
        error: "addressMismatch")
    }
    let isMobile = risk.is_mobile ?? false
    let isVPN = risk.is_vpn ?? false
    let isTor = risk.is_tor ?? false
    let isProxy = risk.is_proxy ?? false
    let isDatacenter = risk.is_datacenter ?? false
    let isResidential = !isMobile && !isVPN && !isTor && !isProxy && !isDatacenter
    let networkType: IPNetworkType
    if isMobile {
      networkType = .mobile
    } else if isDatacenter {
      networkType = .datacenter
    } else if isProxy || isVPN || isTor {
      networkType = .proxy
    } else {
      networkType = .residential
    }
    let baseRisk = min(100, max(0, Int((risk.risk_score ?? 0).rounded())))
    var penalty = 0
    if isTor { penalty += 45 }
    if isProxy { penalty += 35 }
    if isVPN { penalty += 25 }
    if isDatacenter { penalty += 25 }
    let fraud = min(100, baseRisk + penalty)
    let purity = max(0, min(100, 100 - fraud))
    let org = payload.isp?.org?.nonEmpty ?? payload.isp?.isp?.nonEmpty
    return IPQualityResult(
      status: "confirmed", provider: Provider.ipquery.rawValue, endpoint: safeEndpoint,
      networkType: networkType, purityScore: purity, fraudScore: fraud,
      isResidential: isResidential, isDatacenter: isDatacenter, isMobile: isMobile,
      isProxy: isProxy, isVPN: isVPN, isTor: isTor, asn: payload.isp?.asn?.nonEmpty,
      organization: org)
  }
  private struct IPApiPayload: Decodable {
    struct Company: Decodable {
      let name: String?
      let abuser_score: String?
      let type: String?
    }
    struct ASN: Decodable {
      let asn: Int?
      let org: String?
      let type: String?
      let abuser_score: String?
    }
    let ip: String?
    let error: String?
    let is_mobile: Bool?
    let is_datacenter: Bool?
    let is_tor: Bool?
    let is_proxy: Bool?
    let is_vpn: Bool?
    let is_abuser: Bool?
    let company: Company?
    let asn: ASN?
  }
  private static func parseAbuserRatio(_ text: String?) -> Double? {
    guard let text else { return nil }
    let token = text.split(separator: " ").first.map(String.init) ?? text
    return Double(token)
  }
  private static func parseIPApiIs(
    _ data: Data, targetAddress: IPAddress, safeEndpoint: String
  ) -> IPQualityResult {
    guard let payload = try? JSONDecoder().decode(IPApiPayload.self, from: data) else {
      return IPQualityResult(
        status: "failed", provider: Provider.ipapi.rawValue, endpoint: safeEndpoint,
        error: "invalidResponse")
    }
    if let err = payload.error, !err.isEmpty {
      let code = err.lowercased().contains("key") ? "invalidApiKey" : "http"
      return IPQualityResult(
        status: "failed", provider: Provider.ipapi.rawValue, endpoint: safeEndpoint, error: code)
    }
    guard let isDatacenter = payload.is_datacenter else {
      return IPQualityResult(
        status: "failed", provider: Provider.ipapi.rawValue, endpoint: safeEndpoint,
        error: "incompleteData")
    }
    if let ipText = payload.ip, let returnedIP = IPAddress(ipText), returnedIP != targetAddress {
      return IPQualityResult(
        status: "failed", provider: Provider.ipapi.rawValue, endpoint: safeEndpoint,
        error: "addressMismatch")
    }
    let isMobile = payload.is_mobile ?? false
    let isVPN = payload.is_vpn ?? false
    let isTor = payload.is_tor ?? false
    let isProxy = payload.is_proxy ?? false
    let isAbuser = payload.is_abuser ?? false
    let asnType = payload.asn?.type?.lowercased()
    let companyType = payload.company?.type?.lowercased()
    let hasTypeMeta = asnType != nil || companyType != nil
    let isISP = asnType == "isp" || companyType == "isp"
    let isHosting = asnType == "hosting" || companyType == "hosting"
    let isResidential =
      !isDatacenter && !isMobile && !isVPN && !isTor && !isProxy && (hasTypeMeta ? isISP : true)
    let networkType: IPNetworkType
    if isMobile {
      networkType = .mobile
    } else if isDatacenter || isHosting {
      networkType = .datacenter
    } else if isProxy || isVPN || isTor {
      networkType = .proxy
    } else if isResidential {
      networkType = .residential
    } else {
      networkType = .unknown
    }
    let ratio =
      parseAbuserRatio(payload.company?.abuser_score)
      ?? parseAbuserRatio(payload.asn?.abuser_score) ?? 0
    let baseRisk = min(50, max(0, Int((ratio * 1000).rounded())))
    var penalty = 0
    if isAbuser { penalty += 35 }
    if isTor { penalty += 45 }
    if isProxy { penalty += 35 }
    if isVPN { penalty += 25 }
    if isDatacenter { penalty += 25 }
    let fraud = min(100, baseRisk + penalty)
    let purity = max(0, min(100, 100 - fraud))
    let org = payload.asn?.org?.nonEmpty ?? payload.company?.name?.nonEmpty
    return IPQualityResult(
      status: "confirmed", provider: Provider.ipapi.rawValue, endpoint: safeEndpoint,
      networkType: networkType, purityScore: purity, fraudScore: fraud,
      isResidential: isResidential, isDatacenter: isDatacenter, isMobile: isMobile,
      isProxy: isProxy, isVPN: isVPN, isTor: isTor, isAbuser: isAbuser,
      asn: payload.asn?.asn.map { "AS\($0)" }, organization: org)
  }
}

private extension String {
  var nonEmpty: String? {
    let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? nil : trimmed
  }
}

private final class QualityRequest: NSObject, URLSessionDataDelegate, @unchecked Sendable {
  private let lock = NSLock()
  private let provider: IPQualityProbe.Provider
  private let address: IPAddress
  private let url: URL
  private let safeEndpoint: String
  private let configuration: URLSessionConfiguration
  private var continuation: CheckedContinuation<IPQualityResult, Never>?
  private var session: URLSession?
  private var task: URLSessionDataTask?
  private var deadline: DispatchWorkItem?
  private var done = false
  private var cancelled = false
  private var body = Data()
  private var httpStatus: Int?
  init(
    provider: IPQualityProbe.Provider, address: IPAddress, url: URL, safeEndpoint: String,
    configuration: URLSessionConfiguration
  ) {
    self.provider = provider
    self.address = address
    self.url = url
    self.safeEndpoint = safeEndpoint
    self.configuration = configuration
  }
  func run() async -> IPQualityResult {
    await withCheckedContinuation { continuation in
      lock.lock()
      if cancelled {
        lock.unlock()
        continuation.resume(
          returning: IPQualityResult(
            status: "cancelled", provider: provider.rawValue, endpoint: safeEndpoint,
            error: "cancelled"))
        return
      }
      self.continuation = continuation
      configuration.urlCache = nil
      configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
      configuration.httpCookieStorage = nil
      configuration.httpShouldSetCookies = false
      configuration.urlCredentialStorage = nil
      configuration.timeoutIntervalForRequest = 8
      configuration.timeoutIntervalForResource = 10
      configuration.waitsForConnectivity = false
      let queue = OperationQueue()
      queue.maxConcurrentOperationCount = 1
      let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
      self.session = session
      var request = URLRequest(
        url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.setValue("no-cache, no-store, max-age=0", forHTTPHeaderField: "Cache-Control")
      request.setValue("no-cache", forHTTPHeaderField: "Pragma")
      let task = session.dataTask(with: request)
      self.task = task
      let deadline = DispatchWorkItem { [weak self] in self?.finish(error: "timeout") }
      self.deadline = deadline
      lock.unlock()
      DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 10, execute: deadline)
      task.resume()
    }
  }
  func cancel() {
    lock.lock()
    cancelled = true
    lock.unlock()
    finish(error: "cancelled")
  }
  private func finish(error: String? = nil) {
    lock.lock()
    guard !done, let continuation else {
      lock.unlock()
      return
    }
    done = true
    self.continuation = nil
    let result: IPQualityResult
    if let error {
      result = IPQualityResult(
        status: error == "cancelled" ? "cancelled" : "failed",
        provider: provider.rawValue, endpoint: safeEndpoint, error: error, httpStatus: httpStatus)
    } else {
      var parsed = IPQualityProbe.parse(
        body, provider: provider, targetAddress: address, safeEndpoint: safeEndpoint)
      parsed.httpStatus = httpStatus
      result = parsed
    }
    let session = self.session
    let task = self.task
    self.session = nil
    self.task = nil
    deadline?.cancel()
    deadline = nil
    lock.unlock()
    task?.cancel()
    session?.invalidateAndCancel()
    continuation.resume(returning: result)
  }
  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    guard let response = response as? HTTPURLResponse else {
      completionHandler(.cancel)
      finish(error: "http")
      return
    }
    lock.lock()
    httpStatus = response.statusCode
    lock.unlock()
    guard response.statusCode == 200 else {
      completionHandler(.cancel)
      let code: String
      if response.statusCode == 429 {
        code = "rateLimited"
      } else if response.statusCode == 401 || response.statusCode == 407 {
        code = "authentication"
      } else {
        code = "http"
      }
      finish(error: code)
      return
    }
    guard response.expectedContentLength <= 65_536 else {
      completionHandler(.cancel)
      finish(error: "oversized")
      return
    }
    completionHandler(.allow)
  }
  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    lock.lock()
    let oversized = body.count + data.count > 65_536
    if !oversized { body.append(data) }
    lock.unlock()
    if oversized { finish(error: "oversized") }
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics
  ) {
    if metrics.transactionMetrics.contains(where: { $0.resourceFetchType == .localCache }) {
      finish(error: "cachedResponse")
    }
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?
  ) {
    if let error {
      let code = (error as NSError).code
      let category: String
      switch code {
      case NSURLErrorCancelled: category = "cancelled"
      case NSURLErrorTimedOut: category = "timeout"
      case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: category = "dns"
      case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected:
        category = "tls"
      case NSURLErrorUserAuthenticationRequired, NSURLErrorUserCancelledAuthentication:
        category = "authentication"
      default: category = "connection"
      }
      finish(error: category)
    } else {
      finish()
    }
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    completionHandler(nil)
    finish(error: "redirect")
  }
  func urlSession(
    _ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
      completionHandler(.performDefaultHandling, nil)
    } else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      finish(error: "authentication")
    }
  }
  func urlSession(
    _ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
    completionHandler:
      @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
  ) {
    if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust {
      completionHandler(.performDefaultHandling, nil)
    } else {
      completionHandler(.cancelAuthenticationChallenge, nil)
      finish(error: "authentication")
    }
  }
  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask,
    willCacheResponse proposedResponse: CachedURLResponse,
    completionHandler: @escaping @Sendable (CachedURLResponse?) -> Void
  ) { completionHandler(nil) }
}
